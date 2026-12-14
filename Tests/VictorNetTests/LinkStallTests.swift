import XCTest
@testable import VictorNet

/// The stall detector, alone and over whole days of `/tmp/victor-net.log` (SSIDs renamed): the day the
/// Teams call broke (2026-12-14, 09:00–17:45) and two quiet days on the hotspot (2026-12-07, 2026-12-08).
final class LinkStallTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    private func detector() -> LinkStallDetector {
        var d = LinkStallDetector(network: "wifi:phone", at: at(-600))
        _ = d.evaluate(now: at(0))
        return d
    }

    // MARK: - The rule

    func testThreeStallsInFifteenMinutesFireWithTheirBeat() {
        var d = detector()
        for (i, start) in [0.0, 180, 360].enumerated() {
            XCTAssertEqual(d.record(start: at(start), end: at(start + 14), source: .phone), .filed(inWindow: i + 1))
            let decision = d.evaluate(now: at(start + 15))
            if i < 2 { XCTAssertEqual(decision, .none) }
            guard i == 2, case .fire(let c) = decision else { continue }
            XCTAssertEqual(c.count, 3)
            XCTAssertEqual(c.period?.median, 180)
            XCTAssertEqual(LinkStallText.toast(c, link: "Hotspot", band: "2.4 GHz ch 11").label,
                           "⚠️ Hotspot link stalls every ~3 min (3× in 15 min)")
        }
        XCTAssertNotNil(d.condition(now: at(400)))
    }

    func testASingleBlipOrShortOnesNeverFire() {
        var d = detector()
        _ = d.record(start: at(0), end: at(20), source: .probe)
        XCTAssertEqual(d.evaluate(now: at(30)), .none)
        for s in [100.0, 200, 300, 400] { _ = d.record(start: at(s), end: at(s + 3), source: .phone) }
        XCTAssertEqual(d.evaluate(now: at(410)), .none, "3 s each: blips")
    }

    func testAnOutageIsNotAStall() {
        var d = detector()
        for s in [0.0, 300, 600] { _ = d.record(start: at(s), end: at(s + 200), source: .probe) }
        XCTAssertEqual(d.evaluate(now: at(900)), .none)
    }

    func testStallsRightAfterJoiningOrWakingAreTheTransitions() {
        var d = detector()
        d.observe(network: nil, at: at(0))
        d.observe(network: "wifi:phone", at: at(10))
        XCTAssertEqual(d.record(start: at(20), end: at(35), source: .probe), .settling("network change"))
        d.transition("wake", at: at(300))
        XCTAssertEqual(d.record(start: at(310), end: at(330), source: .phone), .settling("wake"))
        XCTAssertEqual(d.record(start: at(400), end: at(415), source: .phone), .filed(inWindow: 1))
    }

    func testOverlappingPiecesFromBothChecksAreOneStall() {
        var d = detector()
        _ = d.record(start: at(0), end: at(6), source: .phone)
        _ = d.record(start: at(4), end: at(15), source: .probe)
        _ = d.record(start: at(20), end: at(24), source: .phone)   // 5 s after: same stall
        XCTAssertEqual(d.stalls["wifi:phone"]?.count, 1)
        XCTAssertEqual(d.latest()?.seconds, 24)
        XCTAssertEqual(d.latest()?.sources, [.phone, .probe])
    }

    func testReAlarmsAtMostEveryHalfHourAndSaysWhenItRecovered() {
        var d = detector()
        var fired: [TimeInterval] = []
        var recovered: TimeInterval?
        for s in stride(from: 0.0, through: 3600, by: 180) {
            _ = d.record(start: at(s), end: at(s + 12), source: .phone)
            if case .fire = d.evaluate(now: at(s + 13)) { fired.append(s) }
        }
        XCTAssertEqual(fired, [360, 2160])
        for s in stride(from: 3700.0, through: 6000, by: 30) {
            if case .recovered(let lasted, let n) = d.evaluate(now: at(s)) {
                recovered = s
                XCTAssertEqual(n, 21)
                XCTAssertGreaterThan(lasted, 3000)
            }
        }
        XCTAssertNotNil(recovered)
    }

    func testThePeriodToleratesMissedBeatsAndRefusesNoise() {
        let beat = [0.0, 210, 420, 840, 1050, 1250].map(at)   // one beat missed
        XCTAssertEqual(LinkStallDetector.period(beat)!.median, 205, accuracy: 6)
        XCTAssertNil(LinkStallDetector.period([0.0, 30, 400, 450, 1300].map(at)))
        XCTAssertEqual(LinkStallText.period(180), "~3 min")
        XCTAssertEqual(LinkStallText.period(205), "~3½ min")
        XCTAssertEqual(LinkStallText.period(47), "~45 s")
        XCTAssertEqual(LinkStallText.period(LinkStallPeriod(median: 195, low: 180, high: 210)), "3–3½ min")
        XCTAssertEqual(LinkStallText.period(LinkStallPeriod(median: 185, low: 180, high: 190)), "~3 min")
    }

    func testOtherNetworksKeepTheirOwnStalls() {
        var d = detector()
        for s in [0.0, 180] { _ = d.record(start: at(s), end: at(s + 12), source: .phone) }
        d.observe(network: "wifi:venue", at: at(200))
        d.observe(network: "wifi:phone", at: at(220))
        _ = d.record(start: at(360), end: at(372), source: .phone)
        XCTAssertEqual(d.condition(now: at(373))?.count, 3)
    }

    func testTheBandIsReadOffCoreWLANsValuesOrTheChannelNumber() {
        let venue = WifiChannel(number: 11, bandRaw: 1, widthRaw: 1)!
        XCTAssertEqual(venue.label, "2.4 GHz · ch 11 · 20 MHz")
        XCTAssertEqual(venue.short, "2.4 GHz ch 11")
        XCTAssertTrue(venue.sharesBluetoothRadio)
        XCTAssertEqual(WifiChannel(number: 36, bandRaw: 2, widthRaw: 3)?.label, "5 GHz · ch 36 · 80 MHz")
        XCTAssertEqual(WifiChannel(number: 37, bandRaw: 3, widthRaw: 4)?.band, .ghz6)
        XCTAssertEqual(WifiChannel(number: 6, bandRaw: 0, widthRaw: 0)?.label, "2.4 GHz · ch 6")
        XCTAssertEqual(WifiChannel(number: 149, bandRaw: 0, widthRaw: 0)?.band, .ghz5)
        XCTAssertNil(WifiChannel(number: 0, bandRaw: 1, widthRaw: 1))
        XCTAssertFalse(WifiChannel(number: 36, bandRaw: 2, widthRaw: 3)!.sharesBluetoothRadio)
    }

    func testTheToastNamesTheBand() {
        let c = LinkStallCondition(count: 5, period: LinkStallPeriod(median: 185, low: 180, high: 190),
                                   last: LinkStall(start: at(0), end: at(15), sources: [.phone]), longest: 27)
        let t = LinkStallText.toast(c, link: "Hotspot", band: "2.4 GHz ch 11")
        XCTAssertEqual(t.label, "⚠️ Hotspot link stalls every ~3 min (5× in 15 min)")
        XCTAssertEqual(t.what, "— something on the Mac is hogging the radio · Mac on 2.4 GHz ch 11")
    }

    // MARK: - Replays of the log

    struct Replay {
        var alarms: [(at: String, text: String)] = []
        var holds = 0
        var recoveries: [String] = []
        var filed = 0
    }

    /// Reads a day of the log as the app would have lived it: `📱 phone status: The request timed out.`
    /// → a stall of the phone check from 2 s before (the request's timeout) to `answering again`;
    /// `📶 back online after Ns` → one of the probe, N + 3 s (its handshake timeout) long; `📈 A → B`
    /// → the network in use (the data SIM in brackets is not a change); a start or a wake → a transition.
    private func replay(_ name: String) throws -> Replay {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(name)")
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
        func time(_ line: String) -> TimeInterval? {
            let p = line.prefix(10).split(separator: ":")
            guard p.count == 3, let h = Double(p[0]), let m = Double(p[1]), let s = Double(p[2]) else { return nil }
            return h * 3600 + m * 60 + s
        }
        func network(_ name: Substring) -> String? {
            var n = name.trimmingCharacters(in: .whitespaces)
            if n == "offline" { return nil }
            if let paren = n.range(of: " (", options: .backwards), n.hasSuffix(")") { n = String(n[..<paren.lowerBound]) }
            return n
        }
        var d = LinkStallDetector()
        var out = Replay()
        var phoneFailAt: TimeInterval?
        let events = lines.compactMap { l in time(l).map { ($0, l) } }
        guard let first = events.first?.0, let last = events.last?.0 else { return out }
        var i = 0
        let f = { (s: TimeInterval) -> String in String(format: "%02d:%02d:%02d", Int(s) / 3600, Int(s) / 60 % 60, Int(s) % 60) }
        for clock in stride(from: first, through: last + 1800, by: 5) {
            while i < events.count, events[i].0 <= clock {
                let (t, l) = events[i]
                i += 1
                if l.contains("Victor Net starting") { d.transition("start", at: at(t)) }
                else if l.contains("(wake)") { d.transition("wake", at: at(t)) }
                else if let r = l.range(of: " → "), l.hasSuffix(": new window") {
                    let to = l[r.upperBound...].dropLast(": new window".count)
                    d.observe(network: network(to), at: at(t))
                } else if l.contains("📱 phone status: The request timed out.") {
                    if phoneFailAt == nil { phoneFailAt = t - 2 }
                } else if l.contains("📱 phone status: ") {
                    phoneFailAt = nil   // no route: the network went, not a stall
                } else if l.contains("📱 phone status answering again"), let s = phoneFailAt {
                    phoneFailAt = nil
                    if case .filed = d.record(start: at(s), end: at(t), source: .phone) { out.filed += 1 }
                } else if let r = l.range(of: "back online after "), let n = Double(l[r.upperBound...].dropLast()) {
                    if case .filed = d.record(start: at(t - n - 3), end: at(t), source: .probe) { out.filed += 1 }
                }
            }
            switch d.evaluate(now: at(clock)) {
            case .fire(let c): out.alarms.append((f(clock), LinkStallText.toast(c, link: "Hotspot", band: nil).label))
            case .hold: out.holds += 1
            case .recovered: out.recoveries.append(f(clock))
            case .none: break
            }
        }
        return out
    }

    func testTheDayTheCallBrokeAlarmsAtNineThirtyWithItsBeat() throws {
        let r = try replay("linkstall-2026-12-14-stalls.log")
        for a in r.alarms { print("2026-12-14 alarm \(a.at): \(a.text)") }
        print("2026-12-14 recoveries: \(r.recoveries), stalls filed: \(r.filed)")
        let first = try XCTUnwrap(r.alarms.first)
        XCTAssertLessThan(first.at, "10:00:00", "well before the 12:30 call")
        XCTAssertTrue(first.text.contains("every 3–") || first.text.contains("every ~3"), first.text)
        // During the call (12:30–13:43) it was raised again: at most every 30 min.
        XCTAssertTrue(r.alarms.contains { $0.at >= "12:00:00" && $0.at <= "13:43:00" })
        for (a, b) in zip(r.alarms, r.alarms.dropFirst()) { XCTAssertGreaterThanOrEqual(b.at, a.at) }
    }

    func testQuietDaysOnTheHotspotNeverAlarm() throws {
        for day in ["linkstall-2026-12-07-quiet.log", "linkstall-2026-12-08-quiet.log"] {
            let r = try replay(day)
            print("\(day): alarms \(r.alarms.map(\.at)), stalls filed: \(r.filed)")
            XCTAssertTrue(r.alarms.isEmpty, "\(day): \(r.alarms)")
        }
    }
}
