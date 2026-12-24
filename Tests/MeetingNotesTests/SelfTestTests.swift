import XCTest
@testable import MeetingNotes

final class SelfTestTests: XCTestCase {
    private func tone(_ amplitude: Float, seconds: Double) -> [Float] {
        [Float](repeating: amplitude, count: Int(seconds * 16_000))
    }

    func testEchoLevelIsTheMicLevelRelativeToTheMeetingAudio() throws {
        // 0.01 against 0.1 in amplitude is 20 dB lower.
        let level = try XCTUnwrap(SelfTest.echoLevel(mic: tone(0.01, seconds: 1), meeting: tone(0.1, seconds: 1)))
        XCTAssertEqual(level, -20, accuracy: 0.1)
    }

    func testEchoLevelOfASilentMicIsVeryLow() throws {
        let level = try XCTUnwrap(SelfTest.echoLevel(mic: tone(0, seconds: 1), meeting: tone(0.1, seconds: 1)))
        XCTAssertLessThan(level, -60)
    }

    func testEchoLevelIgnoresFramesWhereTheMeetingWasQuiet() throws {
        // A loud mic during meeting silence (you talking) must not count as echo.
        let meeting = tone(0.1, seconds: 1) + tone(0, seconds: 1)
        let mic = tone(0.01, seconds: 1) + tone(0.5, seconds: 1)
        let level = try XCTUnwrap(SelfTest.echoLevel(mic: mic, meeting: meeting))
        XCTAssertEqual(level, -20, accuracy: 0.1)
    }

    func testEchoLevelIsNilWithoutMeetingAudio() {
        XCTAssertNil(SelfTest.echoLevel(mic: tone(0.1, seconds: 1), meeting: tone(0, seconds: 1)))
    }

    func testEchoLevelLeavesOutWhatTheMicDidNotRecord() throws {
        // A mic that stopped halfway must not look like cancelled echo.
        let level = try XCTUnwrap(SelfTest.echoLevel(mic: tone(0.01, seconds: 1), meeting: tone(0.1, seconds: 2)))
        XCTAssertEqual(level, -20, accuracy: 0.1)
        XCTAssertNil(SelfTest.echoLevel(mic: [], meeting: tone(0.1, seconds: 1)))
    }

    func testEchoLevelLeavesOutAGapInTheMiddle() throws {
        let mic = tone(0.01, seconds: 1) + tone(.nan, seconds: 1) + tone(0.01, seconds: 1)
        let level = try XCTUnwrap(SelfTest.echoLevel(mic: mic, meeting: tone(0.1, seconds: 3)))
        XCTAssertEqual(level, -20, accuracy: 0.1)
    }

    func testLevelNeedsHalfOfTheWindowToBeRecorded() throws {
        let mic = tone(.nan, seconds: 1) + tone(0.1, seconds: 1)
        XCTAssertNil(SelfTest.level(of: mic, from: 0, to: 1))
        XCTAssertNil(SelfTest.level(of: mic, from: 1.5, to: 3.5))
        XCTAssertEqual(try XCTUnwrap(SelfTest.level(of: mic, from: 0.5, to: 1.5)), 0.01, accuracy: 0.0001)
    }

    func testReportPathComesAfterTheFlag() {
        XCTAssertEqual(SelfTest.reportPath(in: ["MeetingNotes", "--self-test", "/tmp/report.txt"]), "/tmp/report.txt")
        XCTAssertNil(SelfTest.reportPath(in: ["MeetingNotes"]))
        XCTAssertNil(SelfTest.reportPath(in: ["MeetingNotes", "--self-test"]))
    }
}
