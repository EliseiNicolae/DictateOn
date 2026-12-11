import XCTest

/// Not a pass/fail test: takes screenshots of Apple's keyboard and the Roger That keyboard in the same text field, so
/// the two can be compared side by side. Pass `TEST_RUNNER_ROGERTHAT_SHOT_DIR=<folder>` on the xcodebuild command.
final class KeyboardLookTests: XCTestCase {
    private let contacts = XCUIApplication(bundleIdentifier: "com.apple.MobileAddressBook")
    /// Added to the screenshot names, e.g. "-dark".
    private var suffix: String { ProcessInfo.processInfo.environment["ROGERTHAT_SHOT_SUFFIX"] ?? "" }

    func testCompareWithAppleKeyboard() throws {
        let folder = try XCTUnwrap(ProcessInfo.processInfo.environment["ROGERTHAT_SHOT_DIR"], "set TEST_RUNNER_ROGERTHAT_SHOT_DIR")
        self.contacts.launch()
        let search = self.contacts.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()

        let mic = self.contacts.buttons["rogerthat.mic"].firstMatch
        let globe = self.contacts.buttons["Next keyboard"].firstMatch
        // Apple's English keyboard: letter keys exist and the Roger That microphone does not.
        for _ in 0..<8 {
            if !mic.waitForExistence(timeout: 1), self.contacts.keys["q"].exists || self.contacts.keys["Q"].exists { break }
            self.dismissTip()
            globe.tap()
        }
        self.dismissTip()
        Thread.sleep(forTimeInterval: 1)
        self.save("apple-letters\(self.suffix)", in: folder)
        let more = self.contacts.keys["more"].firstMatch
        if more.exists {
            more.tap()
            Thread.sleep(forTimeInterval: 0.5)
            self.save("apple-numbers\(self.suffix)", in: folder)
            self.contacts.keys["more"].firstMatch.tap()
        }

        if !mic.exists {
            // The globe key flips between the last two keyboards; its list reaches the others.
            globe.press(forDuration: 1.2)
            let item = self.contacts.descendants(matching: .any)["Roger That"].firstMatch
            if item.waitForExistence(timeout: 3) { item.tap() }
            _ = mic.waitForExistence(timeout: 3)
        }
        self.dismissTip()
        Thread.sleep(forTimeInterval: 1)
        self.save("rogerthat-letters\(self.suffix)", in: folder)
        let numbers = self.contacts.descendants(matching: .any)["key.123"].firstMatch
        if numbers.exists {
            numbers.tap()
            Thread.sleep(forTimeInterval: 0.5)
            self.save("rogerthat-numbers\(self.suffix)", in: folder)
        }
        let letters = self.contacts.descendants(matching: .any)["key.ABC"].firstMatch
        if letters.exists { letters.tap() }
    }

    /// Apple's return key for each kind of text field, in the app's Try it box.
    func testAppleReturnKeys() throws {
        let folder = try XCTUnwrap(ProcessInfo.processInfo.environment["ROGERTHAT_SHOT_DIR"], "set TEST_RUNNER_ROGERTHAT_SHOT_DIR")
        let app = XCUIApplication()
        for label in ["return", "send", "go", "done", "next", "join", "route", "continue"] {
            app.terminate()
            app.launchEnvironment["ROGERTHAT_ONBOARDING_STEP"] = "4"
            app.launchEnvironment["ROGERTHAT_TRYIT_SUBMIT"] = label
            app.launch()
            let field = app.descendants(matching: .any)["tryItField"].firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            field.tap()
            let mic = app.buttons["rogerthat.mic"].firstMatch
            for _ in 0..<8 {
                if !mic.waitForExistence(timeout: 1), app.keys["q"].exists || app.keys["Q"].exists { break }
                app.buttons["Next keyboard"].firstMatch.tap()
            }
            Thread.sleep(forTimeInterval: 0.8)
            let shot = XCUIScreen.main.screenshot().pngRepresentation
            try? shot.write(to: URL(fileURLWithPath: folder).appendingPathComponent("apple-return-\(label).png"))
        }
    }

    /// Screenshots of the Roger That keyboard's states, and a check that it corrects "teh" to "the".
    func testRogerThatKeyboardStates() throws {
        let folder = try XCTUnwrap(ProcessInfo.processInfo.environment["ROGERTHAT_SHOT_DIR"], "set TEST_RUNNER_ROGERTHAT_SHOT_DIR")
        let app = XCUIApplication()
        for demo in ["preview:q", "accents:e", ""] {
            app.terminate()
            app.launchEnvironment["ROGERTHAT_ONBOARDING_STEP"] = "4"
            app.launchEnvironment["ROGERTHAT_KEYBOARD_DEMO"] = demo.isEmpty ? nil : demo
            app.launch()
            let field = app.descendants(matching: .any)["tryItField"].firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            field.tap()
            let mic = app.buttons["rogerthat.mic"].firstMatch
            if !mic.waitForExistence(timeout: 2) {
                app.buttons["Next keyboard"].firstMatch.press(forDuration: 1.2)
                let item = app.descendants(matching: .any)["Roger That"].firstMatch
                if item.waitForExistence(timeout: 3) { item.tap() }
            }
            XCTAssertTrue(mic.waitForExistence(timeout: 5), "the Roger That keyboard did not appear")
            if !demo.isEmpty {
                Thread.sleep(forTimeInterval: 1.5)
                self.save(app, "state-\(demo.replacingOccurrences(of: ":", with: "-"))", in: folder)
                continue
            }
            for key in ["t", "e", "h"] {
                app.descendants(matching: .any)["key.\(key)"].firstMatch.tap()
            }
            Thread.sleep(forTimeInterval: 0.5)
            self.save(app, "state-suggestions", in: folder)
            app.descendants(matching: .any)["key.space"].firstMatch.tap()
            let corrected = NSPredicate(format: "value CONTAINS %@", "The ")
            XCTAssertEqual(
                XCTWaiter.wait(for: [self.expectation(for: corrected, evaluatedWith: field)], timeout: 5), .completed,
                "autocorrect gave: \(field.value ?? "nil")")
            app.descendants(matching: .any)["key.emoji"].firstMatch.tap()
            Thread.sleep(forTimeInterval: 0.8)
            self.save(app, "state-emoji", in: folder)
            app.descendants(matching: .any)["key.ABC"].firstMatch.tap()
            app.descendants(matching: .any)["key.123"].firstMatch.tap()
            Thread.sleep(forTimeInterval: 0.5)
            self.save(app, "state-numbers-default-return", in: folder)
        }
        app.terminate()
        app.launchEnvironment["ROGERTHAT_KEYBOARD_DEMO"] = nil
        app.launch()
        app.terminate()
    }

    private func save(_ app: XCUIApplication, _ name: String, in folder: String) {
        let data = XCUIScreen.main.screenshot().pngRepresentation
        try? data.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }

    /// iOS shows a one-time "Quickly Change Keyboards" tip over the keyboard.
    private func dismissTip() {
        guard self.contacts.staticTexts["Quickly Change Keyboards"].waitForExistence(timeout: 1) else { return }
        self.contacts.buttons["Continue"].firstMatch.tap()
        Thread.sleep(forTimeInterval: 0.5)
    }

    private func save(_ name: String, in folder: String) {
        let data = XCUIScreen.main.screenshot().pngRepresentation
        let url = URL(fileURLWithPath: folder).appendingPathComponent("\(name).png")
        try? data.write(to: url)
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        self.add(attachment)
    }
}
