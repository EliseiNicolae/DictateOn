import XCTest

/// Turns on the Roger That keyboard in Settings, then dictates with it twice: in the app's own "Try it" box (the app
/// is in front and answers at once), and in Contacts after the app was quit (the keyboard opens the app, the test goes
/// back to Contacts and stops from the keyboard). Debug builds replace the microphone with the audio file named by
/// ROGERTHAT_TEST_AUDIO; pass it with `TEST_RUNNER_ROGERTHAT_TEST_AUDIO=<file>` on the xcodebuild command.
final class KeyboardFlowTests: XCTestCase {
    private let app = XCUIApplication()
    private let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
    private let contacts = XCUIApplication(bundleIdentifier: "com.apple.MobileAddressBook")
    /// A phrase from the test clip.
    private let expected = "note for today"

    override func setUp() {
        self.continueAfterFailure = false
    }

    func testKeyboardDictation() throws {
        let audio = try XCTUnwrap(ProcessInfo.processInfo.environment["ROGERTHAT_TEST_AUDIO"], "set TEST_RUNNER_ROGERTHAT_TEST_AUDIO")
        self.app.launchEnvironment["ROGERTHAT_TEST_AUDIO"] = audio

        XCTContext.runActivity(named: "Turn on the keyboard with Full Access") { _ in
            self.app.launchEnvironment["ROGERTHAT_ONBOARDING_STEP"] = "3"
            self.app.launch()
            self.app.buttons["Open Settings"].firstMatch.tap()
            XCTAssertTrue(self.settings.wait(for: .runningForeground, timeout: 10))
            self.openRogerThatPage()
            self.tap("Keyboards", in: self.settings)
            self.turnOn(self.settings.switches["Roger That"].firstMatch)
            self.turnOn(self.settings.switches["Allow Full Access"].firstMatch)
            let allow = self.settings.alerts.buttons["Allow"].firstMatch
            if allow.waitForExistence(timeout: 5) { allow.tap() }
        }

        XCTContext.runActivity(named: "Dictate into the app's own Try it box") { _ in
            self.app.terminate()
            self.app.launchEnvironment["ROGERTHAT_ONBOARDING_STEP"] = "4"
            self.app.launch()
            let field = self.app.descendants(matching: .any)["tryItField"].firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            field.tap()
            let mic = self.switchToRogerThat(in: self.app)
            self.dictate(with: mic, in: self.app)
            self.waitForText(in: field)
            // The keyboard also types.
            for key in ["space", "o", "k"] {
                self.app.descendants(matching: .any)["key.\(key)"].firstMatch.tap()
            }
            let typed = NSPredicate(format: "value CONTAINS %@", "morning. Ok")
            XCTAssertEqual(
                XCTWaiter.wait(for: [self.expectation(for: typed, evaluatedWith: field)], timeout: 5), .completed,
                "typing gave: \(field.value ?? "nil")")
        }

        XCTContext.runActivity(named: "Dictate into Contacts; the keyboard opens the app") { _ in
            self.app.terminate()
            self.contacts.launch()
            let search = self.contacts.searchFields.firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: 10))
            search.tap()
            let mic = self.switchToRogerThat(in: self.contacts)
            mic.tap()
            XCTAssertTrue(self.app.wait(for: .runningForeground, timeout: 10), "the keyboard did not open Roger That")
            XCTAssertTrue(self.app.staticTexts["Listening"].waitForExistence(timeout: 10))
            self.contacts.activate()
            let stop = self.contacts.buttons["rogerthat.mic"].firstMatch
            XCTAssertTrue(stop.waitForExistence(timeout: 10))
            self.waitForLabel("Stop dictation", of: stop)
            Thread.sleep(forTimeInterval: 20)
            stop.tap()
            self.waitForText(in: search)
        }
    }

    /// Starts from the keyboard, lets the 18 s test clip play, and stops.
    private func dictate(with mic: XCUIElement, in application: XCUIApplication) {
        mic.tap()
        self.waitForLabel("Stop dictation", of: mic)
        Thread.sleep(forTimeInterval: 20)
        mic.tap()
    }

    /// Taps the next-keyboard key until the Roger That keyboard shows; returns its microphone button.
    private func switchToRogerThat(in application: XCUIApplication) -> XCUIElement {
        let mic = application.buttons["rogerthat.mic"].firstMatch
        for attempt in 0..<4 {
            if mic.waitForExistence(timeout: 2) { return mic }
            // iOS shows a one-time "Quickly Change Keyboards" tip over the keyboard.
            let tip = application.buttons["Continue"].firstMatch
            if tip.exists, application.staticTexts["Quickly Change Keyboards"].exists { tip.tap() }
            let globe = application.buttons["Next keyboard"].firstMatch
            guard globe.waitForExistence(timeout: 3) else { break }
            if attempt == 0 {
                globe.tap()
            } else {
                // A tap flips between the last two keyboards; the globe key's list reaches the others.
                globe.press(forDuration: 1.2)
                let item = application.descendants(matching: .any)["Roger That"].firstMatch
                if item.waitForExistence(timeout: 3) { item.tap() }
            }
        }
        XCTFail("The Roger That keyboard did not appear:\n\(application.debugDescription)")
        return mic
    }

    private func waitForLabel(_ label: String, of element: XCUIElement, timeout: TimeInterval = 15) {
        let match = NSPredicate(format: "label == %@", label)
        let result = XCTWaiter.wait(for: [self.expectation(for: match, evaluatedWith: element)], timeout: timeout)
        XCTAssertEqual(result, .completed, "\(element) never showed \(label)")
    }

    private func waitForText(in field: XCUIElement) {
        let match = NSPredicate(format: "value CONTAINS[c] %@", self.expected)
        let result = XCTWaiter.wait(for: [self.expectation(for: match, evaluatedWith: field)], timeout: 60)
        XCTAssertEqual(result, .completed, "the text field holds: \(field.value ?? "nil")")
    }

    /// Settings opens on Roger That's page from the app's button, but on its main page when it was not running:
    /// then go through Apps › Roger That.
    private func openRogerThatPage() {
        if self.settings.staticTexts["Keyboards"].firstMatch.waitForExistence(timeout: 3) { return }
        let apps = self.settings.buttons["com.apple.settings.apps"].firstMatch
        for _ in 0..<6 where !(apps.exists && apps.isHittable) {
            self.settings.swipeUp()
        }
        apps.tap()
        // The Apps list is alphabetical; each row is a button named by the app's bundle id.
        let rogerThat = self.settings.buttons["com.fluidminimal.rogerthat"].firstMatch
        for _ in 0..<10 where !(rogerThat.exists && rogerThat.isHittable) {
            self.settings.swipeUp()
        }
        XCTAssertTrue(rogerThat.isHittable, "Roger That is not in Settings › Apps:\n\(self.settings.debugDescription)")
        rogerThat.tap()
    }

    private func tap(_ label: String, in application: XCUIApplication) {
        for query in [application.cells, application.buttons, application.staticTexts] {
            let element = query[label].firstMatch
            if element.waitForExistence(timeout: 3) {
                element.tap()
                return
            }
        }
        XCTFail("\(label) not found:\n\(application.debugDescription)")
    }

    private func turnOn(_ toggle: XCUIElement) {
        XCTAssertTrue(toggle.waitForExistence(timeout: 10), "missing switch:\n\(self.settings.debugDescription)")
        if (toggle.value as? String) != "1" {
            // The switch spans the whole row; its knob is at the right end.
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        }
    }
}
