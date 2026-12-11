import AppKit
import Carbon.HIToolbox

/// What sits just before the cursor, for apps whose text Accessibility cannot read (Zed shows
/// only its window). Smart Capitalization and dictation spacing fall back to it there.
///
/// Built from the keys that reached the frontmost app and the text Roger That inserted into it.
/// A click, a cursor or selection key, a Command or Control shortcut or an app switch makes the
/// position unknown again, and an unknown position reads as nothing, as before this existed.
///
/// Memory only: the characters are never logged or stored, and at most `capacity` are kept.
nonisolated final class TextBeforeCursorTracker: @unchecked Sendable {
    static let shared = TextBeforeCursorTracker()
    static let capacity = 256

    /// How one key changes the text before the cursor.
    nonisolated enum KeyEffect: Equatable, Sendable {
        case typed(String)
        case newline
        case deleteBackward
        /// Leaves the text before the cursor as it was: forward delete, a dead key waiting for the next one.
        case unchanged
        /// The cursor may have moved or the text changed in a way the key does not tell.
        case unknown
    }

    nonisolated struct State: Equatable, Sendable {
        var pid: pid_t = 0
        /// Characters known to sit right before the cursor, oldest first. What precedes them was
        /// never seen, so an empty tail means unknown, not an empty field.
        private(set) var tail = ""

        mutating func appActivated(_ pid: pid_t) {
            self.pid = pid
            self.tail = ""
        }

        mutating func forget() {
            self.tail = ""
        }

        mutating func inserted(_ text: String, pid: pid_t) {
            if pid != self.pid { self.appActivated(pid) }
            self.append(text)
        }

        mutating func apply(_ effect: KeyEffect) {
            switch effect {
            case let .typed(text): self.append(text)
            case .newline: self.append("\n")
            case .deleteBackward: if !self.tail.isEmpty { self.tail.removeLast() }
            case .unchanged: break
            case .unknown: self.tail = ""
            }
        }

        func text(forPID pid: pid_t) -> String? {
            pid == self.pid && !self.tail.isEmpty ? self.tail : nil
        }

        private mutating func append(_ text: String) {
            self.tail += text
            // Trimmed in batches so typing does not count the string on every key.
            if self.tail.utf16.count > TextBeforeCursorTracker.capacity * 2 {
                self.tail = String(self.tail.suffix(TextBeforeCursorTracker.capacity))
            }
        }
    }

    private let lock = NSLock()
    private var state = State()
    @MainActor private var activationObserver: NSObjectProtocol?

    @MainActor
    func start() {
        guard self.activationObserver == nil else { return }
        self.update { $0.appActivated(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0) }
        self.activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.update { $0.appActivated(app?.processIdentifier ?? 0) }
        }
    }

    /// The known text before the cursor of `pid`'s focused field, or nil when it is unknown.
    func text(forPID pid: pid_t) -> String? {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.state.text(forPID: pid)
    }

    /// Called from the keyboard tap thread with every key-down that reached the frontmost app.
    func keyDownReachedApp(_ event: CGEvent) {
        // Roger That's own key events describe text it records through `inserted` instead.
        guard event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) else { return }
        let effect = Self.effect(
            keyCode: Int(event.getIntegerValueField(.keyboardEventKeycode)),
            flags: event.flags,
            characters: Self.characters(of: event)
        )
        self.update { $0.apply(effect) }
    }

    /// A mouse button went down outside Roger That's own windows.
    func clicked() {
        self.update { $0.forget() }
    }

    /// Roger That put `text` at the cursor of `pid`'s focused field.
    func inserted(_ text: String, pid: pid_t) {
        self.update { $0.inserted(text, pid: pid) }
    }

    static func effect(keyCode: Int, flags: CGEventFlags, characters: String) -> KeyEffect {
        if !flags.intersection([.maskCommand, .maskControl]).isEmpty { return .unknown }
        switch keyCode {
        case kVK_Return, kVK_ANSI_KeypadEnter:
            return .newline
        case kVK_Delete:
            // Option deletes a whole word.
            return flags.contains(.maskAlternate) ? .unknown : .deleteBackward
        case kVK_ForwardDelete:
            return .unchanged
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
             kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_Tab, kVK_Escape, kVK_Help:
            return .unknown
        default:
            break
        }
        guard !characters.isEmpty else { return .unchanged }
        // Function keys report characters in the private-use range AppKit reserves for them.
        let isText = characters.unicodeScalars.allSatisfy { scalar in
            !CharacterSet.controlCharacters.contains(scalar) && !(0xF700...0xF8FF).contains(scalar.value)
        }
        return isText ? .typed(characters) : .unknown
    }

    private static func characters(of event: CGEvent) -> String {
        var length = 0
        var buffer = [UniChar](repeating: 0, count: 8)
        event.keyboardGetUnicodeString(maxStringLength: buffer.count, actualStringLength: &length, unicodeString: &buffer)
        return String(utf16CodeUnits: buffer, count: min(max(length, 0), buffer.count))
    }

    private func update(_ change: (inout State) -> Void) {
        self.lock.lock()
        change(&self.state)
        self.lock.unlock()
    }
}
