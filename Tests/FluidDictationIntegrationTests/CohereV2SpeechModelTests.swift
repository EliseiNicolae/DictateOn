import CoreML
import FluidAudio
@testable import FluidVoice_Debug
import Foundation
import XCTest

@MainActor
final class CohereV2SpeechModelTests: XCTestCase {
    func testNanoArchiveIsPinnedAndFitsTheDownloader() throws {
        let model = CohereV2SpeechModelCatalog.nano
        let url = try XCTUnwrap(model.archiveURL)
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, SpeechModelFeed.host)
        XCTAssertEqual(url.path, "/cohere/v2/\(model.folderName).tar")
        XCTAssertEqual(model.expectedDownloadBytes, 402_995_200)
        XCTAssertLessThanOrEqual(model.expectedDownloadBytes, CohereV2SpeechModelCatalog.maximumArchiveBytes)
        XCTAssertNotNil(model.archiveSHA256?.range(of: "^[0-9a-f]{64}$", options: .regularExpression))
        XCTAssertTrue(model.hasPinnedArchive)
        XCTAssertEqual(CohereV2SpeechModelCatalog.descriptors, [model])
    }

    func testNanoSettingsMetadataStaysSeparateFromCohereV1() throws {
        let nano = SettingsStore.SpeechModel.cohereV2Nano
        let v1 = SettingsStore.SpeechModel.cohereTranscribeSixBit

        XCTAssertEqual(nano.rawValue, "cohere-v2-nano")
        XCTAssertEqual(nano.displayName, "Cohere Transcribe 2 Nano")
        XCTAssertEqual(nano.humanReadableName, "Cohere Transcribe 2 Nano")
        XCTAssertEqual(nano.provider, .cohere)
        XCTAssertEqual(nano.brandName, "Cohere")
        XCTAssertEqual(nano.expectedDownloadBytes, 402_995_200)
        XCTAssertEqual(nano.requiredMemoryGB, 4.0)
        XCTAssertTrue(nano.requiresAppleSilicon)
        XCTAssertTrue(nano.requiresMacOS15)
        XCTAssertTrue(nano.appleSiliconOptimized)
        XCTAssertFalse(nano.isWhisperModel)
        XCTAssertNil(nano.whisperModelFile)
        XCTAssertTrue(nano.supportsStreaming)
        XCTAssertEqual(nano.streamingPreviewIntervalSeconds, 0.8)
        XCTAssertEqual(nano.minimumStreamingPreviewSeconds, 0.8)
        XCTAssertFalse(nano.requiresExternalArtifacts)
        XCTAssertTrue(v1.requiresExternalArtifacts)
        XCTAssertFalse(v1.isCohereV2Model)
        XCTAssertTrue(nano.isCohereV2Model)
        XCTAssertEqual(try JSONDecoder().decode(SettingsStore.SpeechModel.self, from: JSONEncoder().encode(nano)), nano)
    }

    func testNanoIsOfferedForEnglishOnly() {
        let nano = SettingsStore.SpeechModel.cohereV2Nano
        XCTAssertEqual(CohereV2SpeechModelCatalog.languageCode, "en")
        XCTAssertEqual(nano.languageSupport, "English Only")
        XCTAssertEqual(nano.supportedLanguageCodes, "EN")
        XCTAssertEqual(VoiceEngineLanguageCatalog.allLanguages(availableModels: [nano]).map(\.id), ["en"])
    }

    func testDashboardReadsEnglishForNanoWithoutTouchingCohereV1Language() {
        let settings = SettingsStore.shared
        let previousModel = settings.selectedSpeechModel
        let previousV1 = settings.selectedCohereLanguage
        defer {
            settings.selectedSpeechModel = previousModel
            settings.selectedCohereLanguage = previousV1
        }

        settings.selectedCohereLanguage = .french
        settings.selectedSpeechModel = .cohereV2Nano
        XCTAssertEqual(DashboardModelRecommendationPolicy.speechLanguage(settings: settings), "en")
        XCTAssertEqual(settings.selectedCohereLanguage, .french)
    }

    func testArtifactValidationChecksManifestSizeAndRequiredFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CohereV2Fixture-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let nano = CohereV2SpeechModelCatalog.nano
        let nanoDir = nano.cacheDirectory(in: root)
        XCTAssertFalse(nano.artifactsAreComplete(at: nanoDir))

        let largeDir = root.appendingPathComponent("cohere-asr-v2-2b-coreml", isDirectory: true)
        try self.installCohereV2Fixture(size: "2b", at: largeDir)
        XCTAssertFalse(nano.artifactsAreComplete(at: largeDir), "2B folder must never validate as Nano")

        try self.installCohereV2Fixture(size: "nano", at: nanoDir)
        XCTAssertTrue(nano.artifactsAreComplete(at: nanoDir))

        try FileManager.default.removeItem(at: nanoDir.appendingPathComponent("CohereEncoder.mlmodelc/weights/weight.bin"))
        XCTAssertFalse(nano.artifactsAreComplete(at: nanoDir))
    }

    func testInstallationSnapshotDetectsNanoOnlyWhenItsFolderIsComplete() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CohereV2Snapshot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let nano = CohereV2SpeechModelCatalog.nano
        let probes: [SpeechModelInstallationSnapshot.Probe] = [.init(modelID: nano.modelID, kind: .cohereV2(nano))]

        let before = try await SpeechModelInstallationSnapshot.scan(probes, cachesDirectory: root, modelsDirectory: root)
        XCTAssertEqual(before, [])

        try self.installCohereV2Fixture(size: "nano", at: nano.cacheDirectory(in: root))
        let after = try await SpeechModelInstallationSnapshot.scan(probes, cachesDirectory: root, modelsDirectory: root)
        XCTAssertEqual(after, [nano.modelID])
    }

    #if arch(arm64)
    func testDecoderRunsOnTheCPUAndTheRestStaysWhereTheModelAsks() {
        let modelDefaults = CohereV2ComputeUnits(encoder: .cpuAndNeuralEngine, timingHeads: .cpuOnly, decoder: .cpuAndNeuralEngine)
        let units = CohereV2Provider.computeUnits(modelDefaults: modelDefaults)
        XCTAssertEqual(units.encoder, .cpuAndNeuralEngine)
        XCTAssertEqual(units.timingHeads, .cpuOnly)
        XCTAssertEqual(units.decoder, .cpuOnly)
    }

    func testStopReusesWhatLivePreviewsAlreadyDecoded() {
        let window = 560_000
        func route(_ live: CohereV2Provider.Live, total: Int = 48_000) -> CohereV2Provider.FinalRoute {
            CohereV2Provider.finalRoute(live: live, language: "en", totalSamples: total, windowSamples: window)
        }
        // No preview ran: the whole recording in one go.
        XCTAssertEqual(route(.idle), .oneShot)

        // The recording fits one window: the last preview's tokens are the draft for the final.
        XCTAssertEqual(route(.window(language: "en", sampleCount: 32_000, tokens: [5, 6])), .draftedWindow)
        XCTAssertEqual(route(.window(language: "en", sampleCount: 32_000, tokens: [5, 6]), total: window), .draftedWindow)
        func settledRoute(_ live: CohereV2Provider.Live, total: Int = 48_000) -> CohereV2Provider.FinalRoute {
            CohereV2Provider.finalRoute(
                live: live,
                language: "en",
                totalSamples: total,
                windowSamples: window,
                nothingSaidAfterPreview: true
            )
        }
        // Nothing was said after that preview: its text is the final. The other states never take that route.
        XCTAssertEqual(settledRoute(.window(language: "en", sampleCount: 32_000, tokens: [5, 6])), .lastPreview)
        XCTAssertEqual(settledRoute(.window(language: "en", sampleCount: 32_000, tokens: [])), .oneShot)
        XCTAssertEqual(settledRoute(.window(language: "en", sampleCount: 32_000, tokens: [5, 6]), total: window + 1), .oneShot)
        XCTAssertEqual(settledRoute(.idle), .oneShot)
        XCTAssertEqual(
            settledRoute(.stream(language: "en", sampleCount: window + 16_000, committedWindows: 1), total: window + 160_000),
            .finishStream
        )
        // Nothing to draft from, another language, more audio previewed than recorded, or past one window.
        XCTAssertEqual(route(.window(language: "en", sampleCount: 32_000, tokens: [])), .oneShot)
        XCTAssertEqual(route(.window(language: "fr", sampleCount: 32_000, tokens: [5, 6])), .oneShot)
        XCTAssertEqual(route(.window(language: "en", sampleCount: 64_000, tokens: [5, 6])), .oneShot)
        XCTAssertEqual(route(.window(language: "en", sampleCount: 32_000, tokens: [5, 6]), total: window + 1), .oneShot)

        // Past one window the stream is finished only when it holds decoded windows the final can reuse.
        let long = window + 160_000
        XCTAssertEqual(route(.stream(language: "en", sampleCount: window + 16_000, committedWindows: 1), total: long), .finishStream)
        XCTAssertEqual(route(.stream(language: "en", sampleCount: window + 16_000, committedWindows: 0), total: long), .oneShot)
        XCTAssertEqual(route(.stream(language: "fr", sampleCount: window + 16_000, committedWindows: 2), total: long), .oneShot)
        XCTAssertEqual(route(.stream(language: "en", sampleCount: long + 16_000, committedWindows: 2), total: long), .oneShot)
    }

    func testStopLeavesOutTheSoundOfItsShortcut() {
        let click = SpeechPauseDetector.keyClickFrames * SpeechPauseDetector.frameSamples
        // No key held: only the last key's click is left out.
        XCTAssertEqual(CohereV2Provider.speechCheckEnd(sampleCount: 64_000, shortcutStartSample: nil), 64_000 - click)
        // A modifier held from 0.25 s before Stop: everything from then is the shortcut.
        XCTAssertEqual(CohereV2Provider.speechCheckEnd(sampleCount: 64_000, shortcutStartSample: 60_000), 60_000)
        // Pressed together with the key: still the click at least.
        XCTAssertEqual(CohereV2Provider.speechCheckEnd(sampleCount: 64_000, shortcutStartSample: 63_900), 64_000 - click)
        // Held for longer than a shortcut takes: the end of the recording is not trusted.
        XCTAssertNil(CohereV2Provider.speechCheckEnd(sampleCount: 64_000, shortcutStartSample: 50_000))
    }

    func testRepairDecodesOnlyTheStretchesWhereSpeechWentWithoutWords() {
        let gaps = [
            TimedWordMerge.Gap(start: 1, end: 4, window: 0),
            TimedWordMerge.Gap(start: 6, end: 9, window: 0),
            TimedWordMerge.Gap(start: 10, end: 60, window: 0),
        ]
        // Speech heard in the first and third stretches only, away from their edges.
        let speech = [2.0, 2.08, 2.16, 2.24, 6.1, 30.0, 30.08, 30.16, 30.24]
        let spans = CohereV2Provider.retrySpans(
            gaps: gaps,
            speechFrameCenters: speech,
            windowSeconds: 35,
            sampleCount: 960_000
        )
        // The second stretch has one frame, at its edge. The third is cut to one window around its middle.
        XCTAssertEqual(spans, [16_000..<64_000, 280_000..<840_000])
    }

    func testDraftedFinalGivesWayWhenTheWindowHoldsSpeechWithoutWords() throws {
        let words = [("hello", 0.2, 0.6), ("world", 9.0, 9.5)]
        func skipped(words: [(String, Double, Double)] = words, speechFrames: [Double]) throws -> Bool {
            let window = try Self.windowTranscript(seconds: 10, words: words, speechFrames: speechFrames)
            return CohereV2Provider.heardSpeechWithoutWords(in: window, sampleRate: 16_000)
        }
        // Speech in the middle of a long stretch with no words: the library decodes that stretch again.
        XCTAssertTrue(try skipped(speechFrames: [4.0, 4.08, 4.16, 4.24, 4.32]))
        // Too little speech there, speech only next to the words around it, or speech only where words are.
        XCTAssertFalse(try skipped(speechFrames: [4.0, 4.08, 4.16]))
        XCTAssertFalse(try skipped(speechFrames: [0.7, 0.75, 0.8, 8.8, 8.9]))
        XCTAssertFalse(try skipped(speechFrames: [0.3, 0.4, 0.5, 9.1, 9.2, 9.3]))
        // Words all along the window leave no stretch to check.
        let dense = (0..<10).map { ("word", Double($0) + 0.1, Double($0) + 0.9) }
        XCTAssertFalse(try skipped(words: dense, speechFrames: (0..<100).map { Double($0) / 10 }))
        // Speech and no word at all.
        XCTAssertTrue(try skipped(words: [], speechFrames: [3.0, 3.08, 3.16, 3.24]))
        XCTAssertFalse(try skipped(words: [], speechFrames: []))
    }

    private static func windowTranscript(
        seconds: Double, words: [(String, Double, Double)], speechFrames: [Double]
    ) throws -> CohereV2WindowTranscript {
        let json: [String: Any] = [
            "startSample": 0,
            "endSample": Int(seconds * 16_000),
            "tokens": [1],
            "text": words.map(\.0).joined(separator: " "),
            "capped": false,
            "words": words.map { ["text": $0.0, "start": $0.1, "end": $0.2, "space": true] as [String: Any] },
            "wordTimes": words.map { ["text": $0.0, "start": $0.1, "end": $0.2] as [String: Any] },
            "speechFrameCenters": speechFrames,
            "timings": [
                "features": 0, "encoder": 0, "timingHeads": 0, "crossKV": 0, "decoder": 0, "decoderSteps": 0, "alignment": 0,
            ],
        ]
        return try JSONDecoder().decode(CohereV2WindowTranscript.self, from: JSONSerialization.data(withJSONObject: json))
    }
    #endif

    /// Downloads the real model (about 400 MB), so it only runs when asked:
    /// `TEST_RUNNER_FLUIDVOICE_COHERE_V2_MODELS_DIR=<folder> xcodebuild test ...`. The folder is reused between runs.
    /// `FLUIDVOICE_COHERE_V2_EXTRA_AUDIO` may name one more English recording to transcribe as a file.
    func testNanoEndToEnd_downloadsLoadsAndTranscribesEnglish() async throws {
        #if arch(arm64)
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["FLUIDVOICE_COHERE_V2_MODELS_DIR"], !path.isEmpty else {
            throw XCTSkip("Set FLUIDVOICE_COHERE_V2_MODELS_DIR to a folder for the Cohere Transcribe 2 Nano download")
        }
        let modelsDirectory = URL(fileURLWithPath: path, isDirectory: true)
        let provider = CohereV2Provider(model: .cohereV2Nano, modelsDirectory: modelsDirectory)

        try await provider.prepare()
        XCTAssertTrue(provider.isReady)
        XCTAssertTrue(provider.modelsExistOnDisk())

        // Stop without a live preview: the whole recording in one go.
        let samples = try AudioFixtureLoader.load16kMonoFloatSamples(named: "dictation_fixture", ext: "wav")
        let oneShot = try await provider.transcribeFinal(samples).text
        print("CohereV2 E2E one-shot: \(oneShot)")
        let words = Self.normalize(oneShot)
        XCTAssertTrue(words.contains("hello"), "Expected 'hello'. Got: \(oneShot)")
        XCTAssertTrue(words.contains("fluid"), "Expected 'fluid'. Got: \(oneShot)")
        XCTAssertTrue(words.contains("voice"), "Expected 'voice'. Got: \(oneShot)")

        XCTAssertEqual(provider.lastFinalRoute, .oneShot)

        // Dictation with a live preview: audio arrives in pieces, and Stop comes with more audio than the last
        // preview read. The final starts from that preview's tokens and must write the same words.
        var end = 0
        while end + 6400 < samples.count {
            end += 6400
            _ = try await provider.transcribeStreaming(Array(samples[..<end]))
        }
        let streamed = try await provider.transcribeFinal(samples).text
        print("CohereV2 E2E streamed: \(streamed)")
        XCTAssertEqual(Self.normalize(streamed), words)
        XCTAssertEqual(provider.lastFinalRoute, .draftedWindow)

        // The speaker finished and waited before Stop: a preview made well into the quiet holds everything said,
        // so Stop takes its text without another pass.
        let waited = samples + [Float](repeating: 0, count: 16_000)
        end = 0
        while end + 6400 <= samples.count + 8000 {
            end += 6400
            _ = try await provider.transcribeStreaming(Array(waited[..<end]))
        }
        let pasted = try await provider.transcribeFinal(waited).text
        print("CohereV2 E2E last preview: \(pasted)")
        XCTAssertEqual(provider.lastFinalRoute, .lastPreview)
        XCTAssertEqual(Self.normalize(pasted), words)

        // A recording longer than the model's 35 s window: the stream decodes whole windows while audio arrives,
        // and Stop finishes that stream. The text must be the one the whole recording gives in one go.
        let long = Array((0..<40).map { _ in samples }.joined())
        let longOneShot = try await provider.transcribeFinal(long).text
        XCTAssertEqual(provider.lastFinalRoute, .oneShot)
        end = 0
        while end + 32_000 < long.count {
            end += 32_000
            _ = try await provider.transcribeStreaming(Array(long[..<end]))
        }
        let longStreamed = try await provider.transcribeFinal(long).text
        print("CohereV2 E2E long streamed: \(longStreamed)")
        XCTAssertEqual(provider.lastFinalRoute, .finishStream)
        XCTAssertFalse(longOneShot.isEmpty)
        XCTAssertEqual(longStreamed, longOneShot)

        if let extra = environment["FLUIDVOICE_COHERE_V2_EXTRA_AUDIO"], !extra.isEmpty {
            let url = URL(fileURLWithPath: extra)
            let text = try await provider.transcribeFile(at: url).text
            print("CohereV2 E2E file: \(text)")
            XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            // The same recording dictated: a preview each 0.8 s, Stop half a second after the last one. Whether Stop
            // drafts a final or takes the last preview depends on how the recording ends; the words may not.
            let recording = try AudioConverter().resampleAudioFile(url)
            if recording.count <= 560_000 {
                end = 0
                while end + 12_800 + 8000 <= recording.count {
                    end += 12_800
                    _ = try await provider.transcribeStreaming(Array(recording[..<end]))
                }
                let dictated = try await provider.transcribeFinal(recording).text
                print("CohereV2 E2E file dictated: \(dictated)")
                XCTAssertTrue([.draftedWindow, .lastPreview].contains(provider.lastFinalRoute))
                XCTAssertEqual(Self.normalize(dictated), Self.normalize(text))
            }
        }
        #else
        throw XCTSkip("Cohere Transcribe 2 Nano needs Apple Silicon")
        #endif
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func installCohereV2Fixture(size: String, at directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let manifest: [String: Any] = [
            "size": size,
            "files": [
                "encoder": ["file": "CohereEncoder.mlmodelc"],
                "timing_heads": ["file": "CohereTimingHeads.mlmodelc"],
                "cross_kv": ["file": "CohereCrossKV.mlmodelc"],
                "decoder_step": ["file": "CohereDecoderStep.mlmodelc"],
            ],
            "mel": ["filters": "mel_filters.bin"],
            "timing": ["ctc_vocab": "ctc_vocab.json"],
            "tokenizer": "tokenizer.json",
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: directory.appendingPathComponent("cohere_v2.json"))
        for file in ["mel_filters.bin", "ctc_vocab.json", "tokenizer.json", "tokenizer_config.json"] {
            try Data("fixture".utf8).write(to: directory.appendingPathComponent(file))
        }
        for model in ["CohereEncoder.mlmodelc", "CohereTimingHeads.mlmodelc", "CohereCrossKV.mlmodelc", "CohereDecoderStep.mlmodelc"] {
            let folder = directory.appendingPathComponent(model, isDirectory: true)
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("weights", isDirectory: true), withIntermediateDirectories: true)
            for part in ["coremldata.bin", "metadata.json", "weights/weight.bin"] {
                try Data([1]).write(to: folder.appendingPathComponent(part))
            }
        }
    }
}
