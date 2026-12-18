import CryptoKit
import XCTest
@testable import VictorNet

final class CallInboxTests: XCTestCase {
    private let key = String(repeating: "ab", count: 32)

    private func listing(_ calls: [[String: Any]]) -> Data {
        try! JSONSerialization.data(withJSONObject: ["calls": calls])
    }

    private func call(id: String = "2026-12-14_2124_in_0700123456_Vic", size: Int = 132_496, key: String? = nil) -> [String: Any] {
        ["id": id, "size": size, "key": key ?? self.key,
         "meta": ["id": id, "number": "0700123456", "name": "Ana", "direction": "in", "sim": "Vic",
                  "startedAt": 1_797_276_295_914 as Int64, "durationSec": 33, "silenced": 0]]
    }

    func testTheListingAsThePhoneSealsIt() throws {
        let k = ClipCrypto.key(hex: key)!
        let sealed = try ClipCrypto.sealData(listing([call()]), key: k)
        let plain = try XCTUnwrap(ClipCrypto.openData(sealed, key: k))
        let calls = CallInboxPolicy.parseListing(plain)
        XCTAssertEqual(calls.map(\.id), ["2026-12-14_2124_in_0700123456_Vic"])
        XCTAssertEqual(calls.first?.size, 132_496)
        let meta = try XCTUnwrap(CallMeta.parse(calls[0].meta))
        XCTAssertEqual(meta.who, "Ana")
        XCTAssertEqual(meta.sim, "Vic")
        XCTAssertEqual(meta.durationSec, 33)
        XCTAssertEqual(meta.direction, "in")
    }

    func testAnotherKeyOpensNothing() throws {
        let sealed = try ClipCrypto.sealData(listing([call()]), key: ClipCrypto.key(hex: key)!)
        XCTAssertNil(ClipCrypto.openData(sealed, key: ClipCrypto.key(hex: String(repeating: "cd", count: 32))!))
    }

    func testACallWithAnUnusableIdSizeOrKeyStaysOnThePhone() {
        let calls = CallInboxPolicy.parseListing(listing([
            call(id: "../../etc/passwd"), call(id: ".hidden"), call(id: "a/b"), call(id: "ok-1"),
            call(id: "zero", size: 0), call(id: "badkey", key: "123"),
        ]))
        XCTAssertEqual(calls.map(\.id), ["ok-1"])
    }

    func testNameElseNumberElseUnknown() {
        var m = CallMeta(id: "x", number: "0700", name: nil, direction: "out", sim: "1", startedAt: Date(), durationSec: 5)
        XCTAssertEqual(m.who, "0700")
        m.number = nil
        XCTAssertEqual(m.who, "Unknown number")
        let fromJSON = CallMeta.parse(Data(#"{"id":"x","startedAt":1,"name":"","number":"07","sim":2}"#.utf8))
        XCTAssertEqual(fromJSON?.who, "07", "an empty name is no name")
        XCTAssertEqual(fromJSON?.sim, "2", "a SIM slot number reads as text")
    }

    func testOneFolderAMonthInTheMacsTimeZone() {
        let root = URL(fileURLWithPath: "/calls")
        // 2026-11-30 23:30 UTC is already December in Bucharest.
        let d = Date(timeIntervalSince1970: 1_796_081_400)
        XCTAssertEqual(CallInboxPolicy.folder(root: root, startedAt: d, timeZone: TimeZone(identifier: "Europe/Bucharest")!).path, "/calls/2026-12")
        XCTAssertEqual(CallInboxPolicy.folder(root: root, startedAt: d, timeZone: TimeZone(identifier: "UTC")!).path, "/calls/2026-11")
        let f = CallInboxPolicy.Files(folder: URL(fileURLWithPath: "/calls/2026-12"), id: "abc")
        XCTAssertEqual([f.audio, f.meta, f.transcript, f.segments, f.error].map(\.lastPathComponent),
                       ["abc.m4a", "abc.json", "abc.txt", "abc.segments.json", "abc.error"])
        XCTAssertEqual(CallInboxPolicy.Files(audio: f.audio).transcript, f.transcript)
    }

    func testTheCableBeforeTheNetworkAndNeverNothing() {
        XCTAssertEqual(CallInboxPolicy.route(usbSerial: "R1", lan: "10.0.0.1"), .usb(serial: "R1"))
        XCTAssertEqual(CallInboxPolicy.route(usbSerial: nil, lan: "10.0.0.1"), .lan("10.0.0.1"))
        XCTAssertNil(CallInboxPolicy.route(usbSerial: nil, lan: nil))
    }

    func testOnlyAuthorisedDevicesFromAdb() {
        let out = """
        List of devices attached
        RZCX50DX0GM            device usb:1048576X product:e3qxeea model:SM_S928B device:e3q transport_id:109
        HA1234                 unauthorized usb:2-1 transport_id:3
        192.168.1.5:5555       device product:x model:TB350FU transport_id:4

        """
        XCTAssertEqual(CallInboxPolicy.adbDevices(out), ["RZCX50DX0GM", "192.168.1.5:5555"])
    }

    func testStatusAnnouncesWaitingCalls() {
        XCTAssertTrue(CallInboxPolicy.statusAnnouncesCalls(Data(#"{"calls":2}"#.utf8)))
        XCTAssertTrue(CallInboxPolicy.statusAnnouncesCalls(Data(#"{"calls":["a"]}"#.utf8)))
        XCTAssertFalse(CallInboxPolicy.statusAnnouncesCalls(Data(#"{"calls":0}"#.utf8)))
        XCTAssertFalse(CallInboxPolicy.statusAnnouncesCalls(Data(#"{"signal":{}}"#.utf8)))
    }

    func testTheCallsFramesDecryptWithItsOwnKey() throws {
        let k = SymmetricKey(size: .bits256)
        let plain = Data((0..<2_500_000).map { UInt8($0 % 251) })
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let enc = dir.appendingPathComponent("enc"), out = dir.appendingPathComponent("out.m4a")
        try FileFrames.encrypt(plain, key: k).write(to: enc)
        try FileFrames.decrypt(enc, to: out, key: k, expectedSize: Int64(plain.count))
        XCTAssertEqual(try Data(contentsOf: out), plain)
        XCTAssertThrowsError(try FileFrames.decrypt(enc, to: out, key: k, expectedSize: Int64(plain.count + 1)))
    }
}

final class CallMenuPolicyTests: XCTestCase {
    private var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Bucharest")!
        return c
    }

    private func entry(_ state: CallEntry.State, name: String? = "Ana", direction: String = "in", at: Date, secs: Int? = 192) -> CallEntry {
        CallEntry(meta: CallMeta(id: "x", number: "0700123456", name: name, direction: direction, sim: "Vic", startedAt: at, durationSec: secs),
                  audio: URL(fileURLWithPath: "/c/x.m4a"), state: state)
    }

    func testTitles() {
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 21, minute: 30))!
        let today = cal.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 21, minute: 24))!
        let yesterday = cal.date(from: DateComponents(year: 2026, month: 12, day: 13, hour: 9, minute: 5))!
        let monday = cal.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 18, minute: 0))!
        let old = cal.date(from: DateComponents(year: 2026, month: 11, day: 3, hour: 8, minute: 7))!
        XCTAssertEqual(CallMenuPolicy.title(entry(.done, at: today), now: now), "↙ Ana\t6m ago · 3:12")
        XCTAssertEqual(CallMenuPolicy.title(entry(.transcribing, name: nil, direction: "out", at: yesterday), now: now),
                       "↗ 0700123456 ⏳\t1d ago · 3:12")
        XCTAssertEqual(CallMenuPolicy.title(entry(.failed("x"), at: monday, secs: 3725), now: now), "↙ Ana ⚠️\t4d ago · 1:02:05")
        XCTAssertEqual(CallMenuPolicy.title(entry(.queued, at: old, secs: nil), now: now), "↙ Ana ⏳\t1mo ago")
        XCTAssertEqual(CallMenuPolicy.ago(now.addingTimeInterval(-20), now: now), "now")
        XCTAssertEqual(CallMenuPolicy.ago(now.addingTimeInterval(-15 * 86_400), now: now), "2w ago")
        XCTAssertEqual(CallMenuPolicy.day(monday, now: now, calendar: cal), "Thu 18:00")
    }

    func testTheReadyOverlaySaysWhoAndHowManyWords() {
        let meta = CallMeta(id: "x", number: "0700123456", name: nil, direction: "in", sim: nil, startedAt: Date(), durationSec: 33)
        let segments = Data(#"{"segments":[{"text":"Alo, bună ziua!"},{"text":"Da — 800 de lei."}]}"#.utf8)
        let words = CallMenuPolicy.wordCount(segmentsJSON: segments)
        XCTAssertEqual(words, 7, "a dash is not a word")
        let (label, what) = CallMenuPolicy.readyLine(meta, words: words)
        XCTAssertEqual("\(label) \(what)", "Call with 0700123456 - 7 words")
    }

    func testAudioGoesThirtyDaysAfterTheTranscriptNeverWithout() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertFalse(CallRetention.deleteAudio(transcriptWritten: nil, now: now, keepDays: 30))
        XCTAssertFalse(CallRetention.deleteAudio(transcriptWritten: now.addingTimeInterval(-29 * 86_400), now: now, keepDays: 30))
        XCTAssertTrue(CallRetention.deleteAudio(transcriptWritten: now.addingTimeInterval(-31 * 86_400), now: now, keepDays: 30))
    }
}
