#!/usr/bin/env python3
"""How right were the labels? `<id>.segments.json` against a `synth_call.py` truth file.

    python score_labels.py call.segments.json call.truth.json

Per turn, the true speaker is whoever holds most of its time. Prints coverage (labelled share of
the speech time), accuracy (right share of the labelled time) and every wrong turn."""
import json
import sys


def main() -> None:
    doc = json.load(open(sys.argv[1]))
    truth = json.load(open(sys.argv[2]))
    total = labelled = right = 0.0
    wrong = []
    for t in doc["segments"]:
        s, e = t["start"], t["end"]
        held = {}
        for x in truth:
            o = max(0.0, min(e, x["end"]) - max(s, x["start"]))
            held[x["speaker"]] = held.get(x["speaker"], 0) + o
        if not held or max(held.values()) == 0:
            continue
        who = max(held, key=held.get)
        d = e - s
        total += d
        if t["label"]:
            labelled += d
            if t["label"] == who:
                right += d
            else:
                wrong.append((s, e, t["label"], who, t.get("score")))
    print(f"coverage {labelled / total:.0%} of {total:.0f}s, accuracy {right / labelled if labelled else 0:.0%}, "
          f"turns {len(doc['segments'])}, wrong {len(wrong)}")
    for w in wrong:
        print("  wrong:", w)
    print("calibration:", json.dumps(doc["calibration"]))


if __name__ == "__main__":
    main()
