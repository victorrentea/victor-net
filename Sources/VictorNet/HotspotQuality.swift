import Foundation

/// 📈 One 5-minute window on the phone's hotspot, as a line of `~/.victor-net/hotspot-quality.jsonl`
/// (Victor, 2026-12-15, after a Zoom call on the hotspot went badly: *"la câteva minute, poate cinci,
/// să loghez calitatea semnalului GSM atunci când e folosit pe hotspot"*). docs/victor-net.md.
/// A field with nothing behind it is left out of the line.
struct HotspotQualityRecord: Codable, Equatable {
    /// When the window began, local time with its offset ("2026-12-15T14:05:00+02:00").
    var t: String
    var lenS: Int
    /// `SimLogPolicy.place`: ~1 km, "?" without a recent location fix.
    var place: String
    // The data SIM, from the newest fresh `/status` of the window.
    var sim: String?
    var op: String?
    /// What the phone shows over its bars: "5G", "4G", "4G+".
    var net: String?
    var bars: Int?
    var rsrp: Int?
    var sinr: Int?
    /// How old that reading was when the window closed; `signalStale` past `PhoneStatusPolicy.staleAfter`
    /// (and with no fresh reading in the whole window, no signal fields at all).
    var signalAgeS: Int?
    var signalStale: Bool?
    /// The worst of the window's fresh readings.
    var barsMin: Int?
    var sinrMin: Int?
    var otherSims: [OtherSim]?
    /// Every data SIM the window saw, in order: more than one = a switch inside the window.
    var simsSeen: [String]?
    // `LatencyProbe`: a handshake to 1.1.1.1:443 every 5 s.
    var probes: Int
    /// Failed handshakes, timeouts (3 s) included.
    var fail: Int
    var timeouts: Int
    var p50Ms: Int?
    var p95Ms: Int?
    var maxMs: Int?
    var over500Ms: Int
    // `LinkStallDetector`'s stalls (≥ 5 s, merged across both checks) that ended in the window.
    var stalls: Int
    var stallMaxS: Int?
    /// The Mac's Wi-Fi to the phone: "5 GHz ch 36".
    var wifi: String?
    /// Mean bytes/s over the window: a call shows as a steady few hundred kB/s both ways.
    var downBps: Int?
    var upBps: Int?

    struct OtherSim: Codable, Equatable {
        var sim: String
        var op: String?
        var net: String?
        var bars: Int
        enum CodingKeys: String, CodingKey { case sim, net, bars, op = "operator" }
    }

    enum CodingKeys: String, CodingKey {
        case t, place, sim, net, bars, rsrp, sinr, probes, fail, timeouts, stalls, wifi
        case lenS = "len_s", op = "operator", signalAgeS = "signal_age_s", signalStale = "signal_stale"
        case barsMin = "bars_min", sinrMin = "sinr_min", otherSims = "other_sims", simsSeen = "sims_seen"
        case p50Ms = "p50_ms", p95Ms = "p95_ms", maxMs = "max_ms", over500Ms = "over_500ms"
        case stallMaxS = "stall_max_s", downBps = "down_Bps", upBps = "up_Bps"
    }
}

/// What one window collected. Every time is passed in: no clock, file or network.
struct HotspotQualityWindow: Equatable {
    let start: Date
    /// The planned close: the next 5-minute mark of the wall clock.
    let end: Date
    var place: String
    private(set) var lastSample: Date
    /// Handshake times in ms; nil = failed.
    private(set) var latencies: [Double?] = []
    private(set) var timeouts = 0
    private(set) var down: [Double] = []
    private(set) var up: [Double] = []
    /// The fresh readings, one per `/status` answer.
    private(set) var signals: [PhoneSignal] = []
    private(set) var simsSeen: [String] = []
    private(set) var channel: String?

    init(start: Date, place: String) {
        self.start = start
        self.end = HotspotQualityPolicy.boundary(after: start)
        self.place = place
        self.lastSample = start
    }

    mutating func probe(_ ms: Double?, timedOut: Bool, at: Date) {
        latencies.append(ms)
        if ms == nil && timedOut { timeouts += 1 }
        lastSample = max(lastSample, at)
    }

    /// One second of `TrafficMonitor`, bytes/s.
    mutating func traffic(down d: Double?, up u: Double?, at: Date) {
        if let d { down.append(d) }
        if let u { up.append(u) }
        lastSample = max(lastSample, at)
    }

    /// The phone's signal as last read; a stale one or the same answer again is skipped.
    mutating func signal(_ s: PhoneSignal?, at: Date) {
        guard let s, at.timeIntervalSince(s.readAt) < PhoneStatusPolicy.staleAfter,
              s.readAt != signals.last?.readAt else { return }
        signals.append(s)
        if let sim = s.sim, simsSeen.last != sim { simsSeen.append(sim) }
    }

    mutating func wifi(_ label: String?) {
        if let label { channel = label }
    }
}

enum HotspotQualityPolicy {
    static let windowLength: TimeInterval = 300
    static let keepDays = 90
    static let slowMs = 500.0
    /// A window shorter than this, with no handshake in it, is not worth a line (a hop on and off).
    static let minLength: TimeInterval = 30
    /// No sample for this long: the Mac slept, the window ends at its last sample.
    static let gap: TimeInterval = 60

    /// The next 5-minute mark of the wall clock (14:00, 14:05…: whole-hour and half-hour offsets keep them).
    static func boundary(after t: Date) -> Date {
        let s = t.timeIntervalSince1970
        return Date(timeIntervalSince1970: (s / windowLength).rounded(.down) * windowLength + windowLength)
    }

    /// Nearest rank: the smallest value with at least p of them at or below it.
    static func percentile(_ v: [Double], _ p: Double) -> Double? {
        guard !v.isEmpty else { return nil }
        let s = v.sorted()
        return s[min(s.count - 1, max(0, Int((p * Double(s.count)).rounded(.up)) - 1))]
    }

    static func worthKeeping(_ w: HotspotQualityWindow, closedAt: Date) -> Bool {
        !w.latencies.isEmpty || closedAt.timeIntervalSince(w.start) >= minLength
    }

    static func iso(_ d: Date, _ tz: TimeZone) -> String {
        let f = ISO8601DateFormatter()
        f.timeZone = tz
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: d)
    }

    /// The line for a window closed at `closedAt`. `stalls`: the detector's, on this network.
    static func record(_ w: HotspotQualityWindow, closedAt: Date, stalls: [LinkStall], tz: TimeZone = .current) -> HotspotQualityRecord {
        let ok = w.latencies.compactMap { $0 }
        let inWindow = stalls.filter { $0.end > w.start && $0.end <= closedAt && $0.seconds >= LinkStallRule.minStall }
        let mean = { (v: [Double]) in v.isEmpty ? nil : Int((v.reduce(0, +) / Double(v.count)).rounded()) }
        var r = HotspotQualityRecord(
            t: iso(w.start, tz), lenS: Int(closedAt.timeIntervalSince(w.start).rounded()), place: w.place,
            probes: w.latencies.count, fail: w.latencies.count - ok.count, timeouts: w.timeouts,
            p50Ms: percentile(ok, 0.5).map { Int($0.rounded()) }, p95Ms: percentile(ok, 0.95).map { Int($0.rounded()) },
            maxMs: ok.max().map { Int($0.rounded()) }, over500Ms: ok.filter { $0 > slowMs }.count,
            stalls: inWindow.count, stallMaxS: inWindow.map(\.seconds).max().map { Int($0.rounded()) },
            wifi: w.channel, downBps: mean(w.down), upBps: mean(w.up))
        r.simsSeen = w.simsSeen.isEmpty ? nil : w.simsSeen
        guard let s = w.signals.last else {
            r.signalStale = true
            return r
        }
        let age = closedAt.timeIntervalSince(s.readAt)
        let data = s.sims.first { $0.name == s.sim } ?? s.sims.first { $0.isData }
        r.sim = s.sim ?? data?.name
        r.op = data.map(SimSignalPolicy.label) ?? s.operatorName.flatMap { $0.isEmpty ? nil : $0 }
        r.net = SimSignalPolicy.generation(s.network, shown: s.shown)
        r.bars = s.level
        r.rsrp = s.rsrp ?? s.dbm
        r.sinr = s.sinr
        r.signalAgeS = Int(age.rounded())
        if age >= PhoneStatusPolicy.staleAfter { r.signalStale = true }
        r.barsMin = w.signals.map(\.level).min()
        r.sinrMin = w.signals.compactMap(\.sinr).min()
        let others = s.sims.filter { $0.name != r.sim }
        if !others.isEmpty {
            r.otherSims = others.map {
                .init(sim: $0.name, op: SimSignalPolicy.label($0), net: SimSignalPolicy.generation($0.network, shown: $0.shown), bars: $0.level)
            }
        }
        return r
    }

    static func line(_ r: HotspotQualityRecord) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]   // one order on every line
        return (try? enc.encode(r)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    /// The lines still inside `keepDays`; a line whose time cannot be read stays.
    static func trimmed(_ lines: [Substring], now: Date) -> [Substring] {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        let cutoff = now.addingTimeInterval(-Double(keepDays) * 86400)
        return lines.filter { line in
            guard !line.isEmpty else { return false }
            guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let t = (o["t"] as? String).flatMap(f.date) else { return true }
            return t >= cutoff
        }
    }
}

/// 📈 The live side: fed every second by `TrafficMonitor` and on every `LatencyProbe` result, it
/// keeps the current window while the Mac is on the phone's hotspot and appends its line when the
/// 5-minute mark passes, the hotspot is left, or the Mac wakes from a sleep. 90 days kept.
final class HotspotQualityLog {
    static let path = Config.directory.appendingPathComponent("hotspot-quality.jsonl")

    var onHotspot: () -> Bool = { false }
    var signal: () -> PhoneSignal? = { nil }
    var place: () -> String = { "?" }
    var channel: () -> String? = { nil }
    /// The stall detector's merged stalls on the network in use.
    var stalls: () -> [LinkStall] = { [] }

    private(set) var window: HotspotQualityWindow?
    private(set) var last: HotspotQualityRecord?
    private var trimmedOn: String?

    func start() { trim(now: Date()) }

    /// Every second, after `TrafficMonitor`'s sample. Main thread.
    func tick(down: Double?, up: Double?, now: Date = Date()) {
        if let w = window {
            if now.timeIntervalSince(w.lastSample) > HotspotQualityPolicy.gap {
                close(at: w.lastSample)
            } else if now >= w.end {
                close(at: w.end)
                // The next one picks up at the mark, so nothing between it and this second is lost.
                if onHotspot() { window = HotspotQualityWindow(start: w.end, place: place()) }
            } else if !onHotspot() {
                close(at: now)
            }
        }
        guard onHotspot() else { return }
        if window == nil { window = HotspotQualityWindow(start: now, place: place()) }
        window?.traffic(down: down, up: up, at: now)
        window?.signal(signal(), at: now)
        window?.wifi(channel())
    }

    /// One `LatencyProbe` result (nil = failed), and when it began. Main thread.
    func probe(_ ms: Double?, began: Date, now: Date = Date()) {
        window?.probe(ms, timedOut: ms == nil && now.timeIntervalSince(began) >= 2.9, at: now)
    }

    /// `GET /test/hotspot-quality/flush`: the window so far, written now; a new one starts.
    @discardableResult
    func flush(now: Date = Date()) -> HotspotQualityRecord? {
        guard window != nil else { return nil }
        close(at: now, force: true)
        if onHotspot() { window = HotspotQualityWindow(start: now, place: place()) }
        return last
    }

    private func close(at end: Date, force: Bool = false) {
        guard let w = window else { return }
        window = nil
        guard force || HotspotQualityPolicy.worthKeeping(w, closedAt: end) else { return }
        var w2 = w
        w2.place = w.place == "?" ? place() : w.place   // the fix may have come in meanwhile
        let r = HotspotQualityPolicy.record(w2, closedAt: end, stalls: stalls())
        last = r
        append(HotspotQualityPolicy.line(r))
        trim(now: end)
    }

    private func append(_ line: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: Config.directory, withIntermediateDirectories: true)
        // Places in it: this user only, like the log.
        if !fm.fileExists(atPath: Self.path.path) {
            fm.createFile(atPath: Self.path.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard let h = try? FileHandle(forWritingTo: Self.path) else { return netError("📈 hotspot quality: cannot write \(Self.path.path)") }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: Data((line + "\n").utf8))
    }

    /// Once a day: lines older than 90 days go.
    private func trim(now: Date) {
        let day = String(HotspotQualityPolicy.iso(now, .current).prefix(10))
        guard trimmedOn != day else { return }
        trimmedOn = day
        guard let text = try? String(contentsOf: Self.path, encoding: .utf8) else { return }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let kept = HotspotQualityPolicy.trimmed(lines, now: now)
        let before = lines.filter { !$0.isEmpty }.count
        guard kept.count != before else { return }
        try? (kept.joined(separator: "\n") + "\n").write(to: Self.path, atomically: true, encoding: .utf8)
        chmod(Self.path.path, 0o600)
        netInfo("📈 hotspot quality: \(before - kept.count) lines past \(HotspotQualityPolicy.keepDays) days dropped")
    }

    var stateJSON: [String: Any] {
        let lastJSON = last.flatMap { try? JSONSerialization.jsonObject(with: Data(HotspotQualityPolicy.line($0).utf8)) }
        return [
            "path": Self.path.path,
            "last": orNull(lastJSON),
            "window": orNull(window.map { w -> [String: Any] in
                ["start": HotspotQualityPolicy.iso(w.start, .current), "closes": HotspotQualityPolicy.iso(w.end, .current),
                 "probes": w.latencies.count, "sims_seen": w.simsSeen]
            }),
        ]
    }
}
