import Foundation

#if arch(arm64)
import CoreML
import FluidAudio

@available(macOS 15.0, *)
final class CohereV2Provider: TranscriptionProvider {
    /// What Stop does with the open window of the recording.
    enum FinalRoute: Equatable {
        /// Takes the open window's last preview as it is: nothing was said after it.
        case lastPreview
        /// Decodes the open window again with the last preview's tokens as a draft.
        case draftedWindow
        /// Drops any live state and has the library transcribe the whole recording in one go.
        case oneShot
    }

    /// What live previews have decoded of the recording in progress. The recording is cut into overlapping windows of
    /// `liveWindowSeconds` with the library's window plan for long audio: each window the audio so far closes is
    /// decoded once, and previews decode only the open window at the end.
    struct Live {
        let language: String
        /// `clean` when Remove Filler Words is on: the model leaves out fillers and repeated words itself.
        let mode: CohereV2TranscriptMode
        /// Samples the last preview read.
        var sampleCount = 0
        /// Windows the audio closed, decoded once each, with word times.
        var closed: [CohereV2WindowTranscript] = []
        /// Where the open window starts.
        var openStart = 0
        /// The open window's last preview, with word times. Its tokens are the draft for the next decode of the same
        /// start and more audio.
        var openPreview: CohereV2WindowTranscript?
        /// Stretches already decoded again where speech went without words, for Stop to reuse.
        var retries: [CohereV2WindowTranscript] = []
        /// The recording's sound so far, to tell whether the speaker is talking at its end.
        var sound = SpeechPauseDetector()

        init(language: String, mode: CohereV2TranscriptMode = .verbatim) {
            self.language = language
            self.mode = mode
        }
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

    var previewsWhenSpeakerPauses: Bool {
        true
    }

    func noteStopShortcutPressed(atSample sample: Int?, speakerWasTalking: Bool) {
        self.stopShortcutStartSample = sample
        self.speakerWasTalkingAtStop = speakerWasTalking
    }

    /// The model loading where it is meant to run while the CPU stands in for the Neural Engine. Letting go of it
    /// stops the load.
    private final nonisolated class NeuralEngineLoad: Sendable {
        private let load: Task<CohereV2AsrManager, Error>
        private let adoption: Task<Void, Never>

        init(load: Task<CohereV2AsrManager, Error>, adoption: Task<Void, Never>) {
            self.load = load
            self.adoption = adoption
        }

        deinit {
            self.load.cancel()
            self.adoption.cancel()
        }

        /// Returns once the load has ended and no longer reads the model's files. Core ML finishes the piece it is
        /// building first, which can take several seconds.
        func stop() async {
            self.load.cancel()
            self.adoption.cancel()
            _ = await self.load.result
        }
    }

    private let descriptor: CohereV2SpeechModelCatalog.Descriptor
    private let modelsDirectoryOverride: URL?
    private let neuralEngineNotesDirectory: URL?
    /// The language every request asks for; nil follows the language picked in Voice Engine.
    private let languageCodeOverride: String?
    private var manager: CohereV2AsrManager?
    private var neuralEngineLoad: NeuralEngineLoad?
    /// Whether the CPU is standing in for the Neural Engine, which is still building the model for the first time.
    var isStandingInForNeuralEngine: Bool {
        self.neuralEngineLoad != nil
    }

    /// Samples in the model's longest window (35 s); 0 until the model is loaded.
    private var windowSampleCount: Int = 0
    private var live: Live?
    private var lastStreamPartialText: String = ""
    /// The route the last Stop took.
    private(set) var lastFinalRoute: FinalRoute?
    /// Where the keys that stop the recording began to be pressed, for the next Stop only.
    private var stopShortcutStartSample: Int?
    /// Whether the speaker was still mid-word when Stop was asked for, for the next Stop only.
    private var speakerWasTalkingAtStop = false

    /// Pressing a shortcut, up to the release that stops the recording, takes a fraction of a second. A key held longer
    /// was held for something else, perhaps while speaking, and then nothing at the end is taken for the keys.
    nonisolated static let longestShortcutSamples = 12_800

    /// The end of the audio Stop checks for speech, or nil when the end of the recording cannot be trusted. The keys
    /// that stop the recording make their own sound, often louder than the voice: from the moment they began to be
    /// pressed the audio is theirs. With no key held, only the click of the last key is left out.
    nonisolated static func speechCheckEnd(sampleCount: Int, shortcutStartSample: Int?) -> Int? {
        let lastChecked = sampleCount - SpeechPauseDetector.keyClickFrames * SpeechPauseDetector.frameSamples
        guard let start = shortcutStartSample else { return lastChecked }
        guard sampleCount - start <= Self.longestShortcutSamples else { return nil }
        return min(lastChecked, max(0, start))
    }

    /// Where each part of the model runs. The decoder is called once per token, and the Neural Engine goes idle
    /// between dictations: a call then takes about 5 ms there against under 4 ms on the CPU, and those calls are
    /// most of the wait after Stop. The encoder runs once per recording and stays where the model asks.
    nonisolated static func computeUnits(modelDefaults: CohereV2ComputeUnits) -> CohereV2ComputeUnits {
        var units = modelDefaults
        units.decoder = .cpuOnly
        return units
    }

    /// Where the model runs until this Mac has built it for the Neural Engine: the CPU takes the Neural Engine's
    /// parts. The build takes about a minute, and the model cannot transcribe there until it is done; the CPU loads
    /// the same files in a couple of seconds. Nil when no part runs on the Neural Engine.
    nonisolated static func standInComputeUnits(for units: CohereV2ComputeUnits) -> CohereV2ComputeUnits? {
        func buildsForNeuralEngine(_ unit: MLComputeUnits) -> Bool {
            unit == .cpuAndNeuralEngine || unit == .all
        }
        let parts = [units.encoder, units.timingHeads, units.decoder]
        guard parts.contains(where: buildsForNeuralEngine) else { return nil }
        func standIn(_ unit: MLComputeUnits) -> MLComputeUnits {
            buildsForNeuralEngine(unit) ? .cpuOnly : unit
        }
        return CohereV2ComputeUnits(
            encoder: standIn(units.encoder),
            timingHeads: standIn(units.timingHeads),
            decoder: standIn(units.decoder)
        )
    }

    /// Live windows are at most this long. The encoder has 5, 15 and 35 s shapes, and its 35 s pass takes over twice
    /// as long as its 15 s one; with 15 s windows the open window that Stop decodes stays on the faster shapes however
    /// long the dictation runs. The library's merge joins the windows by word times, as it does for long audio.
    nonisolated static let liveWindowSeconds = 15.0

    nonisolated static let liveWindowPlan = LongAudioWindowPlanner.Options(
        sampleRate: 16_000,
        maxWindowSeconds: CohereV2Provider.liveWindowSeconds
    )

    /// While the speaker talks, a window already closes at this length. Closing one makes a preview about 100 ms
    /// longer, and the preview a pause triggers is the one Stop most often waits for: closing early, mid-speech,
    /// leaves that preview nothing to close.
    nonisolated static let talkingWindowSeconds = 13.0

    nonisolated static let talkingWindowPlan = LongAudioWindowPlanner.Options(
        sampleRate: 16_000,
        maxWindowSeconds: CohereV2Provider.talkingWindowSeconds
    )

    /// A stretch decoded again during the recording still serves at Stop when its edges moved at most this much: the
    /// edges are word times, which shift a little when a window is decoded with more audio.
    nonisolated static let retryReuseToleranceSamples = 4800

    /// Previews check for skipped speech only in stretches that end this long before the audio does: a stretch still
    /// open at the end can change with the next words.
    nonisolated static let settledRetrySeconds = 1.0

    /// The decoder writes one token per call, which is most of the wait after Stop. The open window's last preview
    /// has its tokens, so the final only checks them in blocks and writes the new ending; when nothing was said after
    /// that preview, its text is the final and no pass runs at all. Closed windows are already decoded. With no
    /// preview of this recording, the library transcribes it in one go.
    nonisolated static func finalRoute(
        live: Live?,
        language: String,
        mode: CohereV2TranscriptMode = .verbatim,
        totalSamples: Int,
        nothingSaidAfterPreview: Bool = false
    ) -> FinalRoute {
        guard let live, live.language == language, live.mode == mode, live.sampleCount > 0,
              totalSamples >= live.sampleCount
        else {
            return .oneShot
        }
        guard let preview = live.openPreview, preview.startSample == live.openStart, !preview.tokens.isEmpty else {
            return live.closed.isEmpty ? .oneShot : .draftedWindow
        }
        return nothingSaidAfterPreview ? .lastPreview : .draftedWindow
    }

    /// The stretches of the recording, in samples, that the library decodes again in one round of its long-audio
    /// repair: two seconds or more with no word where the timing head of the window holding it still heard speech,
    /// at most one window long. The same test as `CohereV2AsrManager.transcribe`, with its defaults.
    nonisolated static func retrySpans(
        gaps: [TimedWordMerge.Gap],
        speechFrameCenters: [[Double]],
        windowSeconds: Double,
        sampleCount: Int,
        sampleRate: Double = 16_000,
        options: CohereV2AsrManager.Options = CohereV2AsrManager.Options()
    ) -> [Range<Int>] {
        gaps.compactMap { gap in
            guard speechFrameCenters.indices.contains(gap.window) else { return nil }
            let speechFrames = speechFrameCenters[gap.window].filter {
                $0 >= gap.start + options.retryEdgeSeconds && $0 <= gap.end - options.retryEdgeSeconds
            }
            guard speechFrames.count >= options.retrySpeechFrames else { return nil }
            var start = gap.start
            var end = gap.end
            if end - start > windowSeconds {
                let middle = (start + end) / 2
                start = middle - windowSeconds / 2
                end = middle + windowSeconds / 2
            }
            let first = max(0, Int((start * sampleRate).rounded()))
            let last = min(sampleCount, Int((end * sampleRate).rounded()))
            return last > first ? first..<last : nil
        }
    }

    /// A stretch decoded earlier whose edges lie within `retryReuseToleranceSamples` of `span`'s.
    nonisolated static func reusableRetry(
        for span: Range<Int>,
        in retries: [CohereV2WindowTranscript]
    ) -> CohereV2WindowTranscript? {
        retries.first {
            abs($0.startSample - span.lowerBound) <= Self.retryReuseToleranceSamples &&
                abs($0.endSample - span.upperBound) <= Self.retryReuseToleranceSamples
        }
    }

    nonisolated static func timedWindow(_ window: CohereV2WindowTranscript, sampleRate: Double) -> TimedWindow {
        TimedWindow(
            start: Double(window.startSample) / sampleRate,
            end: Double(window.endSample) / sampleRate,
            words: window.words
        )
    }

    /// - Parameter neuralEngineNotesDirectory: where the provider notes that the model is built for the Neural
    ///   Engine; nil for the app's caches.
    init(
        model: SettingsStore.SpeechModel,
        modelsDirectory: URL? = nil,
        neuralEngineNotesDirectory: URL? = nil,
        languageCode: String? = nil
    ) {
        let descriptor = model.cohereV2Descriptor ?? CohereV2SpeechModelCatalog.nano
        self.descriptor = descriptor
        self.name = descriptor.displayName
        self.modelsDirectoryOverride = modelsDirectory
        self.neuralEngineNotesDirectory = neuralEngineNotesDirectory
        self.languageCodeOverride = languageCode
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

        relay.report(.loading)
        let startedAt = Date()
        let computeUnits = try Self.computeUnits(
            modelDefaults: CohereV2ComputeUnits.defaults(for: CohereV2Manifest.load(from: directory))
        )
        let reportLoad: @Sendable (Double) -> Void = { fraction in
            relay.report(ModelPreparationProgress(phase: .loading, fractionCompleted: fraction))
        }
        let note = self.neuralEngineBuildNote(for: directory)
        // The first load on the Neural Engine builds the model for it, which takes about a minute. Until this Mac
        // has that build, dictation starts on the CPU and moves over when the build is done.
        let standInUnits = note.isWritten ? nil : Self.standInComputeUnits(for: computeUnits)
        var standIn: CohereV2AsrManager?
        if let standInUnits {
            do {
                standIn = try await Self.loadManager(from: directory, computeUnits: standInUnits, progress: reportLoad)
            } catch {
                if Task.isCancelled || error is CancellationError {
                    throw error
                }
                DebugLogger.shared.warning(
                    "CohereV2Provider: \(self.descriptor.modelID) did not load on the CPU (\(error.localizedDescription)); " +
                        "waiting for the Neural Engine instead",
                    source: "CohereV2Provider"
                )
            }
        }
        let manager: CohereV2AsrManager
        if let standIn {
            manager = standIn
        } else {
            manager = try await Self.loadManager(from: directory, computeUnits: computeUnits, progress: reportLoad)
            if standInUnits != nil {
                note.write()
            }
        }
        try Task.checkCancellation()

        self.manager = manager
        self.windowSampleCount = await manager.manifest?.windowSamples ?? 0
        self.forgetLive()
        self.isReady = true
        if standIn != nil {
            self.moveToNeuralEngine(from: directory, computeUnits: computeUnits, note: note)
        }
        DebugLogger.shared.info(
            "CohereV2Provider: ready for \(self.descriptor.modelID) in \(String(format: "%.2f", Date().timeIntervalSince(startedAt)))s" +
                (standIn != nil ? " on the CPU, building for the Neural Engine in the background" : ""),
            source: "CohereV2Provider"
        )
    }

    private nonisolated static func loadManager(
        from directory: URL,
        computeUnits: CohereV2ComputeUnits,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> CohereV2AsrManager {
        let manager = CohereV2AsrManager()
        try await manager.loadModels(from: directory, computeUnits: computeUnits, timing: true, progress: progress)
        return manager
    }

    /// Loads the model where it is meant to run, which builds it for the Neural Engine, and has dictation use that
    /// model from then on. A transcription under way finishes on the model it started with. The load starts only
    /// after the stand-in is loaded: Core ML builds one model at a time, and a load that starts during a build waits
    /// for it to end.
    private func moveToNeuralEngine(from directory: URL, computeUnits: CohereV2ComputeUnits, note: NeuralEngineBuildNote) {
        let modelID = self.descriptor.modelID
        let startedAt = Date()
        let load = Task.detached {
            let manager = try await Self.loadManager(from: directory, computeUnits: computeUnits)
            note.write()
            return manager
        }
        let adoption = Task { [weak self] in
            let result = await load.result
            guard let self, !Task.isCancelled else { return }
            let elapsed = String(format: "%.2f", Date().timeIntervalSince(startedAt))
            switch result {
            case let .success(manager):
                self.manager = manager
                DebugLogger.shared.info(
                    "CohereV2Provider: \(modelID) built for the Neural Engine in \(elapsed)s and now runs there",
                    source: "CohereV2Provider"
                )
            case let .failure(error):
                DebugLogger.shared.warning(
                    "CohereV2Provider: \(modelID) stays on the CPU, its Neural Engine load failed after \(elapsed)s: " +
                        error.localizedDescription,
                    source: "CohereV2Provider"
                )
            }
            self.neuralEngineLoad = nil
        }
        self.neuralEngineLoad = NeuralEngineLoad(load: load, adoption: adoption)
    }

    private func neuralEngineBuildNote(for directory: URL) -> NeuralEngineBuildNote {
        NeuralEngineBuildNote(
            modelDirectory: directory,
            revision: self.descriptor.archiveSHA256 ?? "",
            notesDirectory: self.neuralEngineNotesDirectory
        )
    }

    func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        try await self.transcribeFinal(samples)
    }

    func transcribeStreaming(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        let manager = try self.requireManager()
        let language = self.currentLanguageCode()
        let mode = self.currentTranscriptMode()
        // Another language or mode, or a shorter buffer, is a new recording.
        if let live = self.live,
           live.language != language || live.mode != mode
           || samples.count < max(live.sampleCount, live.sound.sampleCount)
        {
            self.forgetLive()
        }
        var live = self.live ?? Live(language: language, mode: mode)
        let startedAt = Date()

        do {
            live.sound.append(Array(samples[live.sound.sampleCount...]))
            let talking = !live.sound.endsInPause
            let closedBefore = live.closed.count
            let closedAny = try await self.closeWindows(
                &live,
                samples: samples,
                plan: talking ? Self.talkingWindowPlan : Self.liveWindowPlan,
                manager: manager
            )
            // Silent new audio changes nothing, so the last preview stands, as in the library's stream. The stretch
            // just before the last preview counts as unheard: only a preview made well into the quiet holds the soft
            // end of the last word, which is what lets Stop take it as the final.
            let silenceLevel = CohereV2AsrManager.Options().partialSilenceLevel
            let settledSamples = SpeechPauseDetector.settledFrames * SpeechPauseDetector.frameSamples
            let unheard = samples[max(0, live.sampleCount - settledSamples)...]
            var repairsDecoded = 0
            if closedAny || live.openPreview == nil || unheard.contains(where: { abs($0) >= silenceLevel }) {
                repairsDecoded = try await self.previewOpenWindow(&live, samples: samples, manager: manager)
            }
            self.live = live
            let elapsed = Date().timeIntervalSince(startedAt)
            if closedAny || repairsDecoded > 0 || elapsed > 0.2 {
                DebugLogger.shared.info(
                    "CohereV2Provider: preview took \(String(format: "%.2f", elapsed))s [audioSeconds=" +
                        "\(String(format: "%.2f", Double(samples.count) / 16_000)), talking=\(talking), " +
                        "windowsClosed=\(live.closed.count - closedBefore), repairs=\(repairsDecoded)]",
                    source: "CohereV2Provider"
                )
            }
        } catch {
            // A failed preview may have dropped audio. Drop the live state so Stop transcribes the whole recording.
            self.forgetLive()
            throw error
        }
        return ASRTranscriptionResult(text: self.lastStreamPartialText, confidence: self.lastStreamPartialText.isEmpty ? 0 : 1)
    }

    /// Decodes each window the audio so far closes under `plan`, once. The open window's last preview starts where
    /// the first of them does, so its tokens are that window's draft.
    private func closeWindows(
        _ live: inout Live,
        samples: [Float],
        plan: LongAudioWindowPlanner.Options = CohereV2Provider.liveWindowPlan,
        manager: CohereV2AsrManager
    ) async throws -> Bool {
        var closedAny = false
        while let next = LongAudioWindowPlanner.closedWindow(in: samples, from: live.openStart, options: plan) {
            let window = next.window
            let draft = live.openPreview?.startSample == window.startSample ? live.openPreview?.tokens ?? [] : []
            try await live.closed.append(manager.transcribeWindow(
                samples: Array(samples[window.startSample..<window.endSample]),
                startSample: window.startSample,
                language: live.language,
                mode: live.mode,
                draft: draft,
                timed: true
            ))
            live.openStart = next.nextStart
            live.openPreview = nil
            closedAny = true
        }
        return closedAny
    }

    /// Decodes the open window again, checking the last preview's tokens in blocks. Word times come along (a few
    /// milliseconds), so stretches where speech went without words are decoded again now, while the speaker talks,
    /// and Stop reuses them. The preview text joins the closed windows, the open one and those stretches. Returns how
    /// many stretches it decoded.
    private func previewOpenWindow(_ live: inout Live, samples: [Float], manager: CohereV2AsrManager) async throws -> Int {
        let open = try await manager.transcribeWindow(
            samples: Array(samples[live.openStart...]),
            startSample: live.openStart,
            language: live.language,
            mode: live.mode,
            draft: live.openPreview?.tokens ?? [],
            timed: true
        )
        live.openPreview = open
        live.sampleCount = samples.count
        let settledEnd = Double(samples.count) / 16_000 - Self.settledRetrySeconds
        let preview = try await self.repaired(
            &live,
            windows: live.closed + [open],
            samples: samples,
            until: settledEnd,
            manager: manager
        )
        self.lastStreamPartialText = preview.text
        return preview.decoded
    }

    func transcribeFinal(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        let manager = try self.requireManager()
        let language = self.currentLanguageCode()
        let mode = self.currentTranscriptMode()
        let startedAt = Date()
        let live = self.live
        self.forgetLive()
        let shortcutStart = self.stopShortcutStartSample
        self.stopShortcutStartSample = nil
        let talkingAtStop = self.speakerWasTalkingAtStop
        self.speakerWasTalkingAtStop = false
        var nothingSaidAfterPreview = false
        var previewNote = "preview=none"
        if let previewed = live?.sampleCount, previewed > 0, previewed <= samples.count {
            let detector = SpeechPauseDetector(samples: samples)
            // Someone still talking at Stop said more than any preview heard, whatever the loudness shows.
            let checkEnd = talkingAtStop
                ? nil
                : Self.speechCheckEnd(sampleCount: samples.count, shortcutStartSample: shortcutStart)
            if let checkEnd {
                nothingSaidAfterPreview = detector.nothingSaid(afterTranscriptOf: previewed, before: checkEnd)
            }
            previewNote = String(
                format: "previewAge=%.2fs, shortcutAt=%@, talkingAtStop=%@, speechLevel=%.4f, room=%.4f, loudAfterPreview=%@",
                Double(samples.count - previewed) / 16_000,
                shortcutStart.map { String(format: "-%.2fs", Double(samples.count - $0) / 16_000) } ?? "none",
                talkingAtStop ? "true" : "false",
                detector.speechLevel ?? -1,
                detector.backgroundLevel ?? -1,
                detector.loudRuns(afterTranscriptOf: previewed)
            )
        }
        var route = Self.finalRoute(
            live: live,
            language: language,
            mode: mode,
            totalSamples: samples.count,
            nothingSaidAfterPreview: nothingSaidAfterPreview
        )
        var final: (text: String, windows: Int, decoded: Int, reused: Int)?
        if route != .oneShot, var live {
            final = try await self.liveFinal(&live, route: &route, samples: samples, manager: manager)
        }
        if final == nil {
            route = .oneShot
            let text = try await manager.transcribe(audioSamples: samples, language: language, mode: mode).text
            final = (text, 0, 0, 0)
        }
        self.lastFinalRoute = route
        let finalText = final?.text ?? ""

        let elapsed = Date().timeIntervalSince(startedAt)
        let audioSeconds = Double(samples.count) / 16_000.0
        let rtf = audioSeconds > 0 ? elapsed / audioSeconds : 0
        DebugLogger.shared.info(
            "CohereV2Provider: final transcription finished in \(String(format: "%.2f", elapsed))s " +
                "[model=\(self.descriptor.modelID), lang=\(language), mode=\(mode.rawValue), route=\(route), " +
                "windows=\(final?.windows ?? 0), " +
                "repairs=\(final?.decoded ?? 0), repairsReused=\(final?.reused ?? 0), \(previewNote), " +
                "audioSeconds=\(String(format: "%.2f", audioSeconds)), rtf=\(String(format: "%.2fx", rtf)), chars=\(finalText.count)]",
            source: "CohereV2Provider"
        )
        return ASRTranscriptionResult(text: finalText, confidence: finalText.isEmpty ? 0 : 1)
    }

    /// The final from what live previews decoded: windows the last audio closes are decoded, then the open window is
    /// taken from its last preview or decoded again from that preview's tokens, and the stretches where speech went
    /// without words are repaired, reusing those decoded during the recording. Returns nil when the library has to
    /// transcribe the recording itself: the decoder ran out of room or a decode failed.
    private func liveFinal(
        _ live: inout Live, route: inout FinalRoute, samples: [Float], manager: CohereV2AsrManager
    ) async throws -> (text: String, windows: Int, decoded: Int, reused: Int)? {
        do {
            if try await self.closeWindows(&live, samples: samples, manager: manager) {
                route = .draftedWindow
            }
            let open: CohereV2WindowTranscript
            if route == .lastPreview, let preview = live.openPreview {
                open = preview
            } else {
                route = .draftedWindow
                open = try await manager.transcribeWindow(
                    samples: Array(samples[live.openStart...]),
                    startSample: live.openStart,
                    language: live.language,
                    mode: live.mode,
                    draft: live.openPreview?.tokens ?? [],
                    timed: true
                )
                guard !open.capped else { return nil }
            }
            let windows = live.closed + [open]
            let repaired = try await self.repaired(&live, windows: windows, samples: samples, until: .infinity, manager: manager)
            return (repaired.text, windows.count, repaired.decoded, repaired.reused)
        } catch {
            if Task.isCancelled || error is CancellationError {
                throw error
            }
            DebugLogger.shared.warning(
                "CohereV2Provider: final from live previews failed (\(error.localizedDescription)); transcribing in one go",
                source: "CohereV2Provider"
            )
            return nil
        }
    }

    /// The library's long-audio repair over windows already decoded: the stretches where speech went without words
    /// are decoded again on their own, for up to `retryRounds` rounds, and their words merged in by time. The same
    /// steps as `CohereV2AsrManager.transcribe`, without decoding the windows a second time, and reusing stretches the
    /// recording already decoded. Only stretches ending by `limit` seconds are checked.
    private func repaired(
        _ live: inout Live,
        windows: [CohereV2WindowTranscript],
        samples: [Float],
        until limit: Double,
        manager: CohereV2AsrManager
    ) async throws -> (text: String, decoded: Int, reused: Int) {
        let options = CohereV2AsrManager.Options()
        let sampleRate = 16_000.0
        let timed = windows.map { Self.timedWindow($0, sampleRate: sampleRate) }
        var retries: [CohereV2WindowTranscript] = []
        var tried = Set<[Double]>()
        var decoded = 0
        var reused = 0
        var merged = TimedWordMerge.merge(timed, options: options.merge)
        for _ in 0..<options.retryRounds {
            let gaps = TimedWordMerge.gaps(in: merged, windows: timed, options: options.merge)
                .filter { !tried.contains([$0.start, $0.end]) && $0.end <= limit }
            gaps.forEach { tried.insert([$0.start, $0.end]) }
            let spans = Self.retrySpans(
                gaps: gaps,
                speechFrameCenters: windows.map(\.speechFrameCenters),
                windowSeconds: Double(self.windowSampleCount) / sampleRate,
                sampleCount: samples.count,
                sampleRate: sampleRate,
                options: options
            )
            for span in spans {
                if let earlier = Self.reusableRetry(for: span, in: live.retries) {
                    reused += 1
                    let alreadyIn = retries.contains {
                        $0.startSample == earlier.startSample && $0.endSample == earlier.endSample
                    }
                    if !alreadyIn {
                        retries.append(earlier)
                    }
                    continue
                }
                let retry = try await manager.transcribeWindow(
                    samples: Array(samples[span]),
                    startSample: span.lowerBound,
                    language: live.language,
                    mode: live.mode
                )
                decoded += 1
                retries.append(retry)
                live.retries.append(retry)
            }
            retries.sort { $0.startSample < $1.startSample }
            merged = TimedWordMerge.merge(
                timed,
                retries: retries.map { Self.timedWindow($0, sampleRate: sampleRate) },
                options: options.merge
            )
        }
        let text = windows.count == 1 && retries.isEmpty ? windows[0].text : merged.text
        return (text, decoded, reused)
    }

    func transcribeDictionaryTraining(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        let manager = try self.requireManager()
        self.forgetLive()
        let language = self.currentLanguageCode()
        let transcription = try await manager.transcribe(audioSamples: samples, language: language)
        return ASRTranscriptionResult(text: transcription.text, confidence: transcription.text.isEmpty ? 0 : 1)
    }

    func transcribeWithWordTimings(_ samples: [Float]) async throws -> (result: ASRTranscriptionResult, words: [ASRWordTiming]) {
        let manager = try self.requireManager()
        self.forgetLive()
        let language = self.currentLanguageCode()
        let transcription = try await manager.transcribe(audioSamples: samples, language: language)
        let result = ASRTranscriptionResult(text: transcription.text, confidence: transcription.text.isEmpty ? 0 : 1)
        let words = transcription.words.map { ASRWordTiming(text: $0.text, start: $0.start, end: $0.end) }
        return (result, words)
    }

    func transcribeFile(at fileURL: URL) async throws -> ASRTranscriptionResult {
        let manager = try self.requireManager()
        self.forgetLive()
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
        self.forgetLive()
    }

    func modelsExistOnDisk() -> Bool {
        guard let directory = self.modelDirectory() else { return false }
        return self.descriptor.artifactsAreComplete(at: directory)
    }

    func clearCache() async throws {
        self.isReady = false
        self.forgetLive()
        // A Neural Engine build still reading the model's files ends before they are deleted.
        if let neuralEngineLoad = self.neuralEngineLoad {
            self.neuralEngineLoad = nil
            await neuralEngineLoad.stop()
        }
        if let manager = self.manager {
            await manager.unload()
        }
        self.manager = nil
        guard let directory = self.modelDirectory() else { return }
        self.neuralEngineBuildNote(for: directory).remove()
        try await Task.detached(priority: .userInitiated) {
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
        }.value
    }

    /// Clears what this provider remembers of the recording in progress.
    private func forgetLive() {
        self.live = nil
        self.lastStreamPartialText = ""
    }

    private func currentLanguageCode() -> String {
        self.languageCodeOverride ?? SettingsStore.shared.selectedCohereLanguage.rawValue
    }

    /// Remove Filler Words has the model leave out fillers and repeated words itself; the word list still runs after.
    private func currentTranscriptMode() -> CohereV2TranscriptMode {
        SettingsStore.shared.removeFillerWordsEnabled ? .clean : .verbatim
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
        languageCode: String? = nil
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
