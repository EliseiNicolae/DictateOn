import Carbon.HIToolbox
import CoreGraphics
@testable import Roger_That_Debug
import XCTest

@MainActor
final class TextBeforeCursorTrackerTests: XCTestCase {
    private typealias Effect = TextBeforeCursorTracker.KeyEffect

    private func effect(_ keyCode: Int, _ characters: String, _ flags: CGEventFlags = []) -> Effect {
        TextBeforeCursorTracker.effect(keyCode: keyCode, flags: flags, characters: characters)
    }

    func testTypedCharactersAreKept() {
        XCTAssertEqual(self.effect(kVK_ANSI_A, "a"), .typed("a"))
        XCTAssertEqual(self.effect(kVK_ANSI_A, "A", .maskShift), .typed("A"))
        XCTAssertEqual(self.effect(kVK_ANSI_Comma, ","), .typed(","))
        XCTAssertEqual(self.effect(kVK_Space, " "), .typed(" "))
        XCTAssertEqual(self.effect(kVK_ANSI_E, "é", .maskAlternate), .typed("é"))
    }

    func testShortcutsAndCursorKeysMakeThePositionUnknown() {
        XCTAssertEqual(self.effect(kVK_ANSI_V, "v", .maskCommand), .unknown)
        XCTAssertEqual(self.effect(kVK_ANSI_A, "\u{1}", .maskControl), .unknown)
        for keyCode in [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_Tab, kVK_Escape] {
            XCTAssertEqual(self.effect(keyCode, ""), .unknown, "key code \(keyCode)")
        }
        XCTAssertEqual(self.effect(kVK_Delete, "\u{7F}", .maskAlternate), .unknown, "Option-Delete removes a whole word")
        XCTAssertEqual(self.effect(kVK_F5, "\u{F708}"), .unknown, "Function keys carry private-use characters")
    }

    func testEditingKeys() {
        XCTAssertEqual(self.effect(kVK_Return, "\r"), .newline)
        XCTAssertEqual(self.effect(kVK_ANSI_KeypadEnter, "\u{3}"), .newline)
        XCTAssertEqual(self.effect(kVK_Return, "\r", .maskShift), .newline)
        XCTAssertEqual(self.effect(kVK_Delete, "\u{7F}"), .deleteBackward)
        XCTAssertEqual(self.effect(kVK_ForwardDelete, "\u{F728}"), .unchanged)
        XCTAssertEqual(self.effect(kVK_ANSI_E, "", .maskAlternate), .unchanged, "A dead key waits for the next key")
    }

    func testStateFollowsTypingInOneApp() {
        var state = TextBeforeCursorTracker.State()
        state.appActivated(42)
        XCTAssertNil(state.text(forPID: 42), "Nothing seen yet reads as unknown")

        for character in "Hello, " { state.apply(.typed(String(character))) }
        XCTAssertEqual(state.text(forPID: 42), "Hello, ")
        XCTAssertNil(state.text(forPID: 7), "Another app's field is not this one")

        state.apply(.deleteBackward)
        state.apply(.deleteBackward)
        XCTAssertEqual(state.text(forPID: 42), "Hello")

        state.apply(.unchanged)
        XCTAssertEqual(state.text(forPID: 42), "Hello")

        state.apply(.unknown)
        XCTAssertNil(state.text(forPID: 42))

        state.apply(.deleteBackward)
        XCTAssertNil(state.text(forPID: 42), "Deleting into the unseen part stays unknown")
    }

    func testInsertionsClicksAndAppSwitches() {
        var state = TextBeforeCursorTracker.State()
        state.appActivated(42)
        state.inserted("Roger that,", pid: 42)
        state.apply(.typed(" "))
        XCTAssertEqual(state.text(forPID: 42), "Roger that, ")

        state.inserted("Over.", pid: 7)
        XCTAssertNil(state.text(forPID: 42), "Inserting elsewhere means the user moved on")
        XCTAssertEqual(state.text(forPID: 7), "Over.")

        state.apply(.newline)
        XCTAssertEqual(state.text(forPID: 7), "Over.\n")

        state.forget()
        XCTAssertNil(state.text(forPID: 7))

        state.inserted("abc", pid: 7)
        state.appActivated(7)
        XCTAssertNil(state.text(forPID: 7), "Coming back to an app does not say where its cursor is")
    }

    func testLongTypingKeepsTheNewestCharacters() {
        var state = TextBeforeCursorTracker.State()
        state.appActivated(1)
        let long = String(repeating: "x", count: TextBeforeCursorTracker.capacity * 3) + "end,"
        for character in long { state.apply(.typed(String(character))) }
        let tail = state.text(forPID: 1) ?? ""
        XCTAssertTrue(tail.hasSuffix("end,"))
        XCTAssertLessThanOrEqual(tail.utf16.count, TextBeforeCursorTracker.capacity * 2)
    }

    func testKeyEventsFromTheTap() throws {
        let tracker = TextBeforeCursorTracker()
        tracker.inserted("Hi", pid: 9)

        let comma = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_Comma), keyDown: true))
        var characters: [UniChar] = Array(",".utf16)
        comma.keyboardSetUnicodeString(stringLength: characters.count, unicodeString: &characters)
        comma.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        tracker.keyDownReachedApp(comma)
        XCTAssertEqual(tracker.text(forPID: 9), "Hi,")

        comma.setIntegerValueField(.eventSourceUnixProcessID, value: Int64(getpid()))
        tracker.keyDownReachedApp(comma)
        XCTAssertEqual(tracker.text(forPID: 9), "Hi,", "Roger That's own key events are not the user's typing")

        let left = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_LeftArrow), keyDown: true))
        left.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        tracker.keyDownReachedApp(left)
        XCTAssertNil(tracker.text(forPID: 9))

        tracker.inserted("Hi", pid: 9)
        tracker.clicked()
        XCTAssertNil(tracker.text(forPID: 9))
    }

    func testSmartCapitalizationUsesTheTrackedText() {
        let settings = SettingsStore.shared
        let previousCapitalization = settings.contextAwareCapitalizationEnabled
        let previousSpacing = settings.continuousDictationSpacingEnabled
        settings.contextAwareCapitalizationEnabled = true
        settings.continuousDictationSpacingEnabled = false
        defer {
            settings.contextAwareCapitalizationEnabled = previousCapitalization
            settings.continuousDictationSpacingEnabled = previousSpacing
        }

        var state = TextBeforeCursorTracker.State()
        state.appActivated(3)
        for character in "Hello, " { state.apply(.typed(String(character))) }
        XCTAssertEqual(ASRService.applyContinuousDictationFormatting("World", precedingText: state.text(forPID: 3) ?? ""), "world")

        state.inserted("Done.", pid: 3)
        state.apply(.typed(" "))
        XCTAssertEqual(ASRService.applyContinuousDictationFormatting("next one", precedingText: state.text(forPID: 3) ?? ""), "Next one")

        state.apply(.unknown)
        XCTAssertEqual(ASRService.applyContinuousDictationFormatting("start", precedingText: state.text(forPID: 3) ?? ""), "Start")
    }

    func testSpaceIsAddedOnlyBeforeTheDictationAndOnlyWhenNeeded() {
        let settings = SettingsStore.shared
        let previousCapitalization = settings.contextAwareCapitalizationEnabled
        let previousSpacing = settings.continuousDictationSpacingEnabled
        settings.contextAwareCapitalizationEnabled = true
        settings.continuousDictationSpacingEnabled = true
        defer {
            settings.contextAwareCapitalizationEnabled = previousCapitalization
            settings.continuousDictationSpacingEnabled = previousSpacing
        }
        func format(_ text: String, after precedingText: String) -> String {
            ASRService.applyContinuousDictationFormatting(text, precedingText: precedingText)
        }

        XCTAssertEqual(format("World.", after: "Hello,"), " world.")
        XCTAssertEqual(format("Next one.", after: "Done."), " Next one.")
        XCTAssertEqual(format("again", after: "say it"), " again")
        XCTAssertEqual(format("World.", after: "Hello, "), "world.", "A space is already there")
        XCTAssertEqual(format("Hello.", after: ""), "Hello.", "Start of the field, or not known")
        XCTAssertEqual(format("Hello.", after: "Title\n"), "Hello.", "Start of a line")
        XCTAssertEqual(format("as planned", after: "Ship it ("), "as planned", "After an opening bracket")
        XCTAssertEqual(format("hi there", after: "He said “"), "hi there", "After an opening curly quote")
        XCTAssertEqual(format("hi there", after: "He said \""), "hi there", "A straight quote after a space opens")
        XCTAssertEqual(format("Then left.", after: "He said \"hi.\""), " Then left.", "A straight quote after a word closes")
        XCTAssertEqual(format(", and more", after: "Apples"), ", and more", "Punctuation stays on the word before")
    }
}
