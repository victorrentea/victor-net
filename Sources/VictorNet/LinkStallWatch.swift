import AppKit

/// ⚠️ The live side of `LinkStallDetector`: fed by `PhoneLink` (the phone's `/status` timing out on
/// its hotspot) and `LatencyProbe` (handshakes failing), told about network changes every second
/// and about sleep / wake; raises the toast, keeps the menu row, logs one line per stall and per
/// decision. docs/link-stalls.md. Independent of Victor Mac (Victor, 2026-12-14).
final class LinkStallWatch {
    private(set) var detector = LinkStallDetector()
    /// The network in use and the Wi-Fi channel, from `NetworkState`.
    var network: () -> NetworkID? = { nil }
    var channel: () -> WifiChannel? = { nil }
    /// The toast's "Details": the menu opens on the row.
    var openMenu: (() -> Void)?
    private let toast: ClipToast
    private var lastEvaluated = Date.distantPast
    /// The last lines this logged, for `/test/linkstall/state`.
    private(set) var recent: [String] = []
    private(set) var toasts = 0

    init(toast: ClipToast) {
        self.toast = toast
    }

    func start() {
        detector.observe(network: network()?.key, at: Date())
        detector.transition("start", at: Date())
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.detector.transition("sleep", at: Date())
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.detector.transition("wake", at: Date())
        }
    }

    /// Every second (`TrafficMonitor.onChange`): the network in use; every 5 s, the decision.
    func tick() {
        let now = Date()
        detector.observe(network: network()?.key, at: now)
        if now.timeIntervalSince(lastEvaluated) >= 5 { evaluate(now: now) }
    }

    /// "Hotspot", "Wi-Fi", "Ethernet": the toast's and the row's word for the link.
    var linkName: String {
        switch network()?.kind {
        case "hotspot": return "Hotspot"
        case "wired": return "Ethernet"
        default: return "Wi-Fi"
        }
    }

    private var where_: String {
        (network()?.name ?? "no network") + (channel().map { ", \($0.short)" } ?? "")
    }

    /// A run of unanswered checks ended. Main thread.
    func stall(from start: Date, to end: Date, source: LinkStallSource) {
        let verdict = detector.record(start: start, end: end, source: source)
        let piece = "\(LinkStallText.duration(end.timeIntervalSince(start))) (\(source.rawValue))"
        switch verdict {
        case .noNetwork:
            say("📶 link stall \(piece) — ignored: no network in use")
        case .settling(let why):
            say("📶 link stall \(piece) on \(where_) — ignored: settling after \(why)")
        case .filed(let n):
            guard let s = detector.latest() else { return }
            let merged = s.sources.count > 1 || s.seconds > end.timeIntervalSince(start) + 0.5
                ? ", merged into \(LinkStallText.duration(s.seconds)) (\(s.sources.map(\.rawValue).joined(separator: " + ")))" : ""
            let why = LinkStallDetector.counts(s) ? "counts, \(n) in \(Int(LinkStallRule.window / 60)) min"
                : s.seconds < LinkStallRule.minStall ? "a blip (< \(Int(LinkStallRule.minStall)) s)"
                : "an outage (> \(Int(LinkStallRule.maxStall)) s), not a stall"
            say("📶 link stall \(piece)\(merged) on \(where_) — \(why)")
        }
        evaluate(now: end)
    }

    private func evaluate(now: Date) {
        lastEvaluated = now
        switch detector.evaluate(now: now) {
        case .none, .hold(nil, _, _):
            break
        case .fire(let c):
            let (label, what) = LinkStallText.toast(c, link: linkName, band: channel()?.short)
            say("⚠️ link-stall alarm: \(LinkStallText.headline(c, link: linkName)) (\(LinkStallText.tally(c))), "
                + "longest \(LinkStallText.duration(c.longest)), on \(where_) — toast shown")
            show(label, what)
        case .hold(let c?, let news, let ago):
            guard news else { break }
            say("⚠️ link-stall alarm holds: \(LinkStallText.headline(c, link: linkName)) (\(LinkStallText.tally(c))) on \(where_) — "
                + "no toast: the last was \(LinkStallText.duration(ago)) ago (one per \(Int(LinkStallRule.realarm / 60)) min)")
        case .recovered(let lasted, let n):
            say("📶 link stalls recovered on \(where_): none for \(Int(LinkStallRule.recoverAfter / 60)) min "
                + "(the episode lasted \(LinkStallText.duration(lasted)), \(n) stalls)")
        }
    }

    private func show(_ label: String, _ what: String) {
        toasts += 1
        toast.present(label: label, what: what, buttons: [
            .init(title: "Details", primary: true) { [weak self] in self?.openMenu?() },
            .init(title: "Dismiss") {},
        ], stay: 20, wrap: 300)
    }

    private func say(_ line: String) {
        netInfo(line)
        recent.append(line)
        if recent.count > 30 { recent.removeFirst(recent.count - 30) }
    }

    /// The menu row while an episode lasts: what, how often, and the details for its tooltip.
    var row: (title: String, status: String, detail: String)? {
        guard detector.active, let c = detector.current(now: Date()) else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return (LinkStallText.headline(c, link: linkName), LinkStallText.tally(c),
                "last \(LinkStallText.duration(c.last.seconds)) at \(f.string(from: c.last.start))"
                + (channel().map { " · Mac on \($0.short)" } ?? ""))
    }

    var tooltip: String? {
        guard detector.active, let c = detector.current(now: Date()) else { return nil }
        return LinkStallText.details(c, band: channel()?.short, now: Date())
    }

    /// `GET /test/linkstall/simulate?n=4&every=210&dur=14`: n stalls of `dur` s, `every` s apart, the
    /// last one ending now, filed on the network in use as if they had happened; the toast's
    /// half-hour gap is waived. Logged like real ones, marked simulated.
    func simulate(n: Int, every: TimeInterval, dur: TimeInterval) {
        let now = Date()
        say("📶 link stall: simulating \(n) × \(Int(dur)) s every \(Int(every)) s (GET /test/linkstall/simulate)")
        var d = LinkStallDetector(network: network()?.key ?? "simulated")
        for i in (0..<n).reversed() {
            let end = now.addingTimeInterval(-Double(i) * every)
            _ = d.record(start: end.addingTimeInterval(-dur), end: end, source: .simulated)
        }
        detector = d
        stall(from: now.addingTimeInterval(-dur), to: now, source: .simulated)
    }

    /// `GET /test/linkstall/reset`: forget every stall, the episode and the toast's clock.
    func reset() {
        detector = LinkStallDetector(network: network()?.key, at: Date())
        say("📶 link stall: detector reset (GET /test/linkstall/reset)")
    }

    var stateJSON: [String: Any] {
        let now = Date()
        let c = detector.current(now: now)
        let f = ISO8601DateFormatter()
        f.timeZone = .current
        return [
            "network": orNull(detector.network),
            "channel": orNull(channel()?.label),
            "active": detector.active,
            "active_since": orNull(detector.activeSince.map(f.string)),
            "last_toast": orNull(detector.lastToast.map(f.string)),
            "toasts_this_run": toasts,
            "in_window": c?.count ?? 0,
            "period": orNull(c?.period.map(LinkStallText.period)),
            "row": orNull(row.map { "\($0.title) · \($0.status) · \($0.detail)" }),
            "stalls": (detector.network.flatMap { detector.stalls[$0] } ?? []).map {
                ["start": f.string(from: $0.start), "s": Int($0.seconds.rounded()),
                 "sources": $0.sources.map(\.rawValue), "counts": LinkStallDetector.counts($0)] as [String: Any]
            },
            "rule": ["min_stall_s": LinkStallRule.minStall, "max_stall_s": LinkStallRule.maxStall,
                     "count": LinkStallRule.count, "window_min": LinkStallRule.window / 60,
                     "settle_s": LinkStallRule.settle, "realarm_min": LinkStallRule.realarm / 60,
                     "recover_after_min": LinkStallRule.recoverAfter / 60],
            "log": recent,
        ]
    }
}
