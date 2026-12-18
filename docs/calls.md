# 📞 Calls recorded on the phone: fetched, transcribed, listed

Victor, 2026-12-14: *"the call recordings must be brought to the Mac when it sees USB, or sooner
e.g. over the hotspot, and transcribed locally on the Mac. They should show up somehow in the menu
of the GSM-signal menu bar icon."* And: *"can you diarize, to tell my voice from the other
person's?"*

The phone records every call (`CallRecorder` in `victor-phone-addons`; how and why it hears the
other side, and the wire protocol: its `docs/call-recording.md`). Here: `CallInbox.swift` fetches,
`CallTranscriber.swift` runs `tools/calls/call_transcribe.py`, `StatusMenu.callsItem` lists them.

## Fetching (`CallInbox`)

- **The Mac pulls; the phone never pushes.** This Mac opens no port (as for files, docs/clipboard.md).
  Every 15 s: is the phone on the cable, is there a way at all; with one, `GET /calls` (signed like
  `/status`), and at once when a way appears or the phone's signed `/status` says `"calls": <n>`
  with n > 0 — read every 5 s on the hotspot, so a call there arrives seconds after hanging up.
- **Ways, in order**: the **USB cable** — `adb devices -l`, the phone told from the tablet by its
  `ro.serialno` (`PHONE_SERIAL` or the file `PHONE_SERIAL_FILE` in `config.env`; each other device is
  asked once), then `adb -s <serial> forward tcp:55136 tcp:55126` and `http://127.0.0.1:55136`;
  else **the phone's own address**: the hotspot's gateway, or `PhoneLan.homeAddress` on the home
  Wi-Fi. **Never Railway or the internet**: a call does not leave the two devices.
- `/calls` → `{"sealed": …}` opened with `CLIP_KEY` (`ClipCrypto.openData`) → each call's id, size,
  own key and meta. `/calls/file?id=` → `FileFrames` decrypted with that key into
  `<CALLS_DIR>/YYYY-MM/<id>.m4a` (month of the call's start, this Mac's time zone), the meta
  verbatim beside it as `<id>.json`, and **only then** `/calls/done?id=`. A lost ack costs nothing:
  the next listing offers the call again and an audio file of the right size skips straight to the ack.
- A call whose id is not a plain file name, or whose size or key is unusable, is left on the phone
  (`CallInboxPolicy.parseListing`). The serial queue fetches one call at a time.
- `CALLS_DIR` defaults to `~/Calls`.
- **Transcripts are kept forever, the audio is not** (Victor, 2026-12-14: *„recordurile audio - nu;
  doar transcripturile … forever”*). `<id>.txt`, `<id>.segments.json` and `<id>.json` are never
  deleted, and no code in Victor Net may add a cleanup of them. The `.m4a` goes
  `CALLS_AUDIO_KEEP_DAYS` (30) days after its transcript was written (`CallRetention`,
  `CallTranscriber.pruneAudio`, at start and after each transcript); a call that failed or still
  waits keeps its audio. The call stays in the menu, with ⌥ ▶︎ greyed out. The phone's copy goes 30
  days after the Mac's ack.

## Transcribing (`CallTranscriber` → `call_transcribe.py`)

- One at a time, **niced** (`nice -n 15`), with `CALLS_PYTHON` (mlx-whisper, numpy, onnxruntime).
  The model is `CALLS_WHISPER_MODEL` (Victor's LoRA), stock `mlx-community/whisper-large-v3-turbo`
  when the folder is missing; language auto, and anything but Romanian or English is redone as
  Romanian. `condition_on_previous_text` is off: on a long file it is how one bad segment loops.
  A 33 s call took 3 s, a 46 s one 3–4 s (M-series, with Victor Mac's whisper also loaded).
- **The files are the state**: `<id>.txt` = done; `<id>.error` = failed, the reason inside, ⚠️ in
  the menu, a click retries; neither = waiting, picked up again at the next start. The script
  writes `<id>.segments.json`, then `<id>.txt`, each by a rename, and exits when Victor Net does
  (it watches its parent), so a restart never leaves two running on one call. Timeout: twice the
  call plus 5 min, at least 10 min, then the child is stopped by its own PID.
- `<id>.txt`: the header (name · number, ↙/↗, SIM, date, duration), then `[m:ss] 🎙️ Victor: …` /
  `[m:ss] 📞 Other: …` / `[m:ss] …` when unsure. Consecutive lines of one speaker under 1.5 s apart
  are joined there; `<id>.segments.json` keeps every turn with `start`, `end`, `text`, `label`,
  `rms_db`, `band_db`, `cosine`, `score` and `why`, plus the call's `calibration`.
- Nothing of what was said goes to the log: only durations, counts and the calibration's numbers.

## Who spoke

**One mono channel**: Victor's mouth is centimetres from the microphone; the other side is the
downlink mixed in, quieter. So each turn is judged on features **relative to the call itself**,
never against a fixed level (a phone held differently, a loud street, speakerphone):

- **Loudness** (dB over the turn's active 20 ms frames, energy mean): Otsu's two-cluster split,
  duration-weighted, believed only with ≥ 5 dB between the means, ≥ 1.5 pooled σ, and ≥ 5 % of
  the speech on each side; the louder side is Victor. **A third level** — either side splitting
  again by ≥ 5 dB — makes the inner part (next to the other side) say nothing (`third_level`).
- **Victor's voiceprint** (wespeaker ResNet34 + `voiceprint.npz`, Victor Mac's speaker-id, the
  embedder copied as `kaldi_fbank.py`, run on CPU), on turns with ≥ 1.5 s of words: relative too
  (the two clusters of cosines, believed only when the higher one reaches 0.25), and a cosine ≥
  the voiceprint's `victor_at` (0.45) counts for Victor whatever the split. The voiceprint was
  enrolled on Zoom/lavalier audio; *"a voiceprint measures a microphone as much as a voice"*
  (`victor-speaker-training/README.md`), so on a phone it is a supporting vote, not the judge.
- **The high band** (3.8–7.6 kHz against 0.2–3.4 kHz) is measured and written, **weighed 0**
  (`CALLS_BAND_WEIGHT`): the expectation was a narrowband downlink, but on the first real call
  (VoLTE) the other side had *more* high band than Victor's own voice (−13 vs −17 dB).
- **Turns, not segments**: whisper's segment often holds both sides (a quick "da" inside his
  sentence). Each word gets the loudness of its own frames; the sides are smoothed (median of 3,
  not at the ends), runs under 2 words or 0.7 s fold into a neighbour unless ≥ 1 s of silence
  separates them, and each run is a turn, measured on **its words only** — the gaps between them
  may hold the other side's words whisper skipped.
- **Three answers**: the weighted evidence (each feature ±1 at its cluster's mean, clipped to ±2)
  ≥ +0.5 → Victor, ≤ −0.5 → Other, else no label. No feature splitting the call (one voice, a
  voicemail) → nothing labelled. Text in another alphabet is whisper over noise → no label.

**Measured** (`tools/calls/synth_call.py` + `score_labels.py`, band weighed 0): six synthetic
calls of 45 s, the other side a macOS voice (`say -v Ioana`, written to a file, never played) 6–12
dB down, phone-band or full-band; Victor either a macOS voice or real clips of his own from a
recorded workshop day; gaps between turns 0.25–0.9 s or 0.05–0.2 s (so whisper merges speakers).
**66 turns, 65 right, 1 wrong** (0.8 s: the quiet tail of one of his clips called Other), coverage
92–100 %; the same with or without the voiceprint. Synthetic calls are easy: the levels are steady.

**The first real call** (14 Dec 2026, 33 s, Victor talking into his phone and into a second one in the
same room, so his voice on both sides): his phone −42 dB, the second one −48, one loud stretch −28.
Before `third_level` the split fell between −42 and −28 and two of his stretches were called
Other; with it: the second phone's stretch Other, the loud one Victor, his −42 ones unlabelled. The voiceprint
could not help (his voice on both sides; cosines 0.14–0.44). **Provisional**: the calibration waits
for real calls with somebody else on the line (and possible acoustic leakage between the two
phones in that test).

## The menu

```
📞 Calls ›   ↙ Ana                  6m ago · 0:33   ← click: the transcript; ⌥: ▶︎ play; ⌘: reveal in Finder
             ↗ 0700 123 456 ⏳      1d ago · 3:12   ← transcribing / waiting: a click plays the audio
             ↙ Ion ⚠️            4d ago · 1:02:05   ← failed: a click tries again, the reason in the tooltip
             ──────────
             ⌥ ▶︎ play the audio · ⌘ reveal in Finder    (greyed)
             Open Calls Folder
```

The last 15, newest first, after the speed test and before the roaming group. The name is the
call log's contact name, else the number. How long ago and how long it lasted sit in a
right-aligned column (one right tab stop in each row's attributed title, past the widest name);
the exact day and hour (`14:02`, `Yesterday 14:02`, `Mon 14:02`, `3 Dec 14:02`) are in the tooltip.
Native items, alternates on ⌥ / ⌘.

## The overlay when a transcript is ready

`Call with <who> - <n> words` (Victor's exact words, 2026-12-14; `<who>` = contact name, else the
number, `<n>` = words in the transcript), **Open** / **Dismiss**, 5 s, kept while hovered. The
clipboard toast's panel (`ClipToast.present`): top-right, our own panel, no notification
permission, never takes the focus.

## Hooks

`GET /test/calls/state`, `/test/calls/poll`, `/test/calls/menu`, `/test/calls/retry?id=`,
`/test/calls/transcribe?path=<m4a>` (copied into `<CALLS_DIR>/test/` and transcribed there: no
phone needed, nothing written next to the caller's path), `/test/calls/toast?name=…&words=…&png=1`.
`/test/state` → `calls`. Log lines start with 📞 (fetching) and 📝 (transcribing).

Python: `$CALLS_PYTHON -m unittest tools/calls/test_call_transcribe.py`.
