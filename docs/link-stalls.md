# ⚠️ Link stalls: the alarm for a link that freezes again and again (2026-12-14)

**Why.** On 2026-12-14 Victor's 100-person Teams call (12:30–13:43) broke: the Mac's link to the
phone's hotspot froze for 15–27 s every ~3 minutes. The cause was Victor Mac paging an absent
Bluetooth speaker, on the radio that 2.4 GHz Wi-Fi shares with Bluetooth (the Mac sat on channel
11 at the venue); fixed there. This app's own log had the signature from **09:24**, three hours
before the call: `📱 phone status: The request timed out.` every 3–3½ min and `📶 back online after
12s`. Nobody looked. Victor: Victor Net raises the alarm itself.

## What counts as a stall

Two checks already run every 5 s on the network in use:

| check | a stall is | from → to |
|---|---|---|
| `PhoneLink` (the phone's `/status`, on its hotspot only) | requests in a row that **timed out** (`URLError.timedOut`; "offline" or "could not connect" is the network or the app gone, not a stall) | the first unanswered request's send → the next answer |
| `LatencyProbe` (TCP handshake to 1.1.1.1:443) | handshakes in a row that failed | the first failed handshake's start → the next one that succeeds |

Pieces that overlap or come within **10 s** of each other are one stall (both checks see the same
freeze; an answer squeezed between two timeouts). The handshake's spikes are not used: its
timeout is 3 s, under the 5 s a stall needs.

## The rule (`LinkStallRule`, pure in `LinkStall.swift`)

- A stall **counts** when it lasted **5–120 s**: shorter is a blip, longer is an outage or a sleep
  (the 📵 Offline row and the hotspot fallback own those).
- **Not the transitions**: a stall that starts within **60 s** after joining a network, losing it,
  a wake, a sleep or a start, or spans one, is ignored ("settling after …").
- **The alarm**: **≥ 3 counting stalls ended within 15 min** on the network in use (each network
  keeps its own stalls: a hop to the venue's Wi-Fi and back does not wipe the hotspot's).
- **The beat**: the starts of the last 30 min, the median gap, each gap divided by the beats it
  spans (one missed: 2×), at least two thirds of the gaps within ±25 % → "every ~3 min", or
  "every 3–3½ min" when the middle half of the beats spans two half-minutes (3:00 and 3:30
  alternating, as that day). No beat → "again and again".
- **Toast at most once per 30 min** while it lasts; the menu row stays the whole episode.
- **Recovered** = 10 min without a counting stall (dropping under three in the window is not
  enough: with a 3½-min beat that flapped every few minutes). One log line says so.

## What it shows

- **The toast** (the clip toast's panel, `ClipToast.present`, top right, never takes the focus,
  no system notification), up 20 s, kept while hovered, wrapped on up to three lines:
  `⚠️ Hotspot link stalls every 3–3½ min (5× in 15 min) — something on the Mac is hogging the
  radio · Mac on 2.4 GHz ch 11`. **Details** opens the menu; **Dismiss**.
- **The menu, at the top** while the episode lasts: `⚠️ Hotspot link stalls every 3–3½ min`,
  `5× in 15 min` on its right, and under it `last 14 s at 12:30 · Mac on 2.4 GHz ch 11`; the
  tooltip has the longest, the checks that saw it, and where to look.
- **The band**: under the hotspot's row while the Mac is on it, `Wi-Fi 5 GHz · ch 36 · 80 MHz`
  (CoreWLAN `wlanChannel`, read with the rest on `NetworkState`'s queue; `WifiChannel`). On
  **2.4 GHz** a warning at the top too, `Hotspot on 2.4 GHz — shares the radio with Bluetooth` /
  `set Band to 5/6 GHz on the phone`: a row, never a toast on its own. The Mac (M5, Wi-Fi 7) does
  6 GHz; the phone's hotspot Band was "2.4 GHz and 5 GHz" that day.

## The log (`/tmp/victor-net.log`): one line per stall, one per decision

```
📶 link stall 15 s (phone /status) on 📱 victor, 2.4 GHz ch 11 — counts, 3 in 15 min
📶 link stall 6 s (latency probe), merged into 15 s (phone /status + latency probe) on … — counts, 3 in 15 min
📶 link stall 20 s (latency probe) on 📱 victor — ignored: settling after network change
⚠️ link-stall alarm: Hotspot link stalls every 3–3½ min (3× in 15 min), longest 15 s, on 📱 victor, 2.4 GHz ch 11 — toast shown
⚠️ link-stall alarm holds: … — no toast: the last was 12 min ago (one per 30 min)
📶 link stalls recovered on 📱 victor: none for 10 min (the episode lasted 2.1 h, 41 stalls)
```

## Replays (`LinkStallTests`)

The real log, SSIDs renamed (`Tests/VictorNetTests/Fixtures/linkstall-*.log`), replayed as the app
would have lived it: a `phone status: The request timed out.` is a stall from 2 s before it (the
request's timeout) to `answering again`; `back online after Ns` one of the probe, N + 3 s long.

- **2026-12-14, 09:00–17:45**: first alarm **09:31:40** ("every 3–4 min", 3 stalls: 09:24, 09:28,
  09:31), then every 30 min (12:31:40 and 13:01:40 during the call), recovered at the end.
- **2026-12-07 and 2026-12-08**, on the hotspot all day: no alarm (1 and 2 stalls filed).

## Hooks

`GET /test/linkstall/state` (the stalls, the episode, the last toast, the last 30 log lines, the
rule), `GET /test/linkstall/simulate?n=4&every=210&dur=14&png=1` (stalls as if they had happened,
the half-hour gap waived; the toast drawn to `$TMPDIR/victor-net-linkstall-toast.png`),
`GET /test/linkstall/reset`, `GET /test/band/simulate/2.4|5|6|off`; `/test/menu/render` draws the
warning rows and a band row. Independent of Victor Mac: no call between the two apps.
