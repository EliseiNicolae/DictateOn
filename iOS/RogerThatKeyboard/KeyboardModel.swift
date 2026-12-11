import CoreGraphics
import Foundation
import Observation
import UIKit

/// The keyboard's side of a dictation. The app does the listening (keyboards cannot use the microphone), so the
/// keyboard asks it to start and stop, follows its live text, and types the result.
@MainActor
@Observable
final class KeyboardModel {
    enum Phase {
        case idle
        /// Opening the app, which starts listening.
        case opening
        /// Asked the running app to start; waiting for it to answer.
        case waiting
        case listening
        case transcribing
    }

    private(set) var phase: Phase = .idle
    private(set) var liveText = ""
    private(set) var message: String?
    private(set) var hasFullAccess = false
    private(set) var needsGlobeKey = true

    // Typing
    enum Layer: Equatable {
        case letters, numbers, symbols, emoji
    }

    enum Shift {
        case off
        /// The next letter only.
        case once
        case locked
    }

    /// The return key as Apple's keyboard draws it for the text field's return key type.
    struct ReturnStyle: Equatable {
        let symbol: String
        let isProminent: Bool
        let label: String
    }

    private(set) var layer: Layer = .letters
    private(set) var shift: Shift = .once
    private(set) var returnStyle = ReturnStyle(symbol: "return.left", isProminent: false, label: "return")
    private(set) var usesDarkKeys = false
    private(set) var suggestions: [Suggestion] = []
    // What the keys show while touched.
    private(set) var pressedKeys: Set<String> = []
    private(set) var previewKey: String?
    private(set) var alternates: AlternatesPopup?
    private(set) var isTrackpad = false

    /// The accents offered by a long press, laid out over the key.
    struct AlternatesPopup: Equatable {
        let keyID: String
        let options: [String]
        let originX: CGFloat
        let cellWidth: CGFloat
        let keyFrame: CGRect
        var selected: Int

        func index(at x: CGFloat) -> Int {
            min(max(Int((x - self.originX) / self.cellWidth), 0), self.options.count - 1)
        }
    }

    @ObservationIgnored private var lastShiftTap = Date.distantPast
    @ObservationIgnored private var cachedLayout: KeyLayout?
    @ObservationIgnored private var touches: [ObjectIdentifier: TouchState] = [:]
    @ObservationIgnored private let assistant = TextAssistant()
    @ObservationIgnored private var autocorrectOn = true
    /// The last automatic correction, offered back in the bar until the word changes.
    @ObservationIgnored private var lastCorrection: (original: String, corrected: String)?
    /// A suggestion added a space after its word: punctuation typed next takes that space's place.
    @ObservationIgnored private var spaceAfterSuggestion = false

    @ObservationIgnored weak var controller: KeyboardViewController?
    @ObservationIgnored private var status = KeyboardStatus(lastSeen: .distantPast, hasFullAccess: false)
    @ObservationIgnored private var observer: DarwinObserver?
    @ObservationIgnored private var poll: Timer?
    @ObservationIgnored private var phaseChangedAt = Date()

    func appeared() {
        guard let controller = self.controller else { return }
        self.hasFullAccess = controller.hasFullAccess
        self.needsGlobeKey = controller.needsInputModeSwitchKey
        self.layer = .letters
        self.pressedKeys = []
        self.previewKey = nil
        self.alternates = nil
        self.isTrackpad = false
        self.loadLexicon()
        self.textChanged()
        #if DEBUG
        self.startDemo()
        #endif
        self.setPhase(.idle)
        self.liveText = ""
        self.message = nil
        let host = SharedFile.host.read(HostState.self)
        DiagnosticLog.note(
            "appeared; full access \(self.hasFullAccess), globe key \(self.needsGlobeKey), app \(host?.phase.rawValue ?? "unknown") "
                + "answering \(host?.isAnswering ?? false)", from: "keyboard")
        guard self.hasFullAccess else { return }
        self.status = SharedFile.keyboard.read(KeyboardStatus.self) ?? self.status
        self.status.lastSeen = Date()
        self.status.hasFullAccess = true
        self.saveStatus()
        DarwinNotifications.post(.keyboardSeen)
        self.observer = DarwinObserver(.hostChanged) { [weak self] in self?.sync() }
        self.poll = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync() }
        }
        self.sync()
    }

    func disappeared() {
        self.observer = nil
        self.poll?.invalidate()
        self.poll = nil
    }

    // MARK: - Keys

    func micTapped() {
        DiagnosticLog.note("mic tapped while \(self.phase)", from: "keyboard")
        guard self.hasFullAccess else {
            self.message = "Turn on Allow Full Access: Settings › Apps › Roger That › Keyboards."
            return
        }
        switch self.phase {
        case .idle:
            self.start()
        case .listening:
            self.send(.stop)
            self.setPhase(.transcribing)
        case .opening, .waiting:
            self.send(.cancel)
            self.setPhase(.idle)
        case .transcribing:
            break
        }
    }

    /// The text field changed or was swapped: follow its return key, appearance and capitalization.
    func textChanged() {
        guard let proxy = self.proxy else { return }
        self.usesDarkKeys = proxy.keyboardAppearance == .dark
        self.returnStyle = switch proxy.returnKeyType ?? .default {
        case .go, .join, .route: ReturnStyle(symbol: "arrow.right", isProminent: true, label: "go")
        case .google, .search, .yahoo: ReturnStyle(symbol: "magnifyingglass", isProminent: true, label: "search")
        case .send: ReturnStyle(symbol: "arrow.up", isProminent: true, label: "send")
        case .done: ReturnStyle(symbol: "checkmark", isProminent: true, label: "done")
        case .next, .continue: ReturnStyle(symbol: "chevron.right", isProminent: false, label: "next")
        default: ReturnStyle(symbol: "return.left", isProminent: false, label: "return")
        }
        self.refreshShift()
        self.refreshSuggestions()
    }

    // MARK: - Touches

    /// One finger on the keys.
    private struct TouchState {
        enum Mode: Equatable {
            case tap
            /// Choosing an accent after a long press.
            case alternates
            /// Moving the cursor after a long press on the space bar; `anchor` is where the last step was taken.
            case trackpad(anchor: CGFloat)
            /// Started on 123/ABC: the keys switched at once, and lifting on a character types it and switches back.
            case layerSlide(from: Layer)
        }

        var key: Key
        var mode: Mode
        var timer: Task<Void, Never>?
    }

    func layout(width: CGFloat) -> KeyLayout {
        if let layout = self.cachedLayout, layout.width == width, layout.layer == self.layer,
           layout.showsGlobe == self.needsGlobeKey {
            return layout
        }
        let layout = KeyLayout(width: width, layer: self.layer, showsGlobe: self.needsGlobeKey)
        self.cachedLayout = layout
        return layout
    }

    func touchBegan(_ touch: ObjectIdentifier, at point: CGPoint, width: CGFloat) {
        guard self.layer != .emoji, let key = self.layout(width: width).key(at: point) else { return }
        // Typing fast: a new finger finishes the letter the other finger is still on.
        for (other, state) in self.touches where state.mode == .tap && state.key.character != nil {
            self.finish(other, typing: true)
        }
        UIDevice.current.playInputClick()
        var state = TouchState(key: key, mode: .tap)
        self.pressedKeys.insert(key.id)
        switch key.kind {
        case .character(let character):
            self.previewKey = key.id
            if !Alternates.options(for: character).isEmpty {
                state.timer = self.after(0.42) { $0.showAlternates(for: touch) }
            }
        case .shift:
            self.shiftTapped()
        case .delete:
            self.deleteBackward()
            state.timer = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(450))
                var count = 0
                while !Task.isCancelled, let self {
                    UIDevice.current.playInputClick()
                    if count < 18 {
                        self.deleteBackward()
                        try? await Task.sleep(for: .milliseconds(85))
                    } else {
                        // Held long: whole words, as Apple's keyboard does.
                        self.deleteWordBackward()
                        try? await Task.sleep(for: .milliseconds(260))
                    }
                    count += 1
                }
            }
        case .layer(let target, _):
            let from = self.layer
            self.show(target)
            state.mode = .layerSlide(from: from)
        case .space:
            state.timer = self.after(0.45) { $0.beginTrackpad(for: touch, at: point.x) }
        case .emoji, .globe, .returnKey:
            break
        }
        self.touches[touch] = state
    }

    func touchMoved(_ touch: ObjectIdentifier, to point: CGPoint, width: CGFloat) {
        guard var state = self.touches[touch] else { return }
        switch state.mode {
        case .alternates:
            if var popup = self.alternates {
                popup.selected = popup.index(at: point.x)
                if popup != self.alternates { self.alternates = popup }
            }
        case .trackpad(let anchor):
            let steps = Int((point.x - anchor) / 9)
            if steps != 0 {
                self.proxy?.adjustTextPosition(byCharacterOffset: steps)
                state.mode = .trackpad(anchor: anchor + CGFloat(steps) * 9)
            }
        case .tap, .layerSlide:
            guard state.key.character != nil || state.mode != .tap,
                  let key = self.layout(width: width).key(at: point), key.id != state.key.id,
                  key.character != nil else { break }
            // Sliding to another letter moves the press there.
            state.timer?.cancel()
            state.timer = nil
            self.pressedKeys.remove(state.key.id)
            self.pressedKeys.insert(key.id)
            self.previewKey = key.id
            state.key = key
            if state.mode == .tap, let character = key.character, !Alternates.options(for: character).isEmpty {
                state.timer = self.after(0.42) { $0.showAlternates(for: touch) }
            }
        }
        self.touches[touch] = state
    }

    func touchEnded(_ touch: ObjectIdentifier) {
        self.finish(touch, typing: true)
    }

    func touchCancelled(_ touch: ObjectIdentifier) {
        self.finish(touch, typing: false)
    }

    private func finish(_ touch: ObjectIdentifier, typing: Bool) {
        guard let state = self.touches.removeValue(forKey: touch) else { return }
        state.timer?.cancel()
        self.pressedKeys.remove(state.key.id)
        if self.previewKey == state.key.id { self.previewKey = nil }
        switch state.mode {
        case .alternates:
            if typing, let popup = self.alternates { self.insertTyped(popup.options[popup.selected]) }
            self.alternates = nil
        case .trackpad:
            self.isTrackpad = false
        case .layerSlide(let from):
            if typing, let character = state.key.character {
                self.typeCharacter(character)
                self.show(from)
            }
        case .tap:
            guard typing else { return }
            switch state.key.kind {
            case .character(let character): self.typeCharacter(character)
            case .space: self.space()
            case .returnKey: self.returnKey()
            case .emoji: self.show(.emoji)
            case .shift, .delete, .layer, .globe: break
            }
        }
    }

    private func after(_ seconds: Double, _ action: @escaping @MainActor (KeyboardModel) -> Void) -> Task<Void, Never> {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            action(self)
        }
    }

    private func showAlternates(for touch: ObjectIdentifier) {
        guard var state = self.touches[touch], state.mode == .tap, let character = state.key.character,
              let layout = self.cachedLayout else { return }
        var options = Alternates.options(for: character)
        if self.shift != .off { options = options.map { $0.uppercased() } }
        let key = state.key
        let cellWidth = key.frame.width + 2
        let total = cellWidth * CGFloat(options.count)
        // Opens toward the middle of the keyboard, the first accent next to the key.
        let opensLeft = key.frame.midX > layout.width / 2
        if opensLeft { options.reverse() }
        var originX = opensLeft ? key.frame.maxX - total : key.frame.minX
        originX = min(max(originX, KeyLayout.edge), layout.width - KeyLayout.edge - total)
        self.previewKey = nil
        self.alternates = AlternatesPopup(
            keyID: key.id, options: options, originX: originX, cellWidth: cellWidth, keyFrame: key.frame,
            selected: opensLeft ? options.count - 1 : 0)
        state.mode = .alternates
        self.touches[touch] = state
    }

    private func beginTrackpad(for touch: ObjectIdentifier, at x: CGFloat) {
        guard var state = self.touches[touch], state.mode == .tap else { return }
        state.mode = .trackpad(anchor: x)
        self.touches[touch] = state
        self.isTrackpad = true
    }

    /// For VoiceOver and the UI tests: what a tap on `key` does.
    func activate(_ key: Key) {
        switch key.kind {
        case .character(let character): self.typeCharacter(character)
        case .shift: self.shiftTapped()
        case .delete: self.deleteBackward()
        case .layer(let target, _): self.show(target)
        case .emoji: self.show(.emoji)
        case .space: self.space()
        case .returnKey: self.returnKey()
        case .globe: self.controller?.advanceToNextInputMode()
        }
    }

    #if DEBUG
    @ObservationIgnored private var demoToken: NSObject?

    /// Debug builds: holds a key down (`preview:q`, `accents:e`) as the app's ROGERTHAT_KEYBOARD_DEMO asks, so
    /// screenshots can show the key preview and the accents.
    private func startDemo() {
        guard let demo = UserDefaults(suiteName: KeyboardLink.appGroup)?.string(forKey: "debugKeyboardDemo") else { return }
        let parts = demo.split(separator: ":").map(String.init)
        guard parts.count == 2 else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, let width = self.controller?.view.bounds.width, width > 0,
                  let key = self.layout(width: width).key(id: "key.\(parts[1])") else { return }
            let token = NSObject()
            self.demoToken = token
            self.touchBegan(ObjectIdentifier(token), at: CGPoint(x: key.frame.midX, y: key.frame.midY), width: width)
        }
    }
    #endif

    // MARK: - Typing

    private func typeCharacter(_ character: String) {
        let text = self.shift == .off ? character : character.uppercased()
        if Self.sentencePunctuation.contains(character) {
            self.autocorrectCurrentWord()
            if self.spaceAfterSuggestion, self.proxy?.documentContextBeforeInput?.hasSuffix(" ") == true {
                self.proxy?.deleteBackward()
            }
        }
        self.insertTyped(text)
        if self.layer != .letters, self.layer != .emoji, character == "'" { self.layer = .letters }
    }

    private static let sentencePunctuation: Set<String> = [".", ",", "?", "!", ":", ";"]

    private func insertTyped(_ text: String) {
        guard let proxy = self.proxy else { return }
        proxy.insertText(text)
        if self.shift == .once { self.shift = .off }
        self.spaceAfterSuggestion = false
        self.afterEdit()
    }

    func typeEmoji(_ emoji: String) {
        guard let proxy = self.proxy else { return }
        UIDevice.current.playInputClick()
        proxy.insertText(emoji)
        self.spaceAfterSuggestion = false
        EmojiRecents.add(emoji)
        self.afterEdit()
    }

    /// A space, or ". " for a second space after a word, as Apple's keyboard does. Corrects the word first.
    func space() {
        guard let proxy = self.proxy else { return }
        self.autocorrectCurrentWord()
        let before = proxy.documentContextBeforeInput ?? ""
        if before.hasSuffix(" "), !self.spaceAfterSuggestion,
           let previous = before.dropLast().last, previous.isLetter || previous.isNumber {
            proxy.deleteBackward()
            proxy.insertText(". ")
        } else {
            proxy.insertText(" ")
        }
        self.spaceAfterSuggestion = false
        if self.layer == .numbers || self.layer == .symbols { self.layer = .letters }
        self.afterEdit()
    }

    func returnKey() {
        self.autocorrectCurrentWord()
        self.proxy?.insertText("\n")
        self.spaceAfterSuggestion = false
        self.afterEdit()
    }

    func deleteBackward() {
        self.proxy?.deleteBackward()
        self.spaceAfterSuggestion = false
        self.afterEdit()
    }

    /// Deletes back to the start of the word (and the spaces after it).
    private func deleteWordBackward() {
        guard let proxy = self.proxy else { return }
        let before = proxy.documentContextBeforeInput ?? ""
        var count = 0
        var characters = before.reversed().makeIterator()
        var next = characters.next()
        while let character = next, character.isWhitespace {
            count += 1
            next = characters.next()
        }
        while let character = next, character.isLetter || character.isNumber || character == "'" {
            count += 1
            next = characters.next()
        }
        for _ in 0..<max(count, 1) { proxy.deleteBackward() }
        self.spaceAfterSuggestion = false
        self.afterEdit()
    }

    /// One tap: the next letter is a capital. Two quick taps: caps lock. A tap while on: off.
    func shiftTapped() {
        let now = Date()
        switch self.shift {
        case .off:
            self.shift = now.timeIntervalSince(self.lastShiftTap) < 0.35 ? .locked : .once
        case .once:
            self.shift = now.timeIntervalSince(self.lastShiftTap) < 0.35 ? .locked : .off
        case .locked:
            self.shift = .off
        }
        self.lastShiftTap = now
    }

    func show(_ layer: Layer) {
        self.layer = layer
    }

    /// The person tapped a word in the bar.
    func choose(_ suggestion: Suggestion) {
        guard let proxy = self.proxy else { return }
        UIDevice.current.playInputClick()
        let word = self.currentWord()
        switch suggestion.kind {
        case .keep:
            self.assistant.learn(word)
            proxy.insertText(" ")
        case .typed:
            proxy.insertText(" ")
        case .revert:
            self.assistant.learn(suggestion.text)
            self.replaceCurrentWord(word, with: suggestion.text + " ")
        case .correction, .completion:
            self.replaceCurrentWord(word, with: suggestion.text + " ")
        }
        self.lastCorrection = nil
        if self.shift == .once { self.shift = .off }
        self.afterEdit()
        self.spaceAfterSuggestion = true
    }

    private func afterEdit() {
        self.refreshShift()
        self.refreshSuggestions()
    }

    // MARK: - Corrections

    func loadLexicon() {
        self.autocorrectOn = UserDefaults(suiteName: KeyboardLink.appGroup)?.object(forKey: KeyboardLink.autocorrectKey) as? Bool ?? true
        self.controller?.requestSupplementaryLexicon { [weak self] lexicon in
            Task { @MainActor in self?.assistant.load(lexicon) }
        }
    }

    /// The letters right before the cursor.
    private func currentWord() -> String {
        let before = self.proxy?.documentContextBeforeInput ?? ""
        return String(before.reversed().prefix { $0.isLetter || $0 == "'" || $0 == "’" }.reversed())
    }

    private var correctsWords: Bool {
        guard self.autocorrectOn, let proxy = self.proxy else { return false }
        if proxy.autocorrectionType == .no || proxy.isSecureTextEntry == true { return false }
        switch proxy.keyboardType ?? .default {
        case .URL, .emailAddress, .twitter, .numberPad, .phonePad, .decimalPad, .asciiCapableNumberPad: return false
        default: break
        }
        if let type = proxy.textContentType,
           [.username, .password, .newPassword, .emailAddress, .URL, .oneTimeCode].contains(type) {
            return false
        }
        return true
    }

    private func autocorrectCurrentWord() {
        guard self.correctsWords, !self.spaceAfterSuggestion else { return }
        let word = self.currentWord()
        guard !word.isEmpty, let correction = self.assistant.correction(for: word), correction != word else { return }
        self.replaceCurrentWord(word, with: correction)
        self.lastCorrection = (word, correction)
    }

    private func replaceCurrentWord(_ word: String, with text: String) {
        guard let proxy = self.proxy else { return }
        for _ in word { proxy.deleteBackward() }
        proxy.insertText(text)
    }

    private func refreshSuggestions() {
        let word = self.currentWord()
        guard self.correctsWords || self.autocorrectOn, !word.isEmpty,
              self.proxy?.isSecureTextEntry != true else {
            if !self.suggestions.isEmpty { self.suggestions = [] }
            return
        }
        var revert: String?
        if let last = self.lastCorrection {
            if last.corrected == word { revert = last.original } else { self.lastCorrection = nil }
        }
        let new = self.assistant.suggestions(for: word, revertingTo: revert)
            .filter { self.correctsWords || $0.kind != .correction }
        if new != self.suggestions { self.suggestions = new }
    }

    /// Capital for the next letter at the start of a sentence (or word), as the text field asks.
    private func refreshShift() {
        guard self.shift != .locked, let proxy = self.proxy else { return }
        let before = proxy.documentContextBeforeInput ?? ""
        let capitalize: Bool
        switch proxy.autocapitalizationType ?? .sentences {
        case .none:
            capitalize = false
        case .allCharacters:
            capitalize = true
        case .words:
            capitalize = before.last.map(\.isWhitespace) ?? true
        default:
            if before.isEmpty || before.last?.isNewline == true {
                capitalize = true
            } else if before.last?.isWhitespace == true {
                let trimmed = before.trimmingCharacters(in: .whitespaces)
                capitalize = trimmed.isEmpty || trimmed.last.map { ".!?\n".contains($0) } ?? true
            } else {
                capitalize = false
            }
        }
        let shift: Shift = capitalize ? .once : .off
        if shift != self.shift { self.shift = shift }
    }

    // MARK: - Dictation

    private var proxy: UITextDocumentProxy? { self.controller?.textDocumentProxy }

    private func start() {
        let requestID = UUID().uuidString
        self.status.pendingRequestID = requestID
        self.saveStatus()
        SharedFile.command.write(KeyboardCommand(kind: .start, requestID: requestID, sentAt: Date()))
        self.message = nil
        self.liveText = ""
        if let host = SharedFile.host.read(HostState.self), host.isAnswering, host.phase == .ready {
            // The app is running with the microphone available: no need to open it.
            DiagnosticLog.note("asking the running app to listen (\(requestID.prefix(8)))", from: "keyboard")
            self.setPhase(.waiting)
            DarwinNotifications.post(.command)
        } else {
            self.openApp()
        }
    }

    private func openApp() {
        guard let requestID = self.status.pendingRequestID else { return }
        self.setPhase(.opening)
        DiagnosticLog.note("opening the app (\(requestID.prefix(8)))", from: "keyboard")
        self.controller?.openContainingApp(KeyboardLink.dictateURL(requestID: requestID))
    }

    private func send(_ kind: KeyboardCommand.Kind) {
        guard let requestID = self.status.pendingRequestID else { return }
        SharedFile.command.write(KeyboardCommand(kind: kind, requestID: requestID, sentAt: Date()))
        DarwinNotifications.post(.command)
    }

    /// Follows the app's state for this keyboard's dictation, and types its text when it is done.
    private func sync() {
        guard self.hasFullAccess else { return }
        let host = SharedFile.host.read(HostState.self) ?? HostState()
        let pending = self.status.pendingRequestID

        if let result = host.result, let pending, result.requestID == pending,
           self.status.insertedRequestID != pending,
           Date().timeIntervalSince(result.finishedAt) < KeyboardLink.resultLifetime {
            self.status.insertedRequestID = pending
            self.saveStatus()
            DiagnosticLog.note("typing \(result.text.count) characters", from: "keyboard")
            self.typeDictation(result.text)
            self.liveText = ""
            self.setPhase(.idle)
            return
        }

        let isMine = pending != nil && host.requestID == pending && host.isAnswering
        if isMine, host.phase == .listening {
            self.liveText = host.liveText
            self.message = nil
            self.setPhase(.listening)
            return
        }
        if isMine, host.phase == .transcribing {
            self.setPhase(.transcribing)
            return
        }

        switch self.phase {
        case .listening, .transcribing:
            self.liveText = ""
            self.setPhase(.idle)
            if !host.isAnswering { self.message = "Roger That stopped. Tap the microphone to start again." }
        case .waiting:
            if let problem = host.problem, host.problemRequestID == pending {
                self.message = problem
                self.setPhase(.idle)
            } else if self.secondsInPhase > 1.5 {
                // The app did not answer in time: open it instead.
                self.openApp()
            }
        case .opening:
            if self.secondsInPhase > 4 {
                self.setPhase(.idle)
                self.message = "Open the Roger That app, then come back here."
            }
        case .idle:
            if host.isAnswering, host.phase == .listening, host.requestID == nil {
                self.message = "Roger That is recording a note."
            } else if self.message == "Roger That is recording a note." {
                self.message = nil
            }
        }
    }

    /// Types `text`, with a space before it when it follows a word.
    private func typeDictation(_ text: String) {
        guard !text.isEmpty, let proxy = self.proxy else { return }
        var output = text
        if let before = proxy.documentContextBeforeInput, let last = before.last, !last.isWhitespace,
           let first = output.first, !first.isPunctuation {
            output = " " + output
        }
        proxy.insertText(output)
        self.afterEdit()
    }

    private var secondsInPhase: TimeInterval { Date().timeIntervalSince(self.phaseChangedAt) }

    private func setPhase(_ phase: Phase) {
        guard phase != self.phase else { return }
        DiagnosticLog.note("\(self.phase) -> \(phase)", from: "keyboard")
        self.phase = phase
        self.phaseChangedAt = Date()
    }

    private func saveStatus() {
        SharedFile.keyboard.write(self.status)
    }
}
