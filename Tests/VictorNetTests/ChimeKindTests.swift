import XCTest
@testable import VictorNet

/// 📻 Walkie's three sounds reach the phone by name (2026-12-05).
final class ChimeKindTests: XCTestCase {
    func testEachWalkieSoundHasItsKind() {
        XCTAssertEqual(PhoneMediaPause.chimeKind(file: "chat-voice-on.wav"), "bound")
        XCTAssertEqual(PhoneMediaPause.chimeKind(file: "roger-beep.wav"), "beep")
        XCTAssertEqual(PhoneMediaPause.chimeKind(file: "roger-beep-off.wav"), "close")
        XCTAssertEqual(PhoneMediaPause.chimeKind(file: "chat-voice-off.wav"), "close")
        XCTAssertEqual(PhoneMediaPause.chimeKind(file: "cancel-error.wav"), "cancel")
        XCTAssertEqual(PhoneMediaPause.chimeKind(file: "cancel-tear.wav"), "cancel")
    }

    func testAnythingElseIsThePlainSquelch() {
        XCTAssertEqual(PhoneMediaPause.chimeKind(file: "start-squelch.wav"), "plain")
        XCTAssertEqual(PhoneMediaPause.chimeKind(file: nil), "plain")
    }
}
