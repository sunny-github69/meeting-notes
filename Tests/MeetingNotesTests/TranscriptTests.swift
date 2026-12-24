import XCTest
@testable import MeetingNotes

final class TranscriptTests: XCTestCase {
    private func segment(_ start: Double, _ speaker: String, _ text: String) -> Segment {
        Segment(start: start, end: start + 2, speaker: speaker, text: text)
    }

    func testMergesConsecutiveLinesFromTheSameSpeaker() {
        let transcript = Transcriber.format([segment(0, "Sam", "Hello there."), segment(2, "Sam", "How are you?"),
                                             segment(65, "Alex", "Fine.")])
        XCTAssertEqual(transcript, "[00:00] Sam: Hello there. How are you?\n\n[01:05] Alex: Fine.")
    }

    func testListsSpeakersInOrderOfFirstAppearance() {
        let transcript = Transcriber.format([segment(0, "Sam", "Hi."), segment(3, "Alex", "Hello."),
                                             segment(6, "Sam", "Ready?")])
        XCTAssertEqual(Transcriber.speakers(in: transcript), ["Sam", "Alex"])
    }

    func testTitleIsTheFirstHeadingLine() {
        XCTAssertEqual(LLM.title(fromNotes: "# Release plan sync\n\n## Summary\n- a"), "Release plan sync")
        XCTAssertNil(LLM.title(fromNotes: "## Summary\n- a"))
    }
}

@MainActor
final class MinutesTests: XCTestCase {
    private let notes = """
    # Release plan sync

    ## Summary
    - Login fix is merged.

    ## Minutes
    ```text
    MOM of Release plan sync
    Login bug
    \u{2022} Sam: fix merged
        \u{25E6} Fix by Wednesday
    ```

    ## Detailed notes
    ### Login bug
    Sam confirmed the fix is merged.
    """

    func testCopiesOnlyTheCodeBlockUnderMinutes() {
        XCTAssertEqual(AppModel.minutes(in: notes),
                       "MOM of Release plan sync\nLogin bug\n\u{2022} Sam: fix merged\n    \u{25E6} Fix by Wednesday")
    }

    func testIsNilForNotesWithoutMinutes() {
        XCTAssertNil(AppModel.minutes(in: "# Title\n\n## Summary\n- a\n\n## Detailed notes\ntext"))
    }
}
