import XCTest

/// The link behind the Home Screen widget, the Lock Screen button and Siri: `rogerthat://record` opens the app and
/// starts a note at once. Debug builds replace the microphone with the audio file named by ROGERTHAT_TEST_AUDIO; pass
/// it with `TEST_RUNNER_ROGERTHAT_TEST_AUDIO=<file>`.
final class RecordLinkTests: XCTestCase {
    func testRecordLinkStartsANote() throws {
        let audio = try XCTUnwrap(ProcessInfo.processInfo.environment["ROGERTHAT_TEST_AUDIO"], "set TEST_RUNNER_ROGERTHAT_TEST_AUDIO")
        let app = XCUIApplication()
        app.launchEnvironment["ROGERTHAT_TEST_AUDIO"] = audio
        app.launch()
        XCTAssertTrue(app.buttons["Record a note"].waitForExistence(timeout: 10), "the notes list did not show")
        app.open(URL(string: "rogerthat://record")!)
        let stop = app.buttons["Stop recording"].firstMatch
        XCTAssertTrue(stop.waitForExistence(timeout: 10), "the link did not start a note")
        Thread.sleep(forTimeInterval: 20)
        stop.tap()
        let text = app.descendants(matching: .any).matching(NSPredicate(format: "value CONTAINS[c] %@ OR label CONTAINS[c] %@", "note for today", "note for today")).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 30), "the note does not hold the clip's words")
    }
}
