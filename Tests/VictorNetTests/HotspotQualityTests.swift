import XCTest
@testable import VictorNet

/// 📈 The 5-minute lines of `hotspot-quality.jsonl`: what a window turns into.
final class HotspotQualityTests: XCTestCase {
    /// 2027-01-15 08:00:00 UTC: on a 5-minute mark.
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }
    private let bucharest = TimeZone(identifier: "Europe/Bucharest")!

    private func signal(sim: String = "yoxo", level: Int = 3, sinr: Int? = 12, readAt: Date,
                        sims: [SimSignal]? = nil) -> PhoneSignal {
        PhoneSignal(level: level, dbm: -95, network: "LTE", operatorName: "orange", shown: "4G+", readAt: readAt,
                    sim: sim, rsrp: -95, sinr: sinr,
                    sims: sims ?? [SimSignal(name: sim, isData: true, level: level, operatorName: "orange", network: "LTE", rsrp: -95, sinr: sinr),
                                   SimSignal(name: "Vic", isData: false, level: 4, operatorName: "Vodafone RO", network: "LTE", rsrp: -80, sinr: 20)])
    }

    func testWindowsCloseOnTheWallClocksFiveMinuteMarks() {
        XCTAssertEqual(HotspotQualityPolicy.boundary(after: at(0)), at(300))
        XCTAssertEqual(HotspotQualityPolicy.boundary(after: at(1)), at(300))
        XCTAssertEqual(HotspotQualityPolicy.boundary(after: at(299)), at(300))
        XCTAssertEqual(HotspotQualityWindow(start: at(130), place: "?").end, at(300))
    }

    func testPercentilesByNearestRank() {
        let v = (1...20).map(Double.init)
        XCTAssertEqual(HotspotQualityPolicy.percentile(v, 0.5), 10)
        XCTAssertEqual(HotspotQualityPolicy.percentile(v, 0.95), 19)
        XCTAssertEqual(HotspotQualityPolicy.percentile([40], 0.95), 40)
        XCTAssertEqual(HotspotQualityPolicy.percentile([30, 10, 20], 0.5), 20)
        XCTAssertNil(HotspotQualityPolicy.percentile([], 0.5))
    }

    func testAWindowBecomesItsLine() {
        var w = HotspotQualityWindow(start: at(0), place: "44.43,26.10")
        for i in 0..<60 {
            let ms: Double? = i == 10 ? nil : i == 20 ? 900 : Double(30 + i % 10)
            w.probe(ms, timedOut: i == 10, at: at(Double(i) * 5))
        }
        for i in 0..<300 {
            w.traffic(down: 200_000, up: 100_000, at: at(Double(i)))
            w.signal(signal(readAt: at(Double(i / 5 * 5))), at: at(Double(i)))
        }
        w.wifi("5 GHz ch 36")
        let stalls = [LinkStall(start: at(-30), end: at(-10), sources: [.phone]),   // ended before: the last window's
                      LinkStall(start: at(40), end: at(54), sources: [.phone, .probe]),
                      LinkStall(start: at(100), end: at(103), sources: [.probe]),    // a blip
                      LinkStall(start: at(280), end: at(320), sources: [.phone])]    // ends in the next one
        let r = HotspotQualityPolicy.record(w, closedAt: at(300), stalls: stalls, tz: bucharest)
        XCTAssertEqual(r.t, "2027-01-15T10:00:00+02:00")
        XCTAssertEqual(r.lenS, 300)
        XCTAssertEqual(r.place, "44.43,26.10")
        XCTAssertEqual(r.sim, "yoxo")
        XCTAssertEqual(r.op, "Orange")
        XCTAssertEqual(r.net, "4G+")
        XCTAssertEqual(r.bars, 3)
        XCTAssertEqual(r.rsrp, -95)
        XCTAssertEqual(r.sinr, 12)
        XCTAssertEqual(r.signalAgeS, 5)
        XCTAssertNil(r.signalStale)
        XCTAssertEqual(r.otherSims, [.init(sim: "Vic", op: "Vodafone RO", net: "4G", bars: 4)])
        XCTAssertEqual(r.simsSeen, ["yoxo"])
        XCTAssertEqual(r.probes, 60)
        XCTAssertEqual(r.fail, 1)
        XCTAssertEqual(r.timeouts, 1)
        XCTAssertEqual(r.p50Ms, 35)
        XCTAssertEqual(r.p95Ms, 39)
        XCTAssertEqual(r.maxMs, 900)
        XCTAssertEqual(r.over500Ms, 1)
        XCTAssertEqual(r.stalls, 1)
        XCTAssertEqual(r.stallMaxS, 14)
        XCTAssertEqual(r.wifi, "5 GHz ch 36")
        XCTAssertEqual(r.downBps, 200_000)
        XCTAssertEqual(r.upBps, 100_000)
    }

    func testASimSwitchIsRecordedNotSplit() {
        var w = HotspotQualityWindow(start: at(0), place: "?")
        w.signal(signal(sim: "yoxo", level: 1, sinr: -3, readAt: at(0)), at: at(1))
        w.signal(signal(sim: "yoxo", level: 1, sinr: -3, readAt: at(0)), at: at(2))   // the same answer again
        w.signal(signal(sim: "Vic", level: 4, sinr: 18, readAt: at(100),
                        sims: [SimSignal(name: "Vic", isData: true, level: 4, operatorName: "Vodafone RO", network: "LTE", rsrp: -80, sinr: 18),
                               SimSignal(name: "yoxo", isData: false, level: 1, operatorName: "orange", network: "LTE", rsrp: -115, sinr: -3)]),
                 at: at(101))
        XCTAssertEqual(w.signals.count, 2)
        let r = HotspotQualityPolicy.record(w, closedAt: at(110), stalls: [])
        XCTAssertEqual(r.simsSeen, ["yoxo", "Vic"])
        XCTAssertEqual(r.sim, "Vic")
        XCTAssertEqual(r.op, "Vodafone RO")
        XCTAssertEqual(r.barsMin, 1)
        XCTAssertEqual(r.sinrMin, -3)
        XCTAssertEqual(r.otherSims?.map(\.sim), ["yoxo"])
    }

    func testAStaleSignalIsFlaggedAndNoneIsLeftOut() {
        var w = HotspotQualityWindow(start: at(0), place: "?")
        w.signal(signal(readAt: at(0)), at: at(30))   // already 30 s old: not taken
        XCTAssertTrue(w.signals.isEmpty)
        let none = HotspotQualityPolicy.record(w, closedAt: at(300), stalls: [])
        XCTAssertEqual(none.signalStale, true)
        XCTAssertNil(none.sim)
        XCTAssertNil(none.bars)
        XCTAssertFalse(HotspotQualityPolicy.line(none).contains("\"bars\""), "nothing behind it: left out of the line")

        w.signal(signal(readAt: at(100)), at: at(101))
        let old = HotspotQualityPolicy.record(w, closedAt: at(300), stalls: [])
        XCTAssertEqual(old.bars, 3)
        XCTAssertEqual(old.signalAgeS, 200)
        XCTAssertEqual(old.signalStale, true)
    }

    func testAnEmptyHopIsNotWorthALine() {
        let w = HotspotQualityWindow(start: at(0), place: "?")
        XCTAssertFalse(HotspotQualityPolicy.worthKeeping(w, closedAt: at(10)))
        XCTAssertTrue(HotspotQualityPolicy.worthKeeping(w, closedAt: at(40)))
        var probed = w
        probed.probe(30, timedOut: false, at: at(5))
        XCTAssertTrue(HotspotQualityPolicy.worthKeeping(probed, closedAt: at(10)))
    }

    func testTheLineIsSnakeCaseJSON() throws {
        var w = HotspotQualityWindow(start: at(0), place: "?")
        w.probe(42, timedOut: false, at: at(5))
        let line = HotspotQualityPolicy.line(HotspotQualityPolicy.record(w, closedAt: at(300), stalls: [], tz: bucharest))
        XCTAssertFalse(line.contains("\n"))
        let o = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        XCTAssertEqual(o["t"] as? String, "2027-01-15T10:00:00+02:00")
        XCTAssertEqual(o["len_s"] as? Int, 300)
        XCTAssertEqual(o["p50_ms"] as? Int, 42)
        XCTAssertEqual(o["over_500ms"] as? Int, 0)
        XCTAssertNil(o["sims_seen"])
    }

    func testNinetyDaysAreKept() {
        let now = at(0)
        let day = 86400.0
        let line = { (d: Date) in Substring("{\"t\":\"\(HotspotQualityPolicy.iso(d, self.bucharest))\",\"len_s\":300}") }
        let lines = [line(now.addingTimeInterval(-100 * day)), line(now.addingTimeInterval(-89 * day)), "not json", "", line(now)]
        XCTAssertEqual(HotspotQualityPolicy.trimmed(lines, now: now), [lines[1], "not json", lines[4]])
    }
}
