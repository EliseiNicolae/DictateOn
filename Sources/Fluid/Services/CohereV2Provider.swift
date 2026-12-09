import Foundation

#if arch(arm64)
import CoreML
import FluidAudio

@available(macOS 15.0, *)
final class CohereV2Provider: TranscriptionProvider {
    /// What Stop does with the recording.
    enum FinalRoute: Equatable {
        /// Hands the library's stream the last audio and takes its transcript.
        case finishStream
        /// Decodes the one window again with the last preview's tokens as a draft.
        case draftedWindow
        /// Drops any live state and has the library transcribe the whole recording in one go.
        case oneShot
    }

    /// How far live previews have read the recording in progress.
    enum Live: Equatable {
        case idle
        /// The recording fits one window, and previews decode that window here. `tokens` is the last preview as the
        /// model wrote it: the draft for the next decode of the same audio and more.
        case window(language: String, sampleCount: Int, tokens: [Int])
        /// The recording outgrew one window, so the library's stream cuts it into windows.
        case stream(language: String, sampleCount: Int, committedWindows: Int)
    }

    nonisolated deinit {}

    let name: String

    var isAvailable: Bool {
        true
    }

    private(set) var isReady: Bool = false

    var prefersNativeFileTranscription: Bool {
        true
    }

    var supportsWordTimings: Bool {
        true
    }

    var shouldClearCacheAfterCancellation: Bool {
        false
    }

    var preservesInstalledWeights: Bool {
        true
    }

    private let descriptor: CohereV2SpeechModelCatalog.Descriptor
    private let modelsDirectoryOverride: URL?
    private let languageCode: String
    private var manager: CohereV2AsrManager?
    /// Samples in the model's one window (35 s); 0 until the model is loaded.
    private var windowSampleCount: Int = 0
    private var live: Live = .idle
    private var lastStreamPartialText: String = ""
    /// The route the last Stop took.
    private(set) var lastFinalRoute: FinalRoute?

    /// Where each part of the model runs. The decoder is called once per token, and the Neural Engine goes idle
    /// between dictations: a call then takes about 5 ms there against under 4 ms on the CPU, and those calls are
    /// most of the wait after Stop. The encoder runs once per recording and stays where the model asks.
    nonisolated static func computeUnits(modelDefaults: CohereV2ComputeUnits) -> CohereV2ComputeUnits {
        var units = modelDefaults
        units.decoder = .cpuOnly
        return units
    }

    /// The decoder writes one token per call, which is most of the wait after Stop. A recording that fits one window
    /// already has the last preview's tokens, so the final only checks them in blocks and writes the new ending.
    /// Past one window the library's stream holds whole decoded windows, and finishing it reuses them; with none
    /// decoded yet it has nothing to reuse, and handing it the last audio can make it decode one more preview nobody
    /// sees before the final. Everything else is transcribed in one go.
    nonisolated static func finalRoute(live: Live, language: String, totalSamples: Int, windowSamples: Int) -> FinalRoute {
        switch live {
        case .idle:
            return .oneShot
        case let .window(liveLanguage, sampleCount, tokens):
            let holdsThisRecording = liveLanguage == language && sampleCount > 0 && totalSamples >= sampleCount
            return holdsThisRecording && !tokens.isEmpty && totalSamples <= windowSamples ? .draftedWindow : .oneShot
        case let .stream(liveLanguage, sampleCount, committedWindows):
            let holdsThisRecording = liveLanguage == language && sampleCount > 0 && totalSamples >= sampleCount
            return holdsThisRecording && committedWindows > 0 ? .finishStream : .oneShot
        }
    }

    /// Whether the library would decode part of this window again: a stretch of two seconds or more with no word
    /// where the timing head still heard speech. The same test as `CohereV2AsrManager.transcribe`, with its defaults.
    nonisolated static func heardSpeechWithoutWords(
        in window: CohereV2WindowTranscript,
        sampleRate: Int,
        options: CohereV2AsrManager.Options = CohereV2AsrManager.Options()
    ) -> Bool {
        let timed = [
            TimedWindow(
                start: Double(window.startSample) / Double(sampleRate),
                end: Double(window.endSample) / Double(sampleRate),
                words: window.words
            ),
        ]
        let merged = TimedWordMerge.merge(timed, options: options.merge)
        return TimedWordMerge.gaps(in: merged, windows: timed, options: options.merge).contains { gap in
            let speechFrames = window.speechFrameCenters.filter {
                $0 >= gap.start + options.retryEdgeSeconds && $0 <= gap.end - options.retryEdgeSeconds
            }
            return speechFrames.count >= options.retrySpeechFrames
        }
    }

    init(
        model: SettingsStore.SpeechModel,
        modelsDirectory: URL? = nil,
        languageCode: String = CohereV2SpeechModelCatalog.languageCode
    ) {
        let descriptor = model.cohereV2Descriptor ?? CohereV2SpeechModelCatalog.nano
        self.descriptor = descriptor
        self.name = descriptor.displayName
        self.modelsDirectoryOverride = modelsDirectory
        self.languageCode = languageCode
    }

    func prepare(progressHandler: ((ModelPreparationProgress) -> Void)? = nil) async throws {
        try Task.checkCancellation()
        guard self.isReady == false else { return }

        guard let modelsRoot = self.modelsRootDirectory() else {
            throw Self.makeError("Unable to resolve the model cache directory for \(self.descriptor.displayName).")
        }
        let directory = self.descriptor.cacheDirectory(in: modelsRoot)
        let relay = ModelPreparationProgressRelay(progressHandler)

        if !self.descriptor.artifactsAreComplete(at: directory) {
            if self.descriptor.hasPinnedArchive {
                _ = try await CohereV2ArchiveDownloader.ensurePresent(
                    descriptor: self.descriptor,
                    in: modelsRoot,
                    progressHandler: { relay.report($0) }
                )
            } else {
                throw Self.makeError(
                    "\(self.descriptor.displayName) model files were not found in \(directory.path)."
                )
            }
        }
        try Task.checkCancellation()

        let manager = CohereV2AsrManager()
        relay.report(.loading)
        let startedAt = Date()
        let computeUnits = try Self.computeUnits(
            modelDefaults: CohereV2ComputeUnits.defaults(for: CohereV2Manifest.load(from: directory))
        )
        // The first load builds the model for this Mac's Neural Engine, which can take a minute; report how far it is.
        try await manager.loadModels(from: directory, computeUnits: computeUnits, timing: true) { fraction in
            relay.report(ModelPreparationProgress(phase: .loading, fractionCompleted: fraction))
        }
        try Task.checkCancellation()

        self.manager = manager
        self.windowSampleCount = await manager.manifest?.windowSamples ?? 0
        self.forgetLive()
        self.isReady = true
        DebugLogger.shared.info(
            "CohereV2Provider: ready for \(self.descriptor.modelID) in \(String(format: "%.2f", Date().timeIntervalSince(startedAt)))s",
            source: "CohereV2Provider"
        )
    }

    func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        try await self.transcribeFinal(samples)
    }

    func transcribeStreaming(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        let manager = try self.requireManager()
        let language = self.currentLanguageCode()
        // Another language or a shorter buffer is a new recording.
        switch self.live {
        case .idle:
            break
        case let .window(liveLanguage, sampleCount, _), let .stream(liveLanguage, sampleCount, _):
            if liveLanguage != language || samples.count < sampleCount {
                await self.cancelLive(manager: manager)
            }
        }

        do {
            if case .stream = self.live {
                try await self.appendToStream(samples, language: language, manager: manager)
            } else if samples.count <= self.windowSampleCount {
                try await self.previewWindow(samples, language: language, manager: manager)
            } else {
                // The recording outgrew one window: the library's stream takes all of it from here on.
                try await manager.startStream(
                    language: language,
                    mode: .verbatim,
                    partialIntervalSeconds: self.descriptor.streamingPreviewIntervalSeconds
                )
                self.live = .stream(language: language, sampleCount: 0, committedWindows: 0)
                try await self.appendToStream(samples, language: language, manager: manager)
            }
        } catch {
            // A failed preview may have dropped audio. Drop the live state so Stop transcribes the whole recording.
            await self.cancelLive(manager: manager)
            throw error
        }
        return ASRTranscriptionResult(text: self.lastStreamPartialText, confidence: self.lastStreamPartialText.isEmpty ? 0 : 1)
    }

    /// A preview of a recording that fits one window: the whole window again, checking the last preview's tokens in
    /// blocks. Quiet new audio changes nothing, so the last preview stands, as in the library's stream.
    private func previewWindow(_ samples: [Float], language: String, manager: CohereV2AsrManager) async throws {
        var previewed = 0
        var draft: [Int] = []
        if case let .window(_, sampleCount, tokens) = self.live {
            previewed = sampleCount
            draft = tokens
        }
        let silenceLevel = CohereV2AsrManager.Options().partialSilenceLevel
        guard samples[previewed...].contains(where: { abs($0) >= silenceLevel }) else { return }
        let window = try await manager.transcribeWindow(
            samples: samples,
            language: language,
            mode: .verbatim,
            draft: draft,
            timed: false
        )
        self.live = .window(language: language, sampleCount: samples.count, tokens: window.tokens)
        self.lastStreamPartialText = window.text
    }

    private func appendToStream(_ samples: [Float], language: String, manager: CohereV2AsrManager) async throws {
        guard case let .stream(_, sampleCount, committedWindows) = self.live else { return }
        let delta = Array(samples.dropFirst(sampleCount))
        self.live = .stream(language: language, sampleCount: samples.count, committedWindows: committedWindows)
        guard !delta.isEmpty, let partial = try await manager.appendStream(delta) else { return }
        self.live = .stream(language: language, sampleCount: samples.count, committedWindows: partial.committedWindows)
        self.lastStreamPartialText = partial.text
    }

    func transcribeFinal(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        let manager = try self.requireManager()
        let language = self.currentLanguageCode()
        let startedAt = Date()
        let live = self.live
        var route = Self.finalRoute(
            live: live,
            language: language,
            totalSamples: samples.count,
            windowSamples: self.windowSampleCount
        )
        var text: String?

        switch (route, live) {
        case let (.finishStream, .stream(_, sampleCount, _)):
            let remaining = Array(samples.dropFirst(sampleCount))
            self.forgetLive()
            if !remaining.isEmpty {
                _ = try await manager.appendStream(remaining)
            }
            text = try await manager.finishStream().text
        case let (.draftedWindow, .window(_, _, tokens)):
            self.forgetLive()
            text = try await self.draftedFinal(samples, draft: tokens, language: language, manager: manager)
        default:
            break
        }
        if text == nil {
            route = .oneShot
            await self.cancelLive(manager: manager)
            text = try await manager.transcribe(audioSamples: samples, language: language).text
        }
        self.lastFinalRoute = route
        let finalText = text ?? ""

        let elapsed = Date().timeIntervalSince(startedAt)
        let audioSeconds = Double(samples.count) / 16_000.0
        let rtf = audioSeconds > 0 ? elapsed / audioSeconds : 0
        DebugLogger.shared.info(
            "CohereV2Provider: final transcription finished in \(String(format: "%.2f", elapsed))s " +
                "[model=\(self.descriptor.modelID), lang=\(language), route=\(route), audioSeconds=\(String(format: "%.2f", audioSeconds)), rtf=\(String(format: "%.2fx", rtf)), chars=\(finalText.count)]",
            source: "CohereV2Provider"
        )
        return ASRTranscriptionResult(text: finalText, confidence: finalText.isEmpty ? 0 : 1)
    }

    /// The final of a recording that fits one window, from the last preview's tokens. Returns nil when the library
    /// has to transcribe the recording itself: the decoder ran out of room, the window holds speech with no words
    /// (the library decodes that stretch again), or the drafted decode failed.
    private func draftedFinal(
        _ samples: [Float], draft: [Int], language: String, manager: CohereV2AsrManager
    ) async throws -> String? {
        do {
            let window = try await manager.transcribeWindow(
                samples: samples,
                language: language,
                mode: .verbatim,
                draft: draft,
                timed: true
            )
            guard !window.capped, !Self.heardSpeechWithoutWords(in: window, sampleRate: 16_000) else { return nil }
            return window.text
        } catch {
            if Task.isCancelled || error is CancellationError {
                throw error
            }
            DebugLogger.shared.warning(
                "CohereV2Provider: drafted final failed (\(error.localizedDescription)); transcribing in one go",
                source: "CohereV2Provider"
            )
            return nil
        }
    }

    func transcribeDictionaryTraining(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        let manager = try self.requireManager()
        await self.cancelLive(manager: manager)
        let language = self.currentLanguageCode()
        let transcription = try await manager.transcribe(audioSamples: samples, language: language)
        return ASRTranscriptionResult(text: transcription.text, confidence: transcription.text.isEmpty ? 0 : 1)
    }

    func transcribeWithWordTimings(_ samples: [Float]) async throws -> (result: ASRTranscriptionResult, words: [ASRWordTiming]) {
        let manager = try self.requireManager()
        await self.cancelLive(manager: manager)
        let language = self.currentLanguageCode()
        let transcription = try await manager.transcribe(audioSamples: samples, language: language)
        let result = ASRTranscriptionResult(text: transcription.text, confidence: transcription.text.isEmpty ? 0 : 1)
        let words = transcription.words.map { ASRWordTiming(text: $0.text, start: $0.start, end: $0.end) }
        return (result, words)
    }

    func transcribeFile(at fileURL: URL) async throws -> ASRTranscriptionResult {
        let manager = try self.requireManager()
        await self.cancelLive(manager: manager)
        let language = self.currentLanguageCode()
        let startedAt = Date()
        let transcription = try await manager.transcribe(audioFileAt: fileURL, language: language)
        let elapsed = Date().timeIntervalSince(startedAt)
        DebugLogger.shared.info(
            "CohereV2Provider: file transcription finished in \(String(format: "%.2f", elapsed))s " +
                "[model=\(self.descriptor.modelID), lang=\(language), file=\(fileURL.lastPathComponent), chars=\(transcription.text.count)]",
            source: "CohereV2Provider"
        )
        return ASRTranscriptionResult(text: transcription.text, confidence: transcription.text.isEmpty ? 0 : 1)
    }

    func cancelStreamingSession() async {
        guard let manager = self.manager else {
            self.forgetLive()
            return
        }
        await self.cancelLive(manager: manager)
    }

    func modelsExistOnDisk() -> Bool {
        guard let directory = self.modelDirectory() else { return false }
        return self.descriptor.artifactsAreComplete(at: directory)
    }

    func clearCache() async throws {
        self.isReady = false
        self.forgetLive()
        if let manager = self.manager {
            await manager.cancelStream()
            await manager.unload()
        }
        self.manager = nil
        guard let directory = self.modelDirectory() else { return }
        try await Task.detached(priority: .userInitiated) {
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
        }.value
    }

    /// Ends the library's stream if one is open and forgets the recording in progress.
    private func cancelLive(manager: CohereV2AsrManager) async {
        if case .stream = self.live {
            await manager.cancelStream()
        }
        self.forgetLive()
    }

    /// Clears what this provider remembers of the recording in progress; the library's stream is ended separately.
    private func forgetLive() {
        self.live = .idle
        self.lastStreamPartialText = ""
    }

    private func currentLanguageCode() -> String {
        self.languageCode
    }

    private func modelsRootDirectory() -> URL? {
        self.modelsDirectoryOverride ?? CohereV2SpeechModelCatalog.defaultModelsDirectory()
    }

    private func modelDirectory() -> URL? {
        self.modelsRootDirectory().map { self.descriptor.cacheDirectory(in: $0) }
    }

    private func requireManager() throws -> CohereV2AsrManager {
        guard let manager = self.manager else {
            throw Self.makeError("\(self.descriptor.displayName) is not loaded.")
        }
        return manager
    }

    private static func makeError(_ message: String) -> NSError {
        NSError(
            domain: "CohereV2Provider",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
}

#else

final class CohereV2Provider: TranscriptionProvider {
    let name: String
    let isAvailable = false
    let isReady = false
    let preservesInstalledWeights = true

    func cancelStreamingSession() async {}

    init(
        model: SettingsStore.SpeechModel,
        modelsDirectory: URL? = nil,
        languageCode: String = CohereV2SpeechModelCatalog.languageCode
    ) {
        self.name = model.cohereV2Descriptor?.displayName ?? "Cohere Transcribe 2 Nano"
    }

    func prepare(progressHandler: ((ModelPreparationProgress) -> Void)? = nil) async throws {
        throw NSError(
            domain: "CohereV2Provider",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "\(self.name) is only supported on Apple Silicon Macs."]
        )
    }

    func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        throw NSError(
            domain: "CohereV2Provider",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "\(self.name) is only supported on Apple Silicon Macs."]
        )
    }
}

#endif
