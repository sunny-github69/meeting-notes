import XCTest
@testable import MeetingNotes

final class EchoFilterTests: XCTestCase {
    private func mic(_ start: Double, _ end: Double, _ text: String) -> Segment {
        Segment(start: start, end: end, speaker: Track.you, text: text)
    }

    private func meeting(_ start: Double, _ end: Double, _ text: String) -> Segment {
        Segment(start: start, end: end, speaker: Track.others, text: text)
    }

    /// Runs the filter over the meeting audio plus one mic segment and returns what is left of the mic.
    private func micLines(_ micSegment: Segment, heard: [Segment]) -> [String] {
        Transcriber.removeEcho(from: (heard + [micSegment]).sorted { $0.start < $1.start })
            .filter { $0.speaker == Track.you }.map(\.text)
    }

    func testDropsMicLineThatRepeatsTheMeetingAudio() {
        let result = micLines(mic(0.2, 4.1, "We should deploy the staging build today"),
                              heard: [meeting(0, 4, "We should deploy the staging build today")])
        XCTAssertEqual(result, [])
    }

    func testDropsEchoTranscribedWithDifferentSegmentBoundaries() {
        let result = micLines(
            mic(0, 6, "I know that also there is one ticket where Nipun asked something on the explainability regarding the rounding"),
            heard: [meeting(0, 3, "I know that also there is one ticket where Nipun asked"),
                    meeting(3, 6, "something on the explainability regarding the rounding")])
        XCTAssertEqual(result, [])
    }

    func testKeepsAReplyThatComesAfterTheMeetingAudioStopped() {
        let text = "We should not deploy staging today"
        let result = micLines(mic(3, 5, text), heard: [meeting(0, 2, "We should deploy staging today")])
        XCTAssertEqual(result, [text])
    }

    func testKeepsANegationTheMeetingAudioDidNotSay() {
        let text = "We should not deploy staging today"
        let result = micLines(mic(0.5, 2.5, text), heard: [meeting(0, 2, "We should deploy staging today")])
        XCTAssertEqual(result, [text])
    }

    func testKeepsDifferentSpeechThatOverlaps() {
        let text = "Honestly the database migration worries me"
        let result = micLines(mic(1, 4, text), heard: [meeting(0, 5, "The release candidate is built and tested")])
        XCTAssertEqual(result, [text])
    }

    func testKeepsVeryShortLines() {
        let result = micLines(mic(0, 1, "Yes okay"), heard: [meeting(0, 1, "Yes okay")])
        XCTAssertEqual(result, ["Yes okay"])
    }

    func testKeepsMicLineWhenNobodyElseWasSpeaking() {
        let text = "We should deploy the staging build today"
        XCTAssertEqual(micLines(mic(0, 3, text), heard: []), [text])
    }

    func testNeverTouchesTheMeetingAudioAndKeepsOrder() {
        let heard = [meeting(0, 2, "First thing"), meeting(2, 4, "Second thing")]
        let result = Transcriber.removeEcho(from: heard)
        XCTAssertEqual(result.map(\.text), ["First thing", "Second thing"])
    }
}
