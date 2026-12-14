#!/usr/bin/env python3
"""A fake phone call to test `call_transcribe.py` on, with its ground truth. Docs: docs/calls.md.

    python synth_call.py --out /tmp/synth/call.m4a [--me-pcm day.s16le16k.pcm --me-clips clips.json]

The recording is shaped like the phone's: ONE mono channel, AAC 16 kHz 32 kbit/s. "Me" is loud and
full-band; "Other" is `--other-gain-db` quieter and squeezed through a 300–3400 Hz phone band, the
way the downlink arrives mixed in. Me is a macOS voice (`say`, written to a file, never played) or,
with `--me-pcm`, real clips of the enrolled speaker cut from a 16 kHz s16le recording at the
offsets in `--me-clips` (`[{"at": seconds, "dur": seconds}, …]`), so the voiceprint is exercised
too. Writes `<out>.truth.json`: `[{"start", "end", "speaker": "Victor"|"Other"}]`.
"""

from __future__ import annotations

import argparse
import json
import random
import subprocess
import tempfile
from pathlib import Path

import numpy as np

SR = 16000

OTHER_LINES = [
    "Alo, bună ziua, sunt de la service, vă sun în legătură cu mașina.",
    "Da.",
    "Am verificat frânele și trebuie schimbate plăcuțele din față.",
    "Mhm, da, înțeleg.",
    "Costul ar fi în jur de opt sute de lei, cu manopera inclusă.",
    "Putem să o facem mâine dimineață, dacă vă convine.",
    "Bine.",
    "Atunci vă aștept mâine la ora nouă. O zi bună!",
]
ME_LINES = [
    "Bună ziua, da, vă ascult, spuneți-mi ce ați găsit.",
    "Și cât ar costa toată treaba, aproximativ?",
    "Bine, și cât durează lucrarea, o zi întreagă?",
    "Perfect, atunci o aduc mâine dimineață la prima oră.",
    "Mulțumesc frumos, la revedere.",
]


def say(text: str, voice: str, tmp: Path) -> np.ndarray:
    aiff = tmp / f"{abs(hash((text, voice)))}.aiff"
    subprocess.run(["say", "-v", voice, "-o", str(aiff), text], check=True)
    return decode(aiff)


def decode(path: Path, *filters: str) -> np.ndarray:
    cmd = ["ffmpeg", "-nostdin", "-v", "error", "-i", str(path)]
    if filters:
        cmd += ["-af", ",".join(filters)]
    out = subprocess.run(cmd + ["-f", "f32le", "-ac", "1", "-ar", str(SR), "-"], capture_output=True, check=True)
    return np.frombuffer(out.stdout, dtype=np.float32).copy()


def phone_band(x: np.ndarray, tmp: Path) -> np.ndarray:
    raw = tmp / "band.f32"
    x.astype(np.float32).tofile(raw)
    out = subprocess.run(
        ["ffmpeg", "-nostdin", "-v", "error", "-f", "f32le", "-ar", str(SR), "-ac", "1", "-i", str(raw),
         "-af", "highpass=f=300,lowpass=f=3400,lowpass=f=3400", "-f", "f32le", "-"],
        capture_output=True, check=True)
    return np.frombuffer(out.stdout, dtype=np.float32).copy()


def normalise(x: np.ndarray, dbfs: float) -> np.ndarray:
    rms = float(np.sqrt(np.mean(x**2))) or 1e-9
    return x * (10 ** (dbfs / 20) / rms)


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--out", required=True, type=Path)
    p.add_argument("--me-voice", default="Daniel")
    p.add_argument("--other-voice", default="Ioana")
    p.add_argument("--me-pcm", type=Path)
    p.add_argument("--me-clips", type=Path)
    p.add_argument("--other-gain-db", type=float, default=-12.0)
    p.add_argument("--no-band", action="store_true", help="HD Voice: the other side keeps its high band")
    p.add_argument("--seed", type=int, default=7)
    p.add_argument("--gap", type=float, nargs=2, default=(0.25, 0.9), metavar=("MIN", "MAX"),
                   help="silence between turns, seconds: tight gaps make whisper merge two speakers in a segment")
    a = p.parse_args()
    rnd = random.Random(a.seed)

    with tempfile.TemporaryDirectory() as t:
        tmp = Path(t)
        if a.me_pcm:
            pcm = np.memmap(a.me_pcm, dtype="<i2", mode="r")
            clips = json.loads(a.me_clips.read_text())
            me = [np.asarray(pcm[int(c["at"] * SR): int((c["at"] + c["dur"]) * SR)], dtype=np.float32) / 32768
                  for c in clips]
        else:
            me = [say(s, a.me_voice, tmp) for s in ME_LINES]
        other = [say(s, a.other_voice, tmp) for s in OTHER_LINES]
        other = [x if a.no_band else phone_band(x, tmp) for x in other]
        me = [normalise(x, -18) for x in me]
        other = [normalise(x, -18 + a.other_gain_db) for x in other]

        # Alternate, starting with the other side ("Alo?"); short replies land between my clips.
        pieces, truth, cursor = [], [], 0.0
        queue = []
        oi, mi = 0, 0
        while oi < len(other) or mi < len(me):
            if oi < len(other):
                queue.append(("Other", other[oi])); oi += 1
            if mi < len(me):
                queue.append(("Victor", me[mi])); mi += 1
        for who, x in queue:
            gap = rnd.uniform(*a.gap)
            pieces.append(np.zeros(int(gap * SR), dtype=np.float32))
            cursor += gap
            truth.append({"start": round(cursor, 3), "end": round(cursor + len(x) / SR, 3), "speaker": who})
            pieces.append(x.astype(np.float32))
            cursor += len(x) / SR
        pieces.append(np.zeros(SR // 2, dtype=np.float32))
        mix = np.concatenate(pieces)
        # A line is never silent: a little hiss under everything, as on the phone.
        mix = mix + np.random.default_rng(a.seed).normal(0, 10 ** (-62 / 20), len(mix)).astype(np.float32)
        raw = tmp / "mix.f32"
        mix.astype(np.float32).tofile(raw)
        a.out.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "f32le", "-ar", str(SR), "-ac", "1",
                        "-i", str(raw), "-c:a", "aac", "-b:a", "32k", "-ar", str(SR), "-ac", "1", str(a.out)],
                       check=True)
    a.out.with_suffix(".truth.json").write_text(json.dumps(truth, indent=1))
    print(f"{a.out}: {len(mix) / SR:.1f}s, {len(truth)} turns")


if __name__ == "__main__":
    main()
