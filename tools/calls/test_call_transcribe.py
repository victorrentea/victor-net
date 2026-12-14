"""The label decision of `call_transcribe.py`, without whisper or audio files.

    $CALLS_PYTHON -m unittest tools/calls/test_call_transcribe.py
"""

import math
import sys
import unittest
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).parent))
import call_transcribe as c  # noqa: E402


def tone(seconds: float, db: float, band: bool, rng: np.random.Generator) -> np.ndarray:
    """Noise shaped like speech: full band (the near mouth) or cut to 300–3400 Hz (the downlink)."""
    x = rng.normal(0, 1, int(seconds * c.SR))
    if band:
        spec = np.fft.rfft(x)
        f = np.fft.rfftfreq(len(x), 1 / c.SR)
        spec[(f < 300) | (f > 3400)] = 0
        x = np.fft.irfft(spec, len(x))
    return (x / np.sqrt(np.mean(x**2)) * 10 ** (db / 20)).astype(np.float32)


class NoVoice:
    available = False
    victor_at = 0.45
    error = "none in the test"


class TwoClusters(unittest.TestCase):
    def test_two_loudness_groups_split_in_the_middle(self):
        s = c.two_clusters([-18, -17, -19, -30, -31, -29], [1] * 6, min_gap=5)
        self.assertTrue(s.informative, s.why)
        self.assertAlmostEqual(s.mid, -24, delta=0.5)
        self.assertGreater(s.evidence(-17), 0.9)
        self.assertLess(s.evidence(-31), -0.9)

    def test_one_voice_is_not_two(self):
        s = c.two_clusters([-18, -17.5, -19, -18.2, -17.8], [1] * 5, min_gap=5)
        self.assertFalse(s.informative)
        self.assertEqual(s.evidence(-17), 0.0)

    def test_a_side_with_almost_no_time_is_no_side(self):
        s = c.two_clusters([-18] * 30 + [-35], [1] * 31, min_gap=5)
        self.assertFalse(s.informative, s.why)

    def test_nan_and_none_are_ignored(self):
        s = c.two_clusters([None, float("nan"), -18, -17, -30, -31], [1] * 6, min_gap=5)
        self.assertTrue(s.informative)


class Labels(unittest.TestCase):
    def setUp(self):
        rng = np.random.default_rng(1)
        silence = lambda s: np.zeros(int(s * c.SR), dtype=np.float32)  # noqa: E731
        # Victor loud and full band, the other side 12 dB down and phone-band, alternating.
        parts, self.truth, t = [], [], 0.0
        for i in range(6):
            me = i % 2 == 0
            x = tone(2.5, -18 if me else -30, band=not me, rng=rng)
            parts += [x, silence(0.5)]
            self.truth.append((t, t + 2.5, c.ME if me else c.OTHER))
            t += 3.0
        self.audio = np.concatenate(parts) + rng.normal(0, 1e-4, int(t * c.SR)).astype(np.float32)
        self.frames = c.Frames.of(self.audio)

    def test_loud_full_band_is_victor_and_quiet_narrow_is_other(self):
        turns = [c.Turn(s, e, "cuvânt", i) for i, (s, e, _) in enumerate(self.truth)]
        cal = c.label_turns(turns, self.frames, self.audio, NoVoice())
        self.assertTrue(cal["loudness_db"]["informative"])
        self.assertTrue(cal["band_db"]["informative"])
        self.assertEqual([t.label for t in turns], [who for *_, who in self.truth])

    def test_noise_text_gets_no_label(self):
        turns = [c.Turn(s, e, "수리입니다" if i == 0 else "da", i) for i, (s, e, _) in enumerate(self.truth)]
        c.label_turns(turns, self.frames, self.audio, NoVoice())
        self.assertIsNone(turns[0].label)

    def test_a_segment_holding_both_sides_is_cut_at_the_change(self):
        # One whisper segment over the first two turns, a word every half second.
        words = [{"word": f" w{i}", "start": 0.1 + i * 0.5, "end": 0.5 + i * 0.5} for i in range(5)]
        words += [{"word": f" o{i}", "start": 3.1 + i * 0.5, "end": 3.5 + i * 0.5} for i in range(5)]
        seg = {"start": 0.0, "end": 5.6, "text": "".join(w["word"] for w in words), "words": words}
        loud = c.Split(True, -30, -18)
        band = c.Split(False)
        turns = c.split_segment(seg, 0, self.frames, loud, band)
        self.assertEqual([t.text for t in turns], ["w0 w1 w2 w3 w4", "o0 o1 o2 o3 o4"])

    def test_a_lone_word_far_from_the_rest_is_its_own_turn(self):
        words = [{"word": " da", "start": 3.2, "end": 3.6}]
        words += [{"word": f" w{i}", "start": 6.1 + i * 0.4, "end": 6.4 + i * 0.4} for i in range(5)]
        seg = {"start": 3.0, "end": 8.5, "text": "".join(w["word"] for w in words), "words": words}
        turns = c.split_segment(seg, 0, self.frames, c.Split(True, -30, -18), c.Split(False))
        self.assertEqual([t.text for t in turns], ["da", "w0 w1 w2 w3 w4"])


class Text(unittest.TestCase):
    def test_lines_join_one_speaker_and_keep_the_unsure_apart(self):
        turns = [
            c.Turn(0, 1, "Alo?", 0, label=c.OTHER),
            c.Turn(1.2, 2, "Bună,", 1, label=c.ME),
            c.Turn(2.3, 4, "ce faci?", 1, label=c.ME),
            c.Turn(65, 66, "hm", 2),
        ]
        self.assertEqual(c.lines(turns), [
            "[0:00] 📞 Other: Alo?", "[0:01] 🎙️ Victor: Bună, ce faci?", "[1:05] hm"])

    def test_header(self):
        meta = {"name": "Ana", "number": "0700", "direction": "in", "sim": "Vic", "durationSec": 33,
                "startedAt": 1797276295914}
        head = c.header(meta, 33.4)
        self.assertEqual(head[0], "📞 Ana · 0700")
        self.assertTrue(head[1].startswith("↙ Incoming · SIM Vic · "), head[1])
        self.assertTrue(head[1].endswith(" · 0:33"))

    def test_clock(self):
        self.assertEqual(c.clock(5), "0:05")
        self.assertEqual(c.clock(3725), "1:02:05")
        self.assertTrue(math.isfinite(c.COS_ABSOLUTE_ME))


if __name__ == "__main__":
    unittest.main()
