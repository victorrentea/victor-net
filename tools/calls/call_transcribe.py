#!/usr/bin/env python3
"""📞 One phone call → a transcript that says who spoke. Docs: docs/calls.md.

Run by Victor Net (`CallTranscriber.swift`), niced, one call at a time:

    python call_transcribe.py --audio 2026-12/<id>.m4a [--meta 2026-12/<id>.json]
        [--model <mlx whisper folder or repo>] [--fallback-model <repo>]
        [--speaker-model wespeaker.onnx --voiceprint voiceprint.npz] [--ffmpeg <path>]

Writes `<id>.segments.json` and then `<id>.txt` next to the audio, each through a temp file and a
rename: a `.txt` on disk means the whole run finished. Exits non-zero with the reason on stderr
otherwise. Never prints a word of the call (the log is not the place for it).

**Who spoke.** The phone records ONE mono channel: Victor's mouth is a few centimetres from the
microphone, the other side arrives mixed in from the downlink — quieter and, on most calls,
band-limited by the voice codec. So each stretch of speech is judged on up to three features,
each **relative to this call's own distribution**, never against a fixed number:

- loudness (dB of the active frames): two clusters, the louder is Victor;
- high band (3.8–7.6 kHz energy against 0.2–3.4 kHz): the codec cuts it from the other side;
- the cosine to Victor's enrolled voiceprint (wespeaker ResNet34, Victor Mac's speaker-id), only
  on stretches ≥ 1.5 s: relative too, since a voiceprint measures a microphone as much as a voice
  (victor-speaker-training/README.md), and an absolute high cosine also counts for him.

A feature takes part only when the call splits on it into two real clusters; with none, nothing
is labelled. Whisper's segments are first cut into turns at the words where the loudness/band
evidence changes side (a quick "da, da" from the other side inside Victor's sentence), then each
turn gets one verdict. Three answers, as in Victor Mac: Victor, Other, or no label when unsure.
"""

from __future__ import annotations

import argparse
import contextlib
import json
import math
import os
import subprocess
import sys
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

SR = 16000
FRAME = 320  # 20 ms
ME = "Victor"
OTHER = "Other"

# Evidence weights. Loudness is the strongest sign on a phone (mouth at the mic vs earpiece
# downlink); the voiceprint is the one feature that knows *who*, but on a phone mic it is
# uncalibrated (see docs/calls.md). **The band weighs nothing for now** (`CALLS_BAND_WEIGHT`,
# default 0): on the first real call (14 Dec 2026, VoLTE) the downlink had MORE high band than
# the near voice (−13 vs −17 dB), the opposite of a narrowband codec. It is still measured and
# written to the segments file, to be weighed again once real calls say which way it points.
W_LOUD, W_COS = 1.0, 1.0
W_BAND = float(os.environ.get("CALLS_BAND_WEIGHT", "0"))
# A turn is labelled when the weighted evidence leans this far to one side (evidence ∈ [-2, 2]).
DECIDE_AT = 0.5
# Below this, a stretch is not scored by the voiceprint at all (Victor Mac: 3–5 % EER under it).
COS_MIN_SECONDS = 1.5
# The cosine at or above which a stretch is Victor whatever the call's own split says: on Zoom
# his own voice sat around 0.7 and the loudest impostor at 0.75 (one man, once), in the room
# the audience never passed 0.17. Overridden by the voiceprint's own `victor_at` when it has one.
COS_ABSOLUTE_ME = 0.45


def log(msg: str) -> None:
    print(f"call_transcribe: {msg}", file=sys.stderr, flush=True)


# --------------------------------------------------------------------------- audio


def load_audio(path: Path, ffmpeg: str) -> np.ndarray:
    out = subprocess.run(
        [ffmpeg, "-nostdin", "-v", "error", "-i", str(path), "-f", "f32le", "-ac", "1", "-ar", str(SR), "-"],
        capture_output=True,
        check=False,
    )
    if out.returncode != 0:
        raise RuntimeError(f"ffmpeg could not decode the audio: {out.stderr.decode(errors='replace')[-300:]}")
    return np.frombuffer(out.stdout, dtype=np.float32).copy()


@dataclass
class Frames:
    """Per 20 ms frame: power in dB, high/low band ratio in dB, and whether it is speech."""

    db: np.ndarray
    band: np.ndarray
    active: np.ndarray

    @classmethod
    def of(cls, audio: np.ndarray) -> "Frames":
        n = len(audio) // FRAME
        if n == 0:
            z = np.zeros(0)
            return cls(z, z, z.astype(bool))
        x = audio[: n * FRAME].reshape(n, FRAME).astype(np.float64)
        power = (x**2).mean(axis=1)
        db = 10 * np.log10(power + 1e-12)
        spec = np.abs(np.fft.rfft(x * np.hanning(FRAME), axis=1)) ** 2
        freqs = np.fft.rfftfreq(FRAME, 1 / SR)
        lo = spec[:, (freqs >= 200) & (freqs <= 3400)].sum(axis=1)
        hi = spec[:, (freqs >= 3800) & (freqs <= 7600)].sum(axis=1)
        band = 10 * np.log10((hi + 1e-12) / (lo + 1e-12))
        # Speech = clearly above this call's own noise floor. The floor is the quiet tenth of
        # the call; 8 dB over it keeps the other side's quiet words and drops the hiss.
        floor = np.percentile(db, 10)
        active = (db > floor + 8) & (db > -65)
        return cls(db, band, active)

    def span(self, start: float, end: float) -> tuple[float | None, float | None, int]:
        """Loudness (energy mean of the active frames, dB) and median band of a stretch."""
        return self.spans([(start, end)])

    def spans(self, intervals: list[tuple[float, float]]) -> tuple[float | None, float | None, int]:
        """The same over several stretches: a turn is measured on its words only, not on the
        gaps between them, where whisper may have skipped the other side's quiet words."""
        idx = []
        for start, end in intervals:
            a, b = int(start * SR / FRAME), int(math.ceil(end * SR / FRAME))
            a, b = max(0, a), min(len(self.db), max(b, a + 1))
            idx.extend(i for i in range(a, b) if self.active[i])
        if not idx:
            return None, None, 0
        db = self.db[idx]
        loud = float(10 * np.log10(np.mean(10 ** (db / 10))))
        band = float(np.median(self.band[idx]))
        return loud, band, len(idx)


# --------------------------------------------------------------------------- the split


@dataclass
class Split:
    """Two clusters of one feature over the call, and whether they are real."""

    informative: bool
    low: float = float("nan")
    high: float = float("nan")
    why: str = ""

    @property
    def mid(self) -> float:
        return (self.low + self.high) / 2

    def evidence(self, x: float | None) -> float:
        """Signed, Victor's side positive: ±1 at a cluster's mean, clipped to ±2."""
        if not self.informative or x is None or not math.isfinite(x):
            return 0.0
        half = (self.high - self.low) / 2
        return float(np.clip((x - self.mid) / half, -2.0, 2.0))

    def json(self) -> dict:
        return {
            "informative": self.informative,
            "low": None if not math.isfinite(self.low) else round(self.low, 3),
            "high": None if not math.isfinite(self.high) else round(self.high, 3),
            "why": self.why,
        }


def two_clusters(values: list[float], weights: list[float], min_gap: float, min_share: float = 0.05,
                 min_separation: float = 1.5, min_points: int = 4) -> Split:
    """Otsu's split on one feature, weighted by duration. Informative only when the two means are
    `min_gap` apart, `min_separation` pooled standard deviations apart, and each side holds at
    least `min_share` of the weight: a one-sided call, or a feature that does not tell the two
    apart on this line, must not invent a second speaker."""
    pairs = sorted((v, w) for v, w in zip(values, weights) if v is not None and math.isfinite(v) and w > 0)
    if len(pairs) < min_points:
        return Split(False, why=f"only {len(pairs)} stretches")
    v = np.array([p[0] for p in pairs])
    w = np.array([p[1] for p in pairs])
    total = w.sum()
    best = None
    cw = np.cumsum(w)
    cwv = np.cumsum(w * v)
    cwv2 = np.cumsum(w * v * v)
    for i in range(len(v) - 1):
        w0, w1 = cw[i], total - cw[i]
        if w0 <= 0 or w1 <= 0:
            continue
        m0, m1 = cwv[i] / w0, (cwv[-1] - cwv[i]) / w1
        var0 = cwv2[i] / w0 - m0 * m0
        var1 = (cwv2[-1] - cwv2[i]) / w1 - m1 * m1
        within = w0 * var0 + w1 * var1
        if best is None or within < best[0]:
            best = (within, m0, m1, w0 / total, w1 / total, max(var0, 0), max(var1, 0))
    if best is None:
        return Split(False, why="no split")
    _, m0, m1, s0, s1, var0, var1 = best
    pooled = math.sqrt(s0 * var0 + s1 * var1) or 1e-9
    gap = m1 - m0
    sep = gap / pooled
    if min(s0, s1) < min_share:
        return Split(False, m0, m1, f"one side holds {min(s0, s1):.0%}")
    if gap < min_gap:
        return Split(False, m0, m1, f"gap {gap:.2f} < {min_gap}")
    if sep < min_separation:
        return Split(False, m0, m1, f"separation {sep:.1f}σ < {min_separation}σ")
    return Split(True, m0, m1, f"gap {gap:.2f}, {sep:.1f}σ, shares {s0:.0%}/{s1:.0%}")


# --------------------------------------------------------------------------- the voiceprint


class Voice:
    """Victor's voiceprint and the embedder it was enrolled with, or nothing at all: any failure
    leaves `error` set and the call is labelled by loudness and band alone."""

    def __init__(self, model: Path | None, voiceprint: Path | None):
        self.session = None
        self.print = None
        self.victor_at = COS_ABSOLUTE_ME
        self.error: str | None = None
        if not model or not voiceprint:
            self.error = "no speaker model or voiceprint configured"
            return
        try:
            import onnxruntime as ort  # noqa: PLC0415

            from kaldi_fbank import fbank_cmn  # noqa: PLC0415

            opts = ort.SessionOptions()
            opts.intra_op_num_threads = 2
            opts.inter_op_num_threads = 1
            # CPU only: the GPU is whisper's, and CoreML's MLProgram format returns all-NaN for
            # this model (Victor Mac, speaker_id.py).
            self.session = ort.InferenceSession(str(model), opts, providers=["CPUExecutionProvider"])
            self.input = self.session.get_inputs()[0].name
            self.fbank = fbank_cmn
            with np.load(voiceprint, allow_pickle=False) as z:
                self.print = z["embedding"].astype(np.float32)
                meta = json.loads(str(z["meta"]))
            self.victor_at = float(meta.get("victor_at", COS_ABSOLUTE_ME))
        except Exception as exc:  # noqa: BLE001
            self.error = f"{type(exc).__name__}: {exc}"
            self.session = None
            self.print = None

    @property
    def available(self) -> bool:
        return self.session is not None and self.print is not None

    def cosine(self, audio: np.ndarray) -> float:
        if not self.available or len(audio) < COS_MIN_SECONDS * SR:
            return float("nan")
        feats = self.fbank(audio)[None, :, :].astype(np.float32)
        emb = np.asarray(self.session.run(None, {self.input: feats})[0][0])
        na, nb = float(np.linalg.norm(emb)), float(np.linalg.norm(self.print))
        if na == 0 or nb == 0 or not np.isfinite(emb).all():
            return float("nan")
        return float(np.dot(emb, self.print) / (na * nb))


# --------------------------------------------------------------------------- turns


_RO_LETTERS = frozenset("ăâîșțşţĂÂÎȘȚŞŢ")


def looks_like_noise(text: str) -> bool:
    """Whisper writing another alphabet over noise (Victor Mac's rule): no label for that."""
    return any(ch.isalpha() and ord(ch) > 127 and ch not in _RO_LETTERS for ch in text)


@dataclass
class Turn:
    start: float
    end: float
    text: str
    segment: int
    # The words' own stretches, where there are word timestamps; else the whole turn.
    parts: list = field(default_factory=list)
    rms_db: float | None = None
    band_db: float | None = None
    cosine: float = float("nan")
    score: float | None = None
    label: str | None = None
    why: str = ""

    def json(self) -> dict:
        def r(x, n=2):
            return None if x is None or not math.isfinite(x) else round(float(x), n)

        return {
            "start": r(self.start), "end": r(self.end), "text": self.text, "label": self.label,
            "rms_db": r(self.rms_db, 1), "band_db": r(self.band_db, 1), "cosine": r(self.cosine, 3),
            "score": r(self.score, 2), "segment": self.segment, "why": self.why,
        }


def word_side(e: float, dead: float = 0.3) -> int:
    return 1 if e > dead else -1 if e < -dead else 0


def split_segment(seg: dict, index: int, frames: Frames, loud: Split, band: Split) -> list[Turn]:
    """One whisper segment → one or more turns, cut where the words change side.

    Each word gets the loudness/band evidence of its own frames; a run of words on one side is a
    turn. Words with no clear side join their neighbours, and a run shorter than two words or
    0.7 s is folded into the one before it (or after, at the start): one loud cough must not cut
    a sentence in two."""
    words = [w for w in seg.get("words") or [] if str(w.get("word", "")).strip()]
    text = str(seg.get("text", "")).strip()
    whole = [Turn(float(seg["start"]), float(seg["end"]), text, index,
                  [(float(w["start"]), float(w["end"])) for w in words])]
    if len(words) < 2 or not (loud.informative or (band.informative and W_BAND > 0)):
        return whole
    sides = []
    for w in words:
        l, b, _ = frames.span(float(w["start"]), float(w["end"]))
        e = W_LOUD * loud.evidence(l) + W_BAND * band.evidence(b)
        sides.append(word_side(e / ((W_LOUD * loud.informative + W_BAND * band.informative) or 1)))
    # Median of three: a single word on the other side is more often a breath than a reply.
    # The first and last words keep their own side: a window of two has no median.
    smooth = [sorted(sides[i - 1: i + 2])[1] if 0 < i < len(sides) - 1 else sides[i] for i in range(len(sides))]
    # Undecided words take the side before them (or after, at the start).
    for i in range(len(smooth)):
        if smooth[i] == 0 and i > 0:
            smooth[i] = smooth[i - 1]
    for i in range(len(smooth) - 2, -1, -1):
        if smooth[i] == 0:
            smooth[i] = smooth[i + 1]
    runs: list[list[int]] = []
    for i, s in enumerate(smooth):
        if runs and smooth[runs[-1][0]] == s:
            runs[-1].append(i)
        else:
            runs.append([i])

    def short(run):
        return len(run) < 2 or float(words[run[-1]]["end"]) - float(words[run[0]]["start"]) < 0.7

    def apart(a, b):
        # A second of silence between two runs is a turn change in itself: a lone "Da." four
        # seconds before the reply is the other side, not a stray word of Victor's sentence.
        return float(words[b[0]]["start"]) - float(words[a[-1]]["end"]) >= 1.0

    merged: list[list[int]] = []
    for run in runs:
        if merged and (short(run) or short(merged[-1])) and not apart(merged[-1], run):
            merged[-1].extend(run)
        else:
            merged.append(run)
    parts = lambda ws: [(float(w["start"]), float(w["end"])) for w in ws]  # noqa: E731
    if len(merged) == 1:
        whole[0].parts = parts(words)
        return whole
    turns = []
    for run in merged:
        ws = [words[i] for i in run]
        turns.append(Turn(float(ws[0]["start"]), float(ws[-1]["end"]),
                          "".join(str(w["word"]) for w in ws).strip(), index, parts(ws)))
    return turns


def third_level(split: Split, values: list, weights: list) -> tuple[float, float] | None:
    """The range of a third loudness level, if one side of the split is itself two levels.

    Victor's own voice is not one level: he turns away, raises his voice, goes on speaker. The
    first real call (14 Dec 2026) had his voice at −42 and −28 dB and the other side at −48, and
    the split fell between −42 and −28, calling his quiet stretches the other side's. So when
    either cluster splits again by ≥ 5 dB, the inner part — the one next to the other cluster —
    is a level nobody can be sure of, and loudness says nothing there."""
    if not split.informative:
        return None
    pairs = [(v, w) for v, w in zip(values, weights) if v is not None and math.isfinite(v)]
    low = [(v, w) for v, w in pairs if v < split.mid]
    high = [(v, w) for v, w in pairs if v >= split.mid]
    for side, inner_is_high in ((low, True), (high, False)):
        sub = two_clusters([v for v, _ in side], [w for _, w in side], min_gap=5.0, min_share=0.1, min_points=3)
        if sub.informative:
            vals = [v for v, _ in side if (v >= sub.mid) == inner_is_high]
            return (min(vals), max(vals))
    return None


def label_turns(turns: list[Turn], frames: Frames, audio: np.ndarray, voice: Voice) -> dict:
    """Measure every turn, split the call on each feature, and give each turn its verdict."""
    for t in turns:
        t.rms_db, t.band_db, _ = frames.spans(t.parts or [(t.start, t.end)])
        if voice.available:
            # The words' audio only, glued: the gaps may hold the other side.
            pieces = [audio[int(a * SR): int(b * SR)] for a, b in (t.parts or [(t.start, t.end)])]
            speech = np.concatenate(pieces) if pieces else audio[:0]
            if len(speech) >= COS_MIN_SECONDS * SR:
                t.cosine = voice.cosine(speech)
    dur = [max(t.end - t.start, 0.01) for t in turns]
    loud = two_clusters([t.rms_db for t in turns], dur, min_gap=5.0)
    middle = third_level(loud, [t.rms_db for t in turns], dur)
    band = two_clusters([t.band_db for t in turns], dur, min_gap=6.0)
    cos = two_clusters([t.cosine for t in turns], dur, min_gap=0.12)
    # Which cosine cluster is Victor is only known when the higher one looks like him at all.
    if cos.informative and cos.high < 0.25:
        cos = Split(False, cos.low, cos.high, f"neither side near the voiceprint (high {cos.high:.2f})")
    for t in turns:
        if looks_like_noise(t.text):
            t.why = "not ro/en letters: noise"
            continue
        parts, weights = [], []
        if middle and t.rms_db is not None and middle[0] <= t.rms_db <= middle[1]:
            pass  # a third loudness level: neither side's for sure
        elif loud.informative and t.rms_db is not None:
            parts.append(W_LOUD * loud.evidence(t.rms_db)); weights.append(W_LOUD)
        if W_BAND > 0 and band.informative and t.band_db is not None:
            parts.append(W_BAND * band.evidence(t.band_db)); weights.append(W_BAND)
        if math.isfinite(t.cosine):
            e = cos.evidence(t.cosine) if cos.informative else 0.0
            if t.cosine >= voice.victor_at:
                e = max(e, 1.0)
            if cos.informative or t.cosine >= voice.victor_at:
                parts.append(W_COS * e); weights.append(W_COS)
        if not weights:
            t.why = "no feature splits this call"
            continue
        t.score = sum(parts) / sum(weights)
        if t.score >= DECIDE_AT:
            t.label = ME
        elif t.score <= -DECIDE_AT:
            t.label = OTHER
        t.why = f"score {t.score:+.2f}"
    return {"loudness_db": loud.json() | {"middle": middle and [round(middle[0], 1), round(middle[1], 1)]},
            "band_db": band.json() | {"weight": W_BAND}, "cosine": cos.json(),
            "voiceprint": "on" if voice.available else f"off ({voice.error})"}


# --------------------------------------------------------------------------- whisper


def transcribe(audio: np.ndarray, model: str) -> dict:
    import mlx_whisper  # noqa: PLC0415

    def run(language):
        with open(os.devnull, "w") as dev, contextlib.redirect_stdout(dev):
            return mlx_whisper.transcribe(
                audio, path_or_hf_repo=model, language=language, verbose=None, word_timestamps=True,
                # Off: on a long file, conditioning on the previous text is how one bad segment
                # turns into a loop repeating itself to the end.
                condition_on_previous_text=False,
                hallucination_silence_threshold=2.0,
            )

    result = run(None)
    if result.get("language") not in ("ro", "en"):
        # Victor speaks Romanian or English; anything else is the detector misled by the line.
        log(f"language detected as {result.get('language')!r}, again as Romanian")
        result = run("ro")
        result["language"] = "ro"
    return result


def is_hallucination(seg: dict) -> bool:
    text = str(seg.get("text", "")).strip()
    if not text:
        return True
    if seg.get("no_speech_prob", 0) > 0.6 and seg.get("avg_logprob", 0) < -1.0:
        return True
    return seg.get("compression_ratio", 0) > 2.4


# --------------------------------------------------------------------------- output


def clock(seconds: float) -> str:
    s = int(seconds)
    return f"{s // 3600}:{s % 3600 // 60:02d}:{s % 60:02d}" if s >= 3600 else f"{s // 60}:{s % 60:02d}"


def header(meta: dict, duration: float) -> list[str]:
    name = (meta.get("name") or "").strip()
    number = (meta.get("number") or "").strip()
    who = f"{name} · {number}" if name and number else name or number or "unknown number"
    direction = {"in": "↙ Incoming", "out": "↗ Outgoing"}.get(meta.get("direction"), "Call")
    started = meta.get("startedAt")
    when = time.strftime("%a %d %b %Y, %H:%M", time.localtime(started / 1000)) if started else "?"
    secs = meta.get("durationSec")
    secs = float(secs) if isinstance(secs, (int, float)) and secs > 0 else duration
    sim = meta.get("sim")
    parts = [direction] + ([f"SIM {sim}"] if sim not in (None, "") else []) + [when, clock(secs)]
    return [f"📞 {who}", " · ".join(parts)]


def lines(turns: list[Turn]) -> list[str]:
    """One line per turn; consecutive turns of the same labelled speaker under 1.5 s apart are one
    line (the segments file keeps them apart)."""
    out: list[tuple[Turn, str]] = []
    for t in turns:
        if out and t.label and out[-1][0].label == t.label and t.start - out[-1][0].end < 1.5:
            first, text = out[-1]
            out[-1] = (Turn(first.start, t.end, text, first.segment, label=t.label), f"{text} {t.text}")
        else:
            out.append((t, t.text))
    tag = {ME: f"🎙️ {ME}: ", OTHER: f"📞 {OTHER}: ", None: ""}
    return [f"[{clock(t.start)}] {tag[t.label]}{text}" for t, text in out]


def write_atomic(path: Path, text: str) -> None:
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(text, encoding="utf-8")
    os.replace(tmp, path)


def watch_parent() -> None:
    """Victor Net restarted (a deploy, `kill`): this run is nobody's now, and the next instance
    starts it again. Without this, two would transcribe the same call."""
    parent = os.getppid()

    def loop():
        while True:
            time.sleep(2)
            if os.getppid() != parent:
                os._exit(3)

    threading.Thread(target=loop, daemon=True, name="parent-watch").start()


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--audio", required=True, type=Path)
    p.add_argument("--meta", type=Path)
    p.add_argument("--model", default="mlx-community/whisper-large-v3-turbo")
    p.add_argument("--fallback-model", default="mlx-community/whisper-large-v3-turbo")
    p.add_argument("--speaker-model", type=Path)
    p.add_argument("--voiceprint", type=Path)
    p.add_argument("--ffmpeg", default="ffmpeg")
    p.add_argument("--no-parent-watch", action="store_true")
    a = p.parse_args(argv)
    if not a.no_parent_watch:
        watch_parent()

    t0 = time.time()
    meta = json.loads(a.meta.read_text()) if a.meta and a.meta.exists() else {}
    audio = load_audio(a.audio, a.ffmpeg)
    duration = len(audio) / SR
    if duration < 0.5:
        raise RuntimeError(f"the recording holds {duration:.1f}s of audio")
    model = a.model
    if model.startswith(("/", "~", ".")):
        local = Path(model).expanduser()
        if local.is_dir():
            model = str(local)
        else:
            # Victor's LoRA moved or was deleted: the stock model still transcribes.
            log(f"model folder missing, using {a.fallback_model}")
            model = a.fallback_model

    log(f"{duration:.0f}s of audio, model {Path(model).name}")
    result = transcribe(audio, model)
    t1 = time.time()
    frames = Frames.of(audio)
    probe_loud = two_clusters([frames.span(float(s["start"]), float(s["end"]))[0] for s in result["segments"]],
                              [float(s["end"]) - float(s["start"]) for s in result["segments"]], min_gap=5.0)
    probe_band = two_clusters([frames.span(float(s["start"]), float(s["end"]))[1] for s in result["segments"]],
                              [float(s["end"]) - float(s["start"]) for s in result["segments"]], min_gap=6.0)
    turns: list[Turn] = []
    for i, seg in enumerate(result.get("segments", [])):
        if is_hallucination(seg):
            continue
        turns.extend(split_segment(seg, i, frames, probe_loud, probe_band))
    voice = Voice(a.speaker_model, a.voiceprint)
    calibration = label_turns(turns, frames, audio, voice)
    labelled = sum(1 for t in turns if t.label)

    stem = a.audio.with_suffix("")
    doc = {
        "audio": a.audio.name, "meta": meta, "duration_s": round(duration, 1),
        "model": Path(model).name, "language": result.get("language"),
        "calibration": calibration, "transcribe_s": round(t1 - t0, 1),
        "segments": [t.json() for t in turns],
    }
    write_atomic(stem.with_suffix(".segments.json"), json.dumps(doc, ensure_ascii=False, indent=1))
    body = header(meta, duration) + [""] + lines(turns)
    if not turns:
        body.append("(no speech found)")
    write_atomic(stem.with_suffix(".txt"), "\n".join(body) + "\n")
    log(f"done in {time.time() - t0:.0f}s: {len(turns)} turns, {labelled} labelled, "
        f"language {result.get('language')}, loudness {calibration['loudness_db']['why']}, "
        f"band {calibration['band_db']['why']}, voiceprint {calibration['voiceprint']}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:  # noqa: BLE001
        log(f"failed: {type(exc).__name__}: {exc}")
        sys.exit(1)
