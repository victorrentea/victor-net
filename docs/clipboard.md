# 📋 Clipboard, shared with the phone

`ClipSync.swift` here; `ClipSync.kt`, `CopyWatch` and `Grab` in `victor-phone-addons`.

| direction | how | gesture |
|---|---|---|
| Mac → phone | straight to `:55126/clip` on the hotspot, plus the Railway mailbox; Bluetooth (`R /clip?c=…`) if the mailbox failed, or at once when the phone is in airplane mode (it cannot reach the mailbox), and only for a short clip | none |
| phone → Mac in airplane mode | **nothing yet**: the mailbox is its only way and the phone has no internet | — |
| phone → Mac | Railway mailbox, long-polled here | none when `CopyWatch` notices the copy; a copy it misses does not travel |

- **Sealed end to end**: AES-256-GCM with `CLIP_KEY` (64 hex digits) from `config.env`; the phone
  gets it from `tools/push-clip-key.sh`. The mailbox (`/api/clip/{mac,phone}` in
  `training-assistant`) holds ciphertext for five minutes and cannot read it. The `X-Bridge-Token`
  only keeps strangers out of the box. Clips are never logged in clear, on any of the three; until
  13 Nov 2026 the Mac's log kept the sealed `/clip?c=…` of a Bluetooth try, now only its route.
  The log is this user's only (0600) and rolls over at 5 MB.
- **An invisible window, because of Android**: a background app may write the clipboard but not
  read it; only a focused window can. `Grab` is that window, open for an instant.
- **`CopyWatch` opens it**: an accessibility service that sees a tap on Copy or a "Copied" toast.
  It is a guess: a copy with neither is not sent (the "Clip to Mac" Quick Settings tile that
  covered those was removed on 2026-11-07). KDE Connect's `logcat` trick was tried first and dropped: Android asks for each process,
  only with the app in front, so any restart turned it off silently.
- **Each clip carries an id and a time**, so the two ways of delivery cannot apply it twice and a
  ciphertext older than 10 min is refused. The ids seen are kept in memory only: within those 10
  min, a restart of either end would take the same ciphertext once more.
- **The toast is one line with only the first 3 characters**: `📋 From phone: abc…`
  (Victor, 25 Nov 2026; from 13 Nov it showed only the length). Enough to tell which copy arrived,
  too few to give away a password, a card or a code on a shared screen. A lone link shows its host: `🔗 From phone: example.com`.
- **The Mac logs each clip from the phone** (length and delay, never the text), a refused one
  (why), and the mailbox going quiet and back (once per outage), since a copy on 25 Nov 2026 at
  16:30 left no trace to tell whether it was missed on the phone or on the way.
- **A password copied on the Mac stays on the Mac**: a copy marked
  `org.nspasteboard.ConcealedType` (password managers) is not sent (13 Nov 2026; it was before).
  The phone does the same with a clip its source marked sensitive. A clip from the Mac
  is written on the phone as sensitive only when it holds a 16-digit number (a card), so Gboard's
  clipboard shows that one as dots and the rest in clear.
- **A file from the phone is asked about first** ("Save a file from the phone?", `FileInbox.ask`),
  since any app on the phone can Share one; `FILES_FROM_PHONE=auto` in the config takes them
  unasked. A screenshot for the clipboard is not asked about. Saved files are quarantined in
  `~/Downloads` like a browser download, and their names lose control and right-to-left characters.
- **An IBAN copied with spaces** (`RO49 AAAA 1B31 …`) reaches the phone without them
  (`ClipPolicy.forPhone`); the Mac's own clipboard keeps the spaced form.
- **The clipboard itself is text only**; files have their own way, below. **No Bluetooth phone →
  Mac**: this Mac publishes no RFCOMM service, and the phone's own second service never worked (see
  `victor-phone-addons/CLAUDE.md`).
- **A toast says it arrived** (`ClipToast`, Emma 2026-11-08): top-right of the screen under the
  pointer, 4 s, kept up while hovered, a click dismisses it. A clip that is only a web address
  (`http(s)://…`, `www.…`) gets "Open in Browser" and 9 s. A panel of our own, not a system
  notification: no permission, never steals the focus. The preview is 3 characters (above). `GET /test/clip/toast?text=…`
  shows one without touching the clipboard (`&png=<path>` also draws it to a file).
- **A "still here" every 30 min** (Victor, 22 Nov 2026): a sealed envelope with `from: "mac-alive"`
  and no text goes to the phone's mailbox at start, on wake and every 30 min, so the phone sees
  the Mac over the internet (`💻 on internet … < 35 min`) even when nothing is copied. It is skipped
  while a clip may still sit in the box (5 min), since that clip says the same. A phone app older
  than it refuses any `from` but `"mac"`, so it never pastes it.
- `GET /test/state` → `clip`: what went, by which way, and when. Never the text. `alive_ago_s` is the last "still here".

## 📥 Files and screenshots, phone → Mac

Share → **Mac Downloads** on the phone (`ShareToMac`, `FileOutbox.kt`) puts a file in `~/Downloads`
here (`FileInbox`). Every screenshot taken on the phone lands on this clipboard, unasked
(`ScreenshotWatch`, needs `READ_MEDIA_IMAGES`).

1. **Direct.** This Mac opens no port, so it pulls. A sealed offer (name, size, a key for that file,
   the phone's addresses) arrives through the mailbox and in `/status`, read every 5 s on the
   hotspot, so it also works with no internet. The file comes from `:55126/file` in encrypted frames
   (`FileFrames`), on any network the two share.
2. **Railway.** Not taken after 15 s, the phone uploads the same frames to `/api/file/{id}`
   (`file_relay.py` in `training-assistant`: memory only, 15 min at most, 40 MB) and offers it again.
3. **Or it gives up.** Not taken in 3 min, the file is deleted, from Railway too, and a notification
   says to share it again (Victor, 2026-11-07: nothing lands in the phone's Downloads). A screenshot
   goes silently: it is in the gallery anyway. Files a killed app left behind go the same way.

Not over Bluetooth: too slow for files, and the two ways above cover the real cases.
