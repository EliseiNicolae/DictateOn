import AVFoundation
import FluidAudio
import Observation
import SwiftUI
import UIKit

/// Records, transcribes live, and writes the text into a note. One recording at a time; the microphone is on only
/// while it runs.
@MainActor
@Observable
final class DictationEngine {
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
    /// The note being recorded, until its text is written.
    private(set) var recordingNoteID: UUID?
    private(set) var liveText = ""
    private(set) var startedAt: Date?
    var problem: String?
    /// The note a finished recording went to, for the notes screen to open.
    var finishedNoteID: UUID?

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
    /// The note's tags before this recording, for Cancel to put back.
    private var noteBaseTags: [String] = []
    /// A widget asked for a note before the app was in front.
    private var pendingNoteStart = false

    init(notes: NoteStore, settings: AppSettings) {
        self.notes = notes
        self.settings = settings
    }

    var isRecordingNote: Bool { self.recordingNoteID != nil }

    /// Loudness of the microphone right now, 0 to about 1. Not observed: read it from a `TimelineView`.
    var currentLevel: Float { self.capture.level }

    // MARK: - App life cycle

    func launch() {
        guard !self.launched else { return }
        self.launched = true
        let permission = AVAudioApplication.shared.recordPermission
        DiagnosticLog.note("launched; microphone permission \(permission.rawValue), onboarding done \(self.settings.hasFinishedOnboarding)", from: "app")
        self.model.load()
        self.capture.onInterruption = { [weak self] in
            MainActor.assumeIsolated { self?.microphoneInterrupted() }
        }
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
            print("RogerThatTest: note tags: \(self.notes.notes.first?.tags ?? [])")
        }
    }
    #endif

    func scenePhaseChanged(_ phase: ScenePhase) {
        DiagnosticLog.note("scene \(phase)", from: "app")
        switch phase {
        case .active:
            self.isActive = true
            if self.pendingNoteStart {
                self.pendingNoteStart = false
                self.startNoteFromShortcut()
            }
        case .background:
            self.isActive = false
            self.notes.saveNow()
            self.mirrorDiagnostics()
        default:
            break
        }
    }

    /// `rogerthat://record`: a widget, the Lock Screen button or Siri asked for a new note.
    func handle(url: URL) {
        guard url.scheme == AppLink.urlScheme, url.host == "record" else { return }
        self.launch()
        DiagnosticLog.note("opened to record a note", from: "app")
        guard self.settings.hasFinishedOnboarding else { return }
        if self.isActive {
            self.startNoteFromShortcut()
        } else {
            self.pendingNoteStart = true
        }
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
        self.noteBaseTags = note.tags
        if !self.begin(noteID: note.id), noteID == nil {
            self.notes.delete(note.id)
        }
    }

    // MARK: - Recording

    func stop() {
        Task { await self.finish() }
    }

    /// Ends the recording and throws away its audio.
    func cancel() {
        guard self.phase == .listening, let id = self.recordingNoteID else { return }
        let task = self.streamTask
        task?.cancel()
        _ = self.capture.endCollecting()
        // The next recording starts once this one's live transcription has stopped.
        self.streamTask = Task { await task?.value }
        self.session = nil
        if self.noteBase.isEmpty, self.notes.note(id: id)?.duration == 0 {
            self.notes.delete(id)
        } else {
            self.notes.setText(self.noteBase, for: id)
            self.notes.setTags(self.noteBaseTags, for: id)
        }
        self.reset()
    }

    func finish() async {
        guard self.phase == .listening, let id = self.recordingNoteID else { return }
        let stoppedAt = Date()
        self.phase = .finishing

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
                self.report("Transcription failed: \(error.localizedDescription)")
            }
        }

        let seconds = Double(self.recording.count) / Self.sampleRate
        DiagnosticLog.note(
            "finished \(String(format: "%.1f", seconds)) s of audio: \(text.count) characters, final text "
                + "\(String(format: "%.2f", Date().timeIntervalSince(stoppedAt))) s after Stop", from: "app")
        self.deliver(text.trimmingCharacters(in: .whitespacesAndNewlines), to: id, seconds: seconds)
        self.reset()
    }

    @discardableResult
    private func begin(noteID: UUID) -> Bool {
        guard AVAudioApplication.shared.recordPermission == .granted else {
            self.report("Roger That needs the microphone. Turn it on in Settings › Apps › Roger That.")
            return false
        }
        do {
            try self.capture.start()
        } catch {
            self.report("The microphone did not start: \(error.localizedDescription)")
            return false
        }
        self.capture.beginCollecting()
        DiagnosticLog.note("listening for a note", from: "app")
        self.recordingNoteID = noteID
        self.phase = .listening
        self.liveText = ""
        self.startedAt = Date()
        self.problem = nil
        self.recording = []
        self.session = nil
        self.streamStarted = false
        self.streamFailed = false
        UIApplication.shared.isIdleTimerDisabled = true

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
        guard self.phase == .listening, let id = self.recordingNoteID else { return }
        self.liveText = text
        self.notes.setText(Self.joined(self.noteBase, text), for: id)
    }

    private func deliver(_ text: String, to id: UUID, seconds: TimeInterval) {
        // Only the new text: the note's earlier text had its tags taken out when it was recorded.
        let (spoken, tags) = TagParser.extract(from: text, knownTags: self.notes.allTags)
        let combined = Self.joined(self.noteBase, spoken)
        if combined.isEmpty {
            self.notes.delete(id)
        } else {
            self.notes.setText(combined, for: id)
            for tag in tags {
                self.notes.addTag(tag, to: id)
            }
            self.notes.addDuration(seconds, to: id)
            self.finishedNoteID = id
        }
        self.notes.saveNow()
    }

    /// Turns the microphone off once the note's text is written or the recording is cancelled. It stays on until
    /// then because, with the screen locked, it is what keeps iOS from suspending the app before the note is saved.
    private func reset() {
        self.phase = .idle
        self.recordingNoteID = nil
        self.liveText = ""
        self.startedAt = nil
        self.noteBase = ""
        self.noteBaseTags = []
        UIApplication.shared.isIdleTimerDisabled = false
        self.capture.stop()
        DiagnosticLog.note("microphone off", from: "app")
        self.mirrorDiagnostics()
    }

    private static func joined(_ base: String, _ text: String) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { return text }
        if text.isEmpty { return base }
        return base + "\n\n" + text
    }

    // MARK: - Microphone and problems

    /// iOS took the microphone away (a phone call, Siri): the note keeps what was recorded so far.
    private func microphoneInterrupted() {
        DiagnosticLog.note("microphone interrupted while \(self.phase)", from: "app")
        if self.phase == .listening {
            self.stop()
        }
    }

    private func report(_ message: String) {
        DiagnosticLog.note("problem: \(message)", from: "app")
        self.problem = message
    }

    /// Copies the diagnostics log where Xcode's device tools can read it.
    private func mirrorDiagnostics() {
        DiagnosticLog.mirror(to: URL.documentsDirectory.appendingPathComponent("diagnostics.log"))
    }
}
