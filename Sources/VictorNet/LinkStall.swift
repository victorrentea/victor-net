import Foundation

/// ⚠️ **The link in use stalls again and again** (Victor, 2026-12-14). His 100-person Teams call
/// (12:30–13:43) broke because the Mac's link to the phone's hotspot froze for 15–27 s every
/// ~3 minutes — Victor Mac paging an absent Bluetooth speaker on the shared 2.4 GHz radio. This
/// app's own log had the signature from 09:24, three hours before the call (`📱 phone status: The
/// request timed out.` every ~3 min, `📶 back online after 12s`), and nobody looked. Now it looks.
///
/// Pure: every time is passed in, so a day's log can be replayed (`LinkStallTests`).
/// docs/link-stalls.md.
enum LinkStallSource: String, Equatable {
    /// The phone's `/status`, every 5 s on its hotspot (`PhoneLink`): unanswered requests in a row.
    case phone = "phone /status"
    /// The TCP handshake to 1.1.1.1 every 5 s (`LatencyProbe`): failed handshakes in a row.
    case probe = "latency probe"
    /// `GET /test/linkstall/simulate`.
    case simulated
}

/// One stretch where a check went unanswered: from the first unanswered request's send to
/// the next answer. Pieces from both checks that overlap (or nearly) are one stall.
struct LinkStall: Equatable {
    var start: Date
    var end: Date
    var sources: [LinkStallSource]
    var seconds: TimeInterval { end.timeIntervalSince(start) }
}

/// What the detector holds true now: the stalls repeat.
struct LinkStallCondition: Equatable {
    /// Stalls that count, ended within `LinkStallRule.window`.
    let count: Int
    /// The regular spacing of their starts, when there is one (`LinkStallDetector.period`):
    /// the median beat, and the middle half of the beats (3:00 and 3:30 alternating → 3–3½ min).
    let period: LinkStallPeriod?
    let last: LinkStall
    let longest: TimeInterval
}

enum LinkStallRule {
    /// A stall shorter than this is a blip.
    static let minStall: TimeInterval = 5
    /// Longer is an outage (or a sleep), not a stall: the 📵 Offline row and the hotspot fallback own those.
    static let maxStall: TimeInterval = 120
    /// This many stalls…
    static let count = 3
    /// …ended within this window make the alarm.
    static let window: TimeInterval = 15 * 60
    /// Joining a network, waking, starting: stalls that begin this soon after are the transition's.
    static let settle: TimeInterval = 60
    /// Two pieces closer than this are one stall (an answer squeezed between two timeouts).
    static let mergeGap: TimeInterval = 10
    /// The period is read off the stalls of this long a stretch.
    static let periodWindow: TimeInterval = 30 * 60
    /// An interval is "on the beat" within ±25 % of the period (missed beats: 2× or 3× it).
    static let periodTolerance = 0.25
    /// One toast at most in this long, while it persists.
    static let realarm: TimeInterval = 30 * 60
    /// Recovered = this long without a stall that counts (fewer than three in the window is not
    /// enough: with a 3½-min beat that dropped and came back every few minutes).
    static let recoverAfter: TimeInterval = 10 * 60
}

struct LinkStallPeriod: Equatable {
    let median: TimeInterval
    let low: TimeInterval
    let high: TimeInterval
}

enum LinkStallVerdict: Equatable {
    /// Filed; `inWindow` = the stalls that count in the window now, this one included if it does.
    case filed(inWindow: Int)
    case settling(String)
    case noNetwork
}

enum LinkStallDecision: Equatable {
    case none
    /// The condition holds and a toast is due.
    case fire(LinkStallCondition)
    /// The condition holds, the toast was shown less than `realarm` ago. `news`: a stall was
    /// added since the last decision (worth one log line).
    /// nil: the episode is still on but this network has no stall in the window (a hop away and back).
    case hold(LinkStallCondition?, news: Bool, toastedAgo: TimeInterval)
    /// It held, and `recoverAfter` passed without a stall: `lasted` since it first held, `stalls` counted meanwhile.
    case recovered(lasted: TimeInterval, stalls: Int)
}

struct LinkStallDetector {
    /// Per network key: the stalls (merged) of the last `periodWindow`.
    private(set) var stalls: [String: [LinkStall]] = [:]
    private(set) var network: String?
    /// Network changes, wakes, starts: (when, why).
    private var transitions: [(at: Date, why: String)] = []
    private(set) var activeSince: Date?
    private(set) var lastToast: Date?
    /// The starts of the stalls that counted since the episode began.
    private var episodeKeys: Set<Date> = []

    init(network: String? = nil, at: Date? = nil) {
        self.network = network
        if let at { transitions.append((at, "start")) }
    }

    /// The network in use now (its key; nil = none). A change is a transition.
    mutating func observe(network new: String?, at: Date) {
        guard new != network else { return }
        network = new
        transitions.append((at, new == nil ? "network gone" : "network change"))
    }

    /// A wake, a start: stalls around it are not the link's.
    mutating func transition(_ why: String, at: Date) {
        transitions.append((at, why))
    }

    /// A piece of a stall from one check, on the network in use when it ended.
    mutating func record(start: Date, end: Date, source: LinkStallSource) -> LinkStallVerdict {
        guard let key = network else { return .noNetwork }
        if let t = transitions.last(where: { $0.at <= end && $0.at >= start.addingTimeInterval(-LinkStallRule.settle) }) {
            return .settling(t.why)
        }
        var list = stalls[key] ?? []
        var piece = LinkStall(start: start, end: end, sources: [source])
        // Merge with every stored stall it touches (most recent first).
        while let i = list.lastIndex(where: { piece.start <= $0.end.addingTimeInterval(LinkStallRule.mergeGap)
                                               && $0.start <= piece.end.addingTimeInterval(LinkStallRule.mergeGap) }) {
            let o = list.remove(at: i)
            piece.start = min(piece.start, o.start)
            piece.end = max(piece.end, o.end)
            piece.sources = (o.sources + piece.sources).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
        }
        list.append(piece)
        list.sort { $0.start < $1.start }
        list.removeAll { end.timeIntervalSince($0.end) > LinkStallRule.periodWindow }
        stalls[key] = list
        transitions.removeAll { end.timeIntervalSince($0.at) > LinkStallRule.periodWindow }
        return .filed(inWindow: counting(key, now: end).count)
    }

    /// The merged stall the last `record` went into (for its log line).
    func latest() -> LinkStall? { network.flatMap { stalls[$0]?.last } }

    static func counts(_ s: LinkStall) -> Bool {
        s.seconds >= LinkStallRule.minStall && s.seconds <= LinkStallRule.maxStall
    }

    private func counting(_ key: String, now: Date) -> [LinkStall] {
        (stalls[key] ?? []).filter { Self.counts($0) && now.timeIntervalSince($0.end) <= LinkStallRule.window && $0.end <= now }
    }

    /// The stalls on the network in use repeat now: at least `count` in the window.
    func condition(now: Date) -> LinkStallCondition? {
        guard let c = current(now: now), c.count >= LinkStallRule.count else { return nil }
        return c
    }

    /// What the window holds now, however few (the menu row while an episode lasts).
    func current(now: Date) -> LinkStallCondition? {
        guard let key = network else { return nil }
        let inWindow = counting(key, now: now)
        guard let last = inWindow.last else { return nil }
        let starts = (stalls[key] ?? []).filter { Self.counts($0) && $0.end <= now
            && now.timeIntervalSince($0.end) <= LinkStallRule.periodWindow }.map(\.start)
        return LinkStallCondition(count: inWindow.count, period: Self.period(starts), last: last,
                                  longest: inWindow.map(\.seconds).max() ?? 0)
    }

    /// True from the alarm until `recoverAfter` without a stall: the menu row shows meanwhile.
    var active: Bool { activeSince != nil }

    /// Called every few seconds and after every stall.
    mutating func evaluate(now: Date) -> LinkStallDecision {
        let trigger = condition(now: now)
        if let key = network {
            for s in (stalls[key] ?? []) where Self.counts(s) && s.end <= now && (activeSince.map { s.end >= $0.addingTimeInterval(-LinkStallRule.window) } ?? false) {
                episodeKeys.insert(s.start)
                lastStallEnd = max(lastStallEnd ?? s.end, s.end)
            }
        }
        if activeSince == nil {
            guard let c = trigger else { return .none }
            activeSince = now
            episodeKeys = Set((stalls[network ?? ""] ?? []).filter { Self.counts($0) && now.timeIntervalSince($0.end) <= LinkStallRule.window }.map(\.start))
            lastStallEnd = c.last.end
            return toast(c, now: now)
        }
        if let since = activeSince, let end = lastStallEnd, now.timeIntervalSince(end) >= LinkStallRule.recoverAfter {
            let n = episodeKeys.count
            activeSince = nil
            episodeKeys = []
            lastStallEnd = nil
            lastDecidedStart = nil
            return .recovered(lasted: now.timeIntervalSince(since), stalls: n)
        }
        guard let c = trigger ?? current(now: now) else {
            return .hold(nil, news: false, toastedAgo: lastToast.map { now.timeIntervalSince($0) } ?? 0)
        }
        return trigger == nil ? hold(c, now: now) : toast(c, now: now)
    }

    private mutating func toast(_ c: LinkStallCondition, now: Date) -> LinkStallDecision {
        if let t = lastToast, now.timeIntervalSince(t) < LinkStallRule.realarm { return hold(c, now: now) }
        lastToast = now
        lastDecidedStart = c.last.start
        return .fire(c)
    }

    private mutating func hold(_ c: LinkStallCondition, now: Date) -> LinkStallDecision {
        let news = c.last.start != lastDecidedStart
        lastDecidedStart = c.last.start
        return .hold(c, news: news, toastedAgo: lastToast.map { now.timeIntervalSince($0) } ?? 0)
    }
    private var lastDecidedStart: Date?
    private var lastStallEnd: Date?

    /// The regular spacing of `starts`, or nil: the median gap, each gap divided by the whole
    /// number of beats it spans (a stall missed in between: 2× or 3× the period), and at least
    /// two thirds of the gaps on the beat within ±25 %.
    static func period(_ starts: [Date]) -> LinkStallPeriod? {
        guard starts.count >= 3 else { return nil }
        let gaps = zip(starts.dropFirst(), starts).map { $0.timeIntervalSince($1) }
        let base = median(gaps)
        guard base > 0 else { return nil }
        let beats = gaps.compactMap { g -> Double? in
            let k = max(1, (g / base).rounded())
            guard k <= 4 else { return nil }
            let per = g / k
            return abs(per - base) <= LinkStallRule.periodTolerance * base ? per : nil
        }
        guard beats.count >= 2, Double(beats.count) >= Double(gaps.count) * 2 / 3 else { return nil }
        let sorted = beats.sorted()
        let q = { (f: Double) in sorted[Int((Double(sorted.count - 1) * f).rounded())] }
        return LinkStallPeriod(median: median(beats), low: q(0.25), high: q(0.75))
    }

    private static func median(_ xs: [Double]) -> Double {
        let s = xs.sorted()
        guard !s.isEmpty else { return 0 }
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }
}

/// The words, for the toast, the menu row and the log.
enum LinkStallText {
    /// "~3 min", "~3½ min", "~45 s"; "3–3½ min" when the middle half of the beats spans two half-minutes.
    static func period(_ p: TimeInterval) -> String {
        if p < 90 { return "~\(Int((p / 5).rounded() * 5)) s" }
        return "~\(halfMinutes(p)) min"
    }

    static func period(_ p: LinkStallPeriod) -> String {
        guard p.median >= 90, halfMinutes(p.low) != halfMinutes(p.high) else { return period(p.median) }
        return "\(halfMinutes(p.low))–\(halfMinutes(p.high)) min"
    }

    private static func halfMinutes(_ s: TimeInterval) -> String {
        let halves = max(1, Int((s / 30).rounded()))
        return "\(halves / 2 == 0 ? "" : "\(halves / 2)")\(halves % 2 == 1 ? "½" : "")"
    }

    /// "Hotspot link stalls every ~3 min" / "Wi-Fi link stalls again and again".
    static func headline(_ c: LinkStallCondition, link: String) -> String {
        "\(link) link stalls " + (c.period.map { "every \(period($0))" } ?? "again and again")
    }

    /// "5× in 15 min".
    static func tally(_ c: LinkStallCondition) -> String {
        "\(c.count)× in \(Int(LinkStallRule.window / 60)) min"
    }

    /// The toast's line: label and the rest.
    static func toast(_ c: LinkStallCondition, link: String, band: String?) -> (label: String, what: String) {
        ("⚠️ \(headline(c, link: link)) (\(tally(c)))",
         "— something on the Mac is hogging the radio" + (band.map { " · Mac on \($0)" } ?? ""))
    }

    /// The menu row's tooltip: what was seen, and where to look.
    static func details(_ c: LinkStallCondition, band: String?, now: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return "\(tally(c)), the longest \(Int(c.longest.rounded())) s; last at \(f.string(from: c.last.start)), "
            + "\(Int(c.last.seconds.rounded())) s (\(c.last.sources.map(\.rawValue).joined(separator: " + ")))"
            + (band.map { ". Mac on \($0)" } ?? "")
            + ". A regular beat is something on this Mac using the radio: Bluetooth paging a device that is "
            + "not there, a scan. Log: /tmp/victor-net.log (📶 link stall)"
    }

    static func duration(_ s: TimeInterval) -> String {
        s < 90 ? "\(Int(s.rounded())) s" : s < 5400 ? "\(Int((s / 60).rounded())) min" : String(format: "%.1f h", s / 3600)
    }
}
