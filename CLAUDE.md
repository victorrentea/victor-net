# Victor Net

Menu bar app: **the phone's icon** (its cellular bars: live on its hotspot, from its last answer
over Bluetooth or the home Wi-Fi otherwise), the traffic and latency of the network in use next to the phone's SIMs, and
everything this Mac does with Victor's Android phone (`victor-phone-addons`): asking it for its
hotspot over Bluetooth, its roaming allowance (set from here: plan, reset day, packages, *123#),
⏸ Claude on roaming data. **Not the Wi-Fi menu** (2026-11-12): listing and joining networks is
macOS's own item again. Extracted from
`victor-mac` on 2026-10-20; public repo `victorrentea/victor-net`, branch `main`.

**Read the doc of the zone before touching its code** — the details there are load-bearing:

| doc | covers |
|---|---|
| [docs/victor-net.md](docs/victor-net.md) | the icon, `PhoneLink` (signal every 5 s over the hotspot), the menu: this network + the SIMs (5 s average, best of the hour), latency probe, ⚡ speed test |
| [docs/hotspot-fallback.md](docs/hotspot-fallback.md) | 🛜 asking the phone for its hotspot when offline (Bluetooth as the trigger, the Samsung routine, the home geofence) |
| [docs/clipboard.md](docs/clipboard.md) | 📋 the clipboard shared with the phone: the three ways, the mailbox, `CLIP_KEY` |
| [docs/calls.md](docs/calls.md) | 📞 calls recorded on the phone: fetched over USB (`adb forward`) or the phone's network, transcribed locally (`tools/calls/call_transcribe.py`, mlx-whisper), Victor / Other by loudness + voiceprint, the 📞 Calls submenu, the "Call with … - N words" overlay |
| [docs/link-stalls.md](docs/link-stalls.md) | ⚠️ the link in use freezing again and again (phone `/status` timeouts, failed handshakes): `LinkStallDetector` (≥3 stalls of 5–120 s in 15 min, the beat), the toast (once per 30 min), the menu row, the Wi-Fi band row and the 2.4 GHz warning, the log replays |
| [docs/roaming-warning.md](docs/roaming-warning.md) | 📶 roaming allowance: the phone's reading, the reserve, the meter, ⏸ Pause Claude (`~/.victor-net/roaming-data.json`, read by `~/.claude/hooks/roaming-gate.sh`) |

- **Build**: `swift build && swift test`
- **Deploy after any code change**: `git push`, `./build-app.sh`, then restart by PID:
  `kill $(cat /tmp/VictorNet.pid); open "/Applications/Victor Net.app"`. Never `pkill`, never
  the bundle binary.
- **Login item**: `./install-startup.sh` (LaunchAgent `ro.victorrentea.victor-net`).
- **Test hooks**: `127.0.0.1:55126`, listed in `HttpServer.swift`. **Log**: `/tmp/victor-net.log`.
- **Public repo**: no personal paths, no phone address, no SSID, no home in the code — all of
  that is `~/.victor-net/config.env` (`Config.swift`).
- The phone half (signal + roaming JSON on `:55126/status`, the beacon, the reserve) is in
  `~/workspace/victor-phone-addons`.
