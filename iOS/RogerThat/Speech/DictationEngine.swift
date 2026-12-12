import AVFoundation
import FluidAudio
import Observation
import SwiftUI
import UIKit

/// Records, transcribes live, and sends the text where it belongs: into a note, or to the keyboard. One recording at
/// a time. Also answers the keyboard: it keeps `host.json` current and starts or stops a dictation when the keyboard
/// asks.
@MainActor
@Observable
final class DictationEngine {
    enum Purpose: Equatable {
        case note(UUID)
        case keyboard(requestID: String)
    }

    enum Phase: Equatable {
        case idle
        case listening
        case finishing
    }

    /// New text appears about once a second while you talk.
    static let partialIntervalSeconds = 1.0
    static let sampleRate = 16_000.0
    /// Recordings shorter than this have no words worth transcribing.
    static let minimumSamples = 4_000
    /// As on the Mac: 0.25 s of silence before the recording lets Parakeet catch the first word.
    static let leadInSamples = 4_000
    /// Parakeet transcribes at least a second of audio.
    static let modelMinimumSamples = 16_000
    /// The Mac app's default filler words, left out when "Leave out filler words" is on.
    static let fillerWords: Set<String> = [
        "um", "uh", "er", "ah", "eh", "umm", "uhh", "err", "ahh", "ehh", "hmm", "hm", "mm", "mmm", "erm", "urm", "ugh",
    ]

    let model = SpeechModel()
    private let capture = AudioCapture()
    private let notes: NoteStore
    private let settings: AppSettings

    private(set) var phase: Phase = .idle
    private(set) var purpose: Purpose?
    private(set) var liveText = ""
    private(set) var startedAt: Date?
    var problem: String?
    /// The note a finished recording went to, for the notes screen to open.
    var finishedNoteID: UUID?
    /// The screen shown while the keyboard uses the app.
    var showsKeyboardSession = false
    /// The text of the last keyboard dictation, for that screen.
    private(set) var lastKeyboardText: String?
    private(set) var keyboardStatus: KeyboardStatus?

    private var launched = false
    private var isActive = true
    private var streamTask: Task<Void, Never>?
    /// The recording's live transcription: windows that cannot change any more are transcribed once, while you talk,
    /// so Stop only transcribes the last one.
    private var session: ParakeetIncrementalSession?
    private var streamStarted = false
    private var streamFailed = false
    /// Every sample of the recording, for a whole-recording pass if live transcription failed.
    private var recording: [Float] = []
    /// A note's text before this recording, when adding to it.
    private var noteBase = ""
    private var heartbeat: Timer?
    private var pendingKeyboardStart: String?
    /// A widget asked for a note before the app was in front.
    private var pendingNoteStart = false
    private var handledRequests: Set<String> = []
    private var ticks = 0
    private var host = HostState()
    private var commandObserver: DarwinObserver?
    private var keyboardObserver: DarwinObserver?

    init(notes: NoteStore, settings: AppSettings) {
        self.notes = notes
        self.settings = settings
    }

    var isRecordingNote: Bool {
        if case .note = self.purpose { return true }
        return false
    }

    var isServingKeyboard: Bool {
        if case .keyboard = self.purpose { return true }
        return false
    }

    /// Loudness of the microphone right now, 0 to about 1. Not observed: read it from a `TimelineView`.
    var currentLevel: Float { self.capture.level }

    /// The microphone is on: recording, or waiting for the keyboard after a dictation.
    private(set) var microphoneIsOn = false
    /// While idle with the microphone on, it turns off at this time.
    private(set) var readyUntil: Date?

    // MARK: - App life cycle

    func launch() {
        guard !self.launched else { return }
        self.launched = true
        let permission = AVAudioApplication.shared.recordPermission
        DiagnosticLog.note("launched; microphone permission \(permission.rawValue), onboarding done \(self.settings.hasFinishedOnboarding)", from: "app")
        self.model.load()
        self.keyboardStatus = SharedFile.keyboard.read(KeyboardStatus.self)
        self.commandObserver = DarwinObserver(.command) { [weak self] in self?.handleKeyboardCommand() }
        self.keyboardObserver = DarwinObserver(.keyboardSeen) { [weak self] in
            self?.keyboardStatus = SharedFile.keyboard.read(KeyboardStatus.self)
        }
        self.capture.onInterruption = { [weak self] in
            MainActor.assumeIsolated { self?.microphoneInterrupted() }
        }
        self.heartbeat = Timer.scheduledTimer(withTimeInterval: KeyboardLink.heartbeatInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        self.refreshHostPhase()
        self.publish(changed: true)
        #if DEBUG
        self.startTestRecordingIfAsked()
        #endif
    }

    #if DEBUG
    /// Debug builds only: with `ROGERTHAT_TEST_RECORD_SECONDS=<n>`, records a note for that long once the model is
    /// ready (use with `ROGERTHAT_TEST_AUDIO`), and logs how long the live and final passes took.
    private func startTestRecordingIfAsked() {
        guard let value = ProcessInfo.processInfo.environment["ROGERTHAT_TEST_RECORD_SECONDS"],
              let seconds = Double(value) else { return }
        Task {
            _ = try? await self.model.readyManager()
            print("RogerThatTest: model ready in \(self.model.loadSeconds ?? -1) s")
            self.startNote()
            try? await Task.sleep(for: .seconds(seconds))
            let stopped = Date()
            await self.finish()
            print("RogerThatTest: final text \(Date().timeIntervalSince(stopped)) s after Stop")
            print("RogerThatTest: note text: \(self.notes.notes.first?.text ?? "<none>")")
        }
    }
    #endif

    func scenePhaseChanged(_ phase: ScenePhase) {
        DiagnosticLog.note("scene \(phase)", from: "app")
        switch phase {
        case .active:
            self.isActive = true
            self.keyboardStatus = SharedFile.keyboard.read(KeyboardStatus.self)
            if let requestID = self.pendingKeyboardStart {
                self.pendingKeyboardStart = nil
                self.startKeyboardDictation(requestID: requestID)
            } else if self.pendingNoteStart {
                self.pendingNoteStart = false
                self.startNoteFromShortcut()
            }
        case .background:
            self.isActive = false
            self.notes.saveNow()
            DiagnosticLog.mirror(to: URL.documentsDirectory.appendingPathComponent("diagnostics.log"))
        default:
            return
        }
        self.refreshHostPhase()
        self.publish(changed: true)
    }

    /// `rogerthat://dictate?request=<id>`: the keyboard opened the app to start listening.
    /// `rogerthat://record`: a widget, the Lock Screen button or Siri asked for a new note.
    func handle(url: URL) {
        guard url.scheme == KeyboardLink.urlScheme else { return }
        if url.host == "record" {
            self.launch()
            DiagnosticLog.note("opened to record a note", from: "app")
            guard self.settings.hasFinishedOnboarding else { return }
            if self.isActive {
                self.startNoteFromShortcut()
            } else {
                self.pendingNoteStart = true
            }
            return
        }
        guard url.host == "dictate" else { return }
        self.launch()
        let requestID = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "request" }?.value ?? UUID().uuidString
        DiagnosticLog.note("opened by the keyboard for \(requestID.prefix(8))", from: "app")
        self.showsKeyboardSession = true
        self.startKeyboardDictation(requestID: requestID)
    }

    // MARK: - Notes

    /// A new note from a widget or the Lock Screen button, unless one is already being recorded.
    private func startNoteFromShortcut() {
        guard !self.isRecordingNote else { return }
        guard self.phase == .idle else {
            DiagnosticLog.note("record a note: busy (\(self.phase))", from: "app")
            return
        }
        self.startNote()
    }

    func startNote(appendingTo noteID: UUID? = nil) {
        guard self.phase == .idle else { return }
        let note = noteID.flatMap(self.notes.note(id:)) ?? self.notes.create()
        self.noteBase = note.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !self.begin(.note(note.id)), noteID == nil {
            self.notes.delete(note.id)
        }
    }

    // MARK: - Recording

    func stop() {
        Task { await self.finish() }
    }

    /// Ends the recording and throws away its audio.
    func cancel() {
        guard self.phase == .listening, let purpose = self.purpose else { return }
        let task = self.streamTask
        task?.cancel()
        _ = self.capture.endCollecting()
        // The next recording starts once this one's live transcription has stopped.
        self.streamTask = Task { await task?.value }
        self.session = nil
        if case let .note(id) = purpose {
            if self.noteBase.isEmpty, self.notes.note(id: id)?.duration == 0 {
                self.notes.delete(id)
            } else {
                self.notes.setText(self.noteBase, for: id)
            }
        }
        self.reset(after: purpose)
    }

    func finish() async {
        guard self.phase == .listening, let purpose = self.purpose else { return }
        let stoppedAt = Date()
        self.phase = .finishing
        self.host.phase = .transcribing
        self.publish(changed: true)

        let task = self.streamTask
        task?.cancel()
        await task?.value
        self.streamTask = nil
        let rest = self.capture.endCollecting()
        self.recording += rest
        let session = self.streamStarted && !self.streamFailed ? self.session : nil
        self.session = nil

        var text = self.liveText
        if self.recording.count >= Self.minimumSamples {
            do {
                let manager = try await self.model.readyManager()
                if let session {
                    do {
                        try await session.append(rest)
                        text = try await session.finish().text
                    } catch {
                        // Too short for the live session (under a second), or it failed: the whole recording at once.
                        text = try await Self.transcribeWhole(self.recording, with: manager)
                    }
                } else {
                    text = try await Self.transcribeWhole(self.recording, with: manager)
                }
                text = self.cleaned(text)
            } catch {
                var requestID: String?
                if case let .keyboard(id) = purpose { requestID = id }
                self.report("Transcription failed: \(error.localizedDescription)", requestID: requestID)
            }
        }

        let seconds = Double(self.recording.count) / Self.sampleRate
        DiagnosticLog.note(
            "finished \(String(format: "%.1f", seconds)) s of audio: \(text.count) characters, final text "
                + "\(String(format: "%.2f", Date().timeIntervalSince(stoppedAt))) s after Stop", from: "app")
        self.deliver(text.trimmingCharacters(in: .whitespacesAndNewlines), for: purpose, seconds: seconds)
        self.reset(after: purpose)
    }

    @discardableResult
    private func begin(_ purpose: Purpose) -> Bool {
        var requestID: String?
        if case let .keyboard(id) = purpose { requestID = id }
        guard AVAudioApplication.shared.recordPermission == .granted else {
            self.report("Roger That needs the microphone. Turn it on in Settings › Apps › Roger That.", requestID: requestID)
            return false
        }
        do {
            try self.capture.start()
            self.microphoneIsOn = true
        } catch {
            self.report("The microphone did not start: \(error.localizedDescription)", requestID: requestID)
            return false
        }
        self.capture.beginCollecting()
        DiagnosticLog.note("listening for \(purpose)", from: "app")
        self.purpose = purpose
        self.phase = .listening
        self.liveText = ""
        self.startedAt = Date()
        self.problem = nil
        self.recording = []
        self.session = nil
        self.streamStarted = false
        self.streamFailed = false

        if case let .keyboard(requestID) = purpose {
            self.handledRequests.insert(requestID)
            self.host.requestID = requestID
        } else {
            self.host.requestID = nil
            UIApplication.shared.isIdleTimerDisabled = true
        }
        self.host.phase = .listening
        self.host.liveText = ""
        self.host.problem = nil
        self.host.problemRequestID = nil
        self.publish(changed: true)

        let previous = self.streamTask
        self.streamTask = Task {
            // A cancelled recording may still be leaving the model; wait for it.
            await previous?.value
            await self.runStream()
        }
        return true
    }

    /// Feeds the microphone to the model's live transcription until cancelled. Audio that arrives while the model
    /// is still loading waits in the capture buffer.
    private func runStream() async {
        do {
            let manager = try await self.model.readyManager()
            let session = try await manager.makeIncrementalSession(source: .microphone)
            try await Self.shielded { try await session.append([Float](repeating: 0, count: Self.leadInSamples)) }
            // A cancelled recording must not hand its session to the next one: nothing waits between this check and
            // the assignment.
            try Task.checkCancellation()
            self.session = session
            self.streamStarted = true
            var unshown = 0
            while true {
                try await Task.sleep(for: .milliseconds(150))
                let chunk = self.capture.drain()
                guard !chunk.isEmpty else { continue }
                self.recording += chunk
                try await Self.shielded { try await session.append(chunk) }
                unshown += chunk.count
                guard !Task.isCancelled, unshown >= Int(Self.partialIntervalSeconds * Self.sampleRate),
                      await session.acceptedSampleCount >= Self.modelMinimumSamples
                else { continue }
                unshown = 0
                #if DEBUG
                let started = Date()
                #endif
                let partial = try await Self.shielded { try await session.preview() }
                #if DEBUG
                let audioSeconds = Double(self.recording.count) / Self.sampleRate
                print("RogerThatTest: live update took \(Date().timeIntervalSince(started)) s at \(audioSeconds) s of audio")
                #endif
                // A cancelled recording's last update must not land in the next one.
                guard !Task.isCancelled else { return }
                self.showLive(self.cleaned(partial.text))
            }
        } catch is CancellationError {
        } catch {
            // Keep recording; Stop transcribes the whole recording instead.
            DiagnosticLog.note("live transcription failed: \(error.localizedDescription)", from: "app")
            self.streamFailed = true
        }
    }

    /// Runs one step of the live session to its end even when Stop cancels the recording's task: a step cut short
    /// leaves the session unusable, and Stop would have to transcribe the whole recording again.
    private static func shielded<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await Task { try await work() }.value
    }

    /// The whole recording in one pass, with the same lead-in as the live session, and padded to the second of
    /// audio Parakeet needs.
    private static func transcribeWhole(_ recording: [Float], with manager: AsrManager) async throws -> String {
        var samples = [Float](repeating: 0, count: Self.leadInSamples) + recording
        if samples.count < Self.modelMinimumSamples {
            samples += [Float](repeating: 0, count: Self.modelMinimumSamples - samples.count)
        }
        return try await manager.transcribe(samples, source: .microphone).text
    }

    /// Parakeet writes what it hears, so filler words are taken out of its text, as the Mac app does. A sentence that
    /// started with one starts with the next word instead, and one that ended with one keeps its full stop.
    private func cleaned(_ text: String) -> String {
        guard self.settings.removesFillerWords else { return text }
        return Self.withoutFillers(text)
    }

    static func withoutFillers(_ text: String) -> String {
        var kept: [String] = []
        var capitalizeNext = false
        for word in text.split(separator: " ", omittingEmptySubsequences: true).map(String.init) {
            guard Self.fillerWords.contains(word.lowercased().trimmingCharacters(in: .punctuationCharacters)) else {
                kept.append(capitalizeNext ? word.prefix(1).uppercased() + word.dropFirst() : word)
                capitalizeNext = false
                continue
            }
            if word.first?.isUppercase == true { capitalizeNext = true }
            if let end = word.last, ".?!".contains(end), let last = kept.last, let lastEnd = last.last,
               !".?!".contains(lastEnd) {
                kept[kept.count - 1] = (",;:".contains(lastEnd) ? String(last.dropLast()) : last) + String(end)
            }
        }
        return kept.joined(separator: " ")
    }

    private func showLive(_ text: String) {
        guard self.phase == .listening else { return }
        self.liveText = text
        switch self.purpose {
        case let .note(id):
            self.notes.setText(Self.joined(self.noteBase, text), for: id)
        case .keyboard:
            self.host.liveText = text
            self.publish(changed: true)
        case nil:
            break
        }
    }

    private func deliver(_ text: String, for purpose: Purpose, seconds: TimeInterval) {
        switch purpose {
        case let .note(id):
            let combined = Self.joined(self.noteBase, text)
            if combined.isEmpty {
                self.notes.delete(id)
            } else {
                self.notes.setText(combined, for: id)
                self.notes.addDuration(seconds, to: id)
                self.finishedNoteID = id
            }
            self.notes.saveNow()
        case let .keyboard(requestID):
            self.host.result = DictationResult(requestID: requestID, text: text, finishedAt: Date())
            self.lastKeyboardText = text
        }
    }

    private func reset(after purpose: Purpose) {
        self.phase = .idle
        self.purpose = nil
        self.liveText = ""
        self.startedAt = nil
        self.noteBase = ""
        UIApplication.shared.isIdleTimerDisabled = false
        switch purpose {
        case .keyboard:
            // Stay ready, so the next dictation starts from the keyboard without opening the app.
            self.readyUntil = Date().addingTimeInterval(TimeInterval(self.settings.keepReadyMinutes * 60))
            DiagnosticLog.note("microphone stays on for \(self.settings.keepReadyMinutes) min", from: "app")
        case .note:
            if (self.readyUntil ?? .distantPast) < Date() {
                self.stopMicrophone(because: "the note ended")
            }
        }
        self.host.requestID = nil
        self.host.liveText = ""
        self.refreshHostPhase()
        self.publish(changed: true)
    }

    private static func joined(_ base: String, _ text: String) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { return text }
        if text.isEmpty { return base }
        return base + "\n\n" + text
    }

    // MARK: - Keyboard

    func turnOffMicrophone() {
        guard self.phase == .idle else { return }
        self.stopMicrophone(because: "you turned it off")
        self.refreshHostPhase()
        self.publish(changed: true)
    }

    private func handleKeyboardCommand() {
        guard let command = SharedFile.command.read(KeyboardCommand.self),
              Date().timeIntervalSince(command.sentAt) < 60
        else {
            DiagnosticLog.note("keyboard signal without a fresh command", from: "app")
            return
        }
        DiagnosticLog.note("keyboard asks \(command.kind.rawValue) for \(command.requestID.prefix(8))", from: "app")
        switch command.kind {
        case .start:
            self.startKeyboardDictation(requestID: command.requestID)
        case .stop:
            if self.purpose == .keyboard(requestID: command.requestID) { self.stop() }
        case .cancel:
            if self.purpose == .keyboard(requestID: command.requestID) { self.cancel() }
        }
    }

    private func startKeyboardDictation(requestID: String) {
        guard !self.handledRequests.contains(requestID) else { return }
        guard self.phase == .idle else {
            self.host.problem = "Roger That is busy recording a note."
            self.host.problemRequestID = requestID
            self.publish(changed: true)
            return
        }
        self.lastKeyboardText = nil
        if !self.begin(.keyboard(requestID: requestID)), !self.isActive {
            // Opened from the keyboard but not active yet: try again when it is.
            self.pendingKeyboardStart = requestID
        }
    }

    private func stopMicrophone(because reason: String) {
        DiagnosticLog.note("microphone off: \(reason)", from: "app")
        self.capture.stop()
        self.microphoneIsOn = false
        self.readyUntil = nil
    }

    private func microphoneInterrupted() {
        DiagnosticLog.note("microphone interrupted while \(self.phase)", from: "app")
        self.microphoneIsOn = self.capture.isRunning
        if self.phase == .listening {
            self.stop()
        } else {
            self.readyUntil = nil
            self.refreshHostPhase()
            self.publish(changed: true)
        }
    }

    private func tick() {
        self.ticks += 1
        if self.ticks % 5 == 0 { DiagnosticLog.mirror(to: URL.documentsDirectory.appendingPathComponent("diagnostics.log")) }
        if self.phase == .idle, self.capture.isRunning, (self.readyUntil ?? .distantPast) < Date() {
            self.stopMicrophone(because: self.readyUntil == nil ? "no keep-ready time was set" : "the keep-ready time ended")
            self.refreshHostPhase()
            self.publish(changed: true)
            return
        }
        self.publish(changed: false)
    }

    /// While idle: ready when the app is in front or the microphone is on (iOS does not let a suspended app start
    /// the microphone), off otherwise.
    private func refreshHostPhase() {
        guard self.phase == .idle else { return }
        self.host.phase = self.isActive || self.capture.isRunning ? .ready : .off
    }

    private func report(_ message: String, requestID: String? = nil) {
        DiagnosticLog.note("problem: \(message)", from: "app")
        self.problem = message
        self.host.problem = message
        self.host.problemRequestID = requestID
        self.publish(changed: true)
    }

    private func publish(changed: Bool) {
        self.host.heartbeat = Date()
        SharedFile.host.write(self.host)
        if changed { DarwinNotifications.post(.hostChanged) }
    }
}
