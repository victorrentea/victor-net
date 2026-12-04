import CryptoKit
import XCTest
@testable import VictorNet

final class ClipSyncTests: XCTestCase {
    private let key = ClipCrypto.key(hex: String(repeating: "ab", count: 32))!
    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private func clip(from: String = "phone", at: Date? = nil, id: String = "x") -> ClipEnvelope {
        ClipEnvelope(id: id, ts: Int64((at ?? t0).timeIntervalSince1970 * 1000), from: from, text: "4111 ăîș")
    }

    func testASealedClipOpensWithTheSameKey() throws {
        let sealed = try ClipCrypto.seal(clip(), key: key)
        XCTAssertEqual(ClipCrypto.open(sealed, key: key), clip())
    }

    func testTheCiphertextIsSafeInAUrl() throws {
        let sealed = try ClipCrypto.seal(clip(), key: key)
        XCTAssertNil(sealed.rangeOfCharacter(from: CharacterSet(charactersIn: "+/=")))
    }

    func testAnotherKeyOrATamperedCiphertextOpensNothing() throws {
        let sealed = try ClipCrypto.seal(clip(), key: key)
        XCTAssertNil(ClipCrypto.open(sealed, key: ClipCrypto.key(hex: String(repeating: "cd", count: 32))!))
        let flipped = (sealed.first == "A" ? "B" : "A") + sealed.dropFirst()
        XCTAssertNil(ClipCrypto.open(flipped, key: key))
    }

    func testASpacedIbanReachesThePhoneWithoutSpaces() {
        XCTAssertEqual(ClipPolicy.forPhone("RO49 AAAA 1B31 0075 9384 0000"), "RO49AAAA1B31007593840000")
        XCTAssertEqual(ClipPolicy.forPhone(" DE89 3704 0044 0532 0130 00\n"), "DE89370400440532013000")
    }

    func testAnythingElseReachesThePhoneAsCopied() {
        for text in ["RO49AAAA1B31007593840000", "hello world", "RO49 AAAA", "4111 1111 1111 1111",
                     "RO49 AAAA 1B31 0075 9384 0000 is my account"] {
            XCTAssertEqual(ClipPolicy.forPhone(text), text)
        }
    }

    func testAKeyMustBeSixtyFourHexDigits() {
        XCTAssertNil(ClipCrypto.key(hex: "abcd"))
        XCTAssertNil(ClipCrypto.key(hex: String(repeating: "zz", count: 32)))
    }

    func testOnlyNewRealTextIsSent() {
        XCTAssertTrue(ClipPolicy.shouldSend(text: "new", types: ["public.utf8-plain-text"], lastSynced: "old"))
        XCTAssertFalse(ClipPolicy.shouldSend(text: "same", types: [], lastSynced: "same"))
        // a password manager marks its copy: it stays on this Mac
        XCTAssertFalse(ClipPolicy.shouldSend(text: "hunter2", types: ["public.utf8-plain-text", "org.nspasteboard.ConcealedType"], lastSynced: nil))
        XCTAssertFalse(ClipPolicy.shouldSend(text: "", types: [], lastSynced: nil))
        XCTAssertFalse(ClipPolicy.shouldSend(text: nil, types: [], lastSynced: nil))
        XCTAssertFalse(ClipPolicy.shouldSend(text: String(repeating: "x", count: ClipPolicy.maxText + 1), types: [], lastSynced: nil))
    }

    func testNeitherAThrowawayNorAConcealedCopyIsSent() {
        XCTAssertFalse(ClipPolicy.shouldSend(text: "t", types: ["org.nspasteboard.TransientType"], lastSynced: nil))
        // Sent until 2026-11-13; Victor: a password copied on the Mac stays on the Mac.
        XCTAssertFalse(ClipPolicy.shouldSend(text: "t", types: ["org.nspasteboard.ConcealedType"], lastSynced: nil))
    }

    func testAReplayOrAnEchoIsRefused() {
        XCTAssertTrue(ClipPolicy.believable(clip(at: t0), now: t0, seen: []))
        XCTAssertFalse(ClipPolicy.believable(clip(), now: t0, seen: ["x"]))
        XCTAssertFalse(ClipPolicy.believable(clip(from: "mac"), now: t0, seen: []))
        XCTAssertFalse(ClipPolicy.believable(clip(at: t0.addingTimeInterval(-601)), now: t0, seen: []))
    }

    func testAFileForDownloadsIsAskedAboutAScreenshotForTheClipboardIsNot() {
        let file = FileOffer(id: "a", name: "Invoice.terminal", size: 10, key: "00")
        var shot = file; shot.clipboard = true
        XCTAssertTrue(FileInbox.needsAsking(file, setting: nil))
        XCTAssertFalse(FileInbox.needsAsking(shot, setting: nil))
        XCTAssertFalse(FileInbox.needsAsking(file, setting: "auto"))
    }

    func testStillHereWaitsWhileAClipMayStillBeInTheMailbox() {
        XCTAssertTrue(ClipPolicy.aliveDue(lastClipInMailbox: nil, now: t0))
        XCTAssertFalse(ClipPolicy.aliveDue(lastClipInMailbox: t0.addingTimeInterval(-60), now: t0))
        XCTAssertTrue(ClipPolicy.aliveDue(lastClipInMailbox: t0.addingTimeInterval(-300), now: t0))
    }
}
