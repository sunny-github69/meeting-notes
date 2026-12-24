import XCTest
@testable import MeetingNotes

final class NameFilterTests: XCTestCase {
    func testAcceptsRealNames() {
        XCTAssertEqual(SpeakerDetector.cleanName("Alex Rivera"), "Alex Rivera")
        XCTAssertEqual(SpeakerDetector.cleanName("Sam"), "Sam")
        XCTAssertEqual(SpeakerDetector.cleanName("KK"), "KK")  // initials
        XCTAssertEqual(SpeakerDetector.cleanName("Martin Luther King Jr."), "Martin Luther King Jr.")
        XCTAssertEqual(SpeakerDetector.cleanName("Jane Ph.D."), "Jane Ph.D.")
    }

    func testDropsLeadingIconsFromTheLabel() {
        XCTAssertEqual(SpeakerDetector.cleanName("🎤 Sam"), "Sam")
    }

    func testRejectsSpokenCaptionsAndPunctuation() {
        for text in ["Okay.", "Yeah.", "Hmm.", "Really?", "Thanks!"] {
            XCTAssertNil(SpeakerDetector.cleanName(text), text)
        }
    }

    func testRejectsMeetingAppLabels() {
        for text in ["Audio", "Video", "Meeting", "Start AI Notes", "Start Al Notes", "US", "Mute"] {
            XCTAssertNil(SpeakerDetector.cleanName(text), text)
        }
    }

    func testRejectsAllCapsSlideText() {
        XCTAssertNil(SpeakerDetector.cleanName("QUARTERLY REVENUE SUMMARY"))
    }

    func testRejectsTooShort() {
        XCTAssertNil(SpeakerDetector.cleanName("A"))
    }

    func testDominantSpeakerIsTheMostFrequentNameInTheWindow() {
        let samples = [SpeakerDetector.Sample(time: 10, name: "Sam"), SpeakerDetector.Sample(time: 11, name: "Sam"),
                       SpeakerDetector.Sample(time: 12, name: "Alex"), SpeakerDetector.Sample(time: 30, name: "Alex")]
        XCTAssertEqual(SpeakerDetector.dominantSpeaker(in: samples, from: 10, to: 12), "Sam")
    }

    func testDominantSpeakerWindowReachesJustPastTheSegment() {
        // The highlight moves about a second after someone starts talking.
        let samples = [SpeakerDetector.Sample(time: 21, name: "Sam")]
        XCTAssertEqual(SpeakerDetector.dominantSpeaker(in: samples, from: 18, to: 20), "Sam")
        XCTAssertNil(SpeakerDetector.dominantSpeaker(in: samples, from: 10, to: 12))
    }
}
