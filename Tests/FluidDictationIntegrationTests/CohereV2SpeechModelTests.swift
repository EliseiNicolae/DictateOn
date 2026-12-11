import CoreML
@testable import Roger_That_Debug
import FluidAudio
import Foundation
import XCTest

@MainActor
final class CohereV2SpeechModelTests: XCTestCase {
    func testNanoArchiveIsPinnedAndFitsTheDownloader() throws {
        let model = CohereV2SpeechModelCatalog.nano
        let url = try XCTUnwrap(model.archiveURL)
        XCTAssertEqual(url.absoluteString, "https://github.com/EliseiNicolae/RogerThat/releases/download/models-v1/\(model.folderName).tar")
        XCTAssertTrue(SpeechModelDownloadSource.isArchiveURL(url))
        XCTAssertEqual(model.expectedDownloadBytes, 402_995_200)
        XCTAssertLessThanOrEqual(model.expectedDownloadBytes, CohereV2SpeechModelCatalog.maximumArchiveBytes)
        XCTAssertNotNil(model.archiveSHA256?.range(of: "^[0-9a-f]{64}$", options: .regularExpression))
        XCTAssertTrue(model.hasPinnedArchive)
        XCTAssertEqual(CohereV2SpeechModelCatalog.descriptors, [model])
    }

    func testNanoSettingsMetadata() throws {
        let nano = SettingsStore.SpeechModel.cohereV2Nano

        XCTAssertEqual(nano.rawValue, "cohere-v2-nano")
        XCTAssertEqual(nano.displayName, "Cohere Transcribe 2 Nano")
        XCTAssertEqual(nano.humanReadableName, "Cohere Transcribe 2 Nano")
        XCTAssertEqual(nano.provider, .cohere)
        XCTAssertEqual(nano.brandName, "Cohere")
        XCTAssertEqual(nano.expectedDownloadBytes, 402_995_200)
        XCTAssertEqual(nano.requiredMemoryGB, 4.0)
        XCTAssertTrue(nano.requiresAppleSilicon)
        XCTAssertFalse(nano.supportsCustomVocabulary)
        XCTAssertFalse(nano.supportsPronunciationMatching)
        XCTAssertEqual(nano.streamingPreviewIntervalSeconds, 0.8)
        XCTAssertEqual(nano.minimumStreamingPreviewSeconds, 0.8)
        XCTAssertTrue(nano.isCohereV2Model)
        XCTAssertFalse(SettingsStore.SpeechModel.parakeetTDT.isCohereV2Model)
        XCTAssertEqual(try JSONDecoder().decode(SettingsStore.SpeechModel.self, from: JSONEncoder().encode(nano)), nano)
    }

    func testNanoTranscribesThePickedLanguage() {
        let nano = SettingsStore.SpeechModel.cohereV2Nano
        XCTAssertEqual(nano.languageSupport, "14 Languages")
        XCTAssertEqual(nano.supportedLanguageCodes, "AR, DE, EL, EN, ES, FR, IT, JA, KO, NL, PL, PT, VI, ZH")
        XCTAssertEqual(SettingsStore.CohereLanguage.allCases.count, 14)
        // Every language it transcribes routes to it, and picking one sets that language.
        XCTAssertEqual(
            Set(VoiceEngineLanguageCatalog.allLanguages(availableModels: [nano]).map(\.id)),
            Set(SettingsStore.CohereLanguage.allCases.map(\.rawValue))
        )
        XCTAssertEqual(VoiceEngineLanguageCatalog.routes(forLanguageID: "en", availableModels: [nano]).map(\.binding), [.cohere(.english)])
        XCTAssertEqual(VoiceEngineLanguageCatalog.routes(forLanguageID: "ja", availableModels: [nano]).map(\.binding), [.cohere(.japanese)])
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

        let before = try await SpeechModelInstallationSnapshot.scan(probes, modelsDirectory: root)
        XCTAssertEqual(before, [])

        try self.installCohereV2Fixture(size: "nano", at: nano.cacheDirectory(in: root))
        let after = try await SpeechModelInstallationSnapshot.scan(probes, modelsDirectory: root)
        XCTAssertEqual(after, [nano.modelID])
    }

    func testNeuralEngineBuildNoteCountsOnlyForTheModelFilesItWasWrittenFor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CohereV2Notes-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let notes = root.appendingPathComponent("notes", isDirectory: true)
        let model = root.appendingPathComponent("model", isDirectory: true)
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        func note(_ directory: URL, revision: String = "a") -> NeuralEngineBuildNote {
            NeuralEngineBuildNote(modelDirectory: directory, revision: revision, notesDirectory: notes)
        }

        XCTAssertFalse(note(model).isWritten)
        note(model).write()
        XCTAssertTrue(note(model).isWritten)

        // Other files, or the same ones somewhere else, are not what was built.
        XCTAssertFalse(note(model, revision: "b").isWritten)
        let elsewhere = root.appendingPathComponent("elsewhere/model", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        XCTAssertFalse(note(elsewhere).isWritten)
        note(elsewhere).write()
        XCTAssertTrue(note(elsewhere).isWritten)
        XCTAssertTrue(note(model).isWritten)

        note(elsewhere).remove()
        XCTAssertFalse(note(elsewhere).isWritten)
        XCTAssertTrue(note(model).isWritten)

        // Installed again, the folder holds new files.
        try FileManager.default.removeItem(at: model)
        try await Task.sleep(for: .milliseconds(20))
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        XCTAssertFalse(note(model).isWritten)
    }

    #if arch(arm64)
    func testDecoderRunsOnTheCPUAndTheRestStaysWhereTheModelAsks() {
        let modelDefaults = CohereV2ComputeUnits(encoder: .cpuAndNeuralEngine, timingHeads: .cpuOnly, decoder: .cpuAndNeuralEngine)
        let units = CohereV2Provider.computeUnits(modelDefaults: modelDefaults)
        XCTAssertEqual(units.encoder, .cpuAndNeuralEngine)
        XCTAssertEqual(units.timingHeads, .cpuOnly)
        XCTAssertEqual(units.decoder, .cpuOnly)
    }

    func testTheCPUStandsInOnlyForPartsTheNeuralEngineRuns() throws {
        let units = CohereV2ComputeUnits(encoder: .cpuAndNeuralEngine, timingHeads: .cpuAndGPU, decoder: .all)
        let standIn = try XCTUnwrap(CohereV2Provider.standInComputeUnits(for: units))
        XCTAssertEqual(standIn.encoder, .cpuOnly)
        XCTAssertEqual(standIn.timingHeads, .cpuAndGPU)
        XCTAssertEqual(standIn.decoder, .cpuOnly)

        // Nothing is built for the Neural Engine, so there is nothing to stand in for.
        XCTAssertNil(CohereV2Provider.standInComputeUnits(for: CohereV2ComputeUnits.gpu))
        XCTAssertNil(CohereV2Provider.standInComputeUnits(for: CohereV2ComputeUnits(uniform: .cpuOnly)))
    }

    func testStopReusesWhatLivePreviewsAlreadyDecoded() throws {
        func live(
            language: String = "en",
            sampleCount: Int = 32_000,
            closed: Int = 0,
            openStart: Int = 0,
            preview: CohereV2WindowTranscript?
        ) throws -> CohereV2Provider.Live {
            var live = CohereV2Provider.Live(language: language)
            live.sampleCount = sampleCount
            live.closed = try (0..<closed).map { _ in try Self.windowTranscript(seconds: 15, words: [], speechFrames: []) }
            live.openStart = openStart
            live.openPreview = preview
            return live
        }
        func route(_ live: CohereV2Provider.Live?, total: Int = 48_000, settled: Bool = false) -> CohereV2Provider.FinalRoute {
            CohereV2Provider.finalRoute(live: live, language: "en", totalSamples: total, nothingSaidAfterPreview: settled)
        }
        let preview = try Self.windowTranscript(seconds: 2, words: [], speechFrames: [], tokens: [5, 6])
        let silentPreview = try Self.windowTranscript(seconds: 2, words: [], speechFrames: [], tokens: [])

        // No preview ran: the whole recording in one go.
        XCTAssertEqual(route(nil), .oneShot)
        // The open window's last preview is the draft for the final; with nothing said after it, it is the final.
        XCTAssertEqual(try route(live(preview: preview)), .draftedWindow)
        XCTAssertEqual(try route(live(preview: preview), settled: true), .lastPreview)
        // However long the recording: closed windows are already decoded.
        XCTAssertEqual(try route(live(sampleCount: 600_000, closed: 3, preview: preview), total: 620_000), .draftedWindow)
        // A preview that heard nothing leaves nothing to draft from; closed windows are still worth reusing.
        XCTAssertEqual(try route(live(preview: silentPreview), settled: true), .oneShot)
        XCTAssertEqual(
            try route(live(sampleCount: 300_000, closed: 1, openStart: 200_000, preview: nil), total: 320_000),
            .draftedWindow
        )
        // Another language, more audio previewed than recorded, or a preview of another window start.
        XCTAssertEqual(try route(live(language: "fr", preview: preview)), .oneShot)
        XCTAssertEqual(try route(live(sampleCount: 64_000, preview: preview)), .oneShot)
        XCTAssertEqual(try route(live(openStart: 16_000, preview: preview), settled: true), .oneShot)
    }

    func testLiveWindowsStayOnTheEncodersFifteenSecondShape() {
        // Speech-loud tone with a short quiet stretch every 3 s.
        let samples: [Float] = (0..<(50 * 16_000)).map { (index: Int) -> Float in
            let level: Float = index % 48_000 < 4000 ? 0.001 : 0.3
            return level * Float(sin(Double(index) / 7))
        }
        for (plan, longest) in [
            (CohereV2Provider.liveWindowPlan, 15 * 16_000),
            (CohereV2Provider.talkingWindowPlan, 13 * 16_000),
        ] {
            var start = 0
            var windows: [LongAudioWindowPlanner.Window] = []
            while let next = LongAudioWindowPlanner.closedWindow(in: samples, from: start, options: plan) {
                windows.append(next.window)
                XCTAssertGreaterThan(next.nextStart, start)
                XCTAssertLessThan(next.nextStart, next.window.endSample)
                start = next.nextStart
            }
            XCTAssertGreaterThanOrEqual(windows.count, 3)
            for window in windows {
                XCTAssertLessThanOrEqual(window.endSample - window.startSample, longest)
            }
            // The open window at the end is never longer than one window either.
            XCTAssertLessThanOrEqual(samples.count - start, longest)
        }
        // Windows closed while the speaker talks are shorter, so the open one never outgrows the 15 s shape.
        XCTAssertLessThan(CohereV2Provider.talkingWindowSeconds, CohereV2Provider.liveWindowSeconds)
    }

    func testStopReusesStretchesDecodedDuringTheRecording() throws {
        let earlier = try Self.windowTranscript(seconds: 3, words: [], speechFrames: [], startSample: 80_000)
        // The same stretch, its edges a little off after the window was decoded with more audio.
        XCTAssertNotNil(CohereV2Provider.reusableRetry(for: 82_000..<130_000, in: [earlier]))
        XCTAssertNotNil(CohereV2Provider.reusableRetry(for: 76_000..<126_000, in: [earlier]))
        // Another stretch.
        XCTAssertNil(CohereV2Provider.reusableRetry(for: 90_000..<128_000, in: [earlier]))
        XCTAssertNil(CohereV2Provider.reusableRetry(for: 80_000..<140_000, in: [earlier]))
        XCTAssertNil(CohereV2Provider.reusableRetry(for: 80_000..<128_000, in: []))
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
            TimedWordMerge.Gap(start: 10, end: 60, window: 1),
            TimedWordMerge.Gap(start: 61, end: 64, window: 1),
        ]
        // Speech heard in the first and third stretches only, away from their edges, by the window holding each.
        let speech = [[2.0, 2.08, 2.16, 2.24, 6.1, 62.0, 62.08, 62.16, 62.24], [30.0, 30.08, 30.16, 30.24]]
        let spans = CohereV2Provider.retrySpans(
            gaps: gaps,
            speechFrameCenters: speech,
            windowSeconds: 35,
            sampleCount: 1_200_000
        )
        // The second stretch has one frame, at its edge. The third is cut to one window around its middle. The
        // fourth has speech only in the frames of a window that does not hold it.
        XCTAssertEqual(spans, [16_000..<64_000, 280_000..<840_000])
    }

    private static func windowTranscript(
        seconds: Double,
        words: [(String, Double, Double)],
        speechFrames: [Double],
        tokens: [Int] = [1],
        startSample: Int = 0
    ) throws -> CohereV2WindowTranscript {
        let json: [String: Any] = [
            "startSample": startSample,
            "endSample": startSample + Int(seconds * 16_000),
            "tokens": tokens,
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
    /// `TEST_RUNNER_ROGERTHAT_COHERE_V2_MODELS_DIR=<folder> xcodebuild test ...`. The folder is reused between runs.
    /// `ROGERTHAT_COHERE_V2_EXTRA_AUDIO` may name one more English recording to transcribe as a file.
    func testNanoEndToEnd_downloadsLoadsAndTranscribesEnglish() async throws {
        #if arch(arm64)
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["ROGERTHAT_COHERE_V2_MODELS_DIR"], !path.isEmpty else {
            throw XCTSkip("Set ROGERTHAT_COHERE_V2_MODELS_DIR to a folder for the Cohere Transcribe 2 Nano download")
        }
        let modelsDirectory = URL(fileURLWithPath: path, isDirectory: true)
        let provider = CohereV2Provider(model: .cohereV2Nano, modelsDirectory: modelsDirectory, languageCode: "en")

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

        // The same previews, but the speaker was still mid-word at Stop and the recording went on: no preview is
        // taken to hold everything, however quiet the audio after it looks.
        end = 0
        while end + 6400 <= samples.count + 8000 {
            end += 6400
            _ = try await provider.transcribeStreaming(Array(waited[..<end]))
        }
        provider.noteStopShortcutPressed(atSample: nil, speakerWasTalking: true)
        let talking = try await provider.transcribeFinal(waited).text
        XCTAssertEqual(provider.lastFinalRoute, .draftedWindow)
        XCTAssertEqual(Self.normalize(talking), words)

        // A recording longer than the model's 35 s window: live previews decode 15 s windows as the audio closes
        // them, and Stop at most decodes the open one again. The words must be those the whole recording gives in
        // one go. The phrase repeats with short pauses, as a long dictation sounds; back to back with no pause at
        // all, the model loses count of the repeats however the audio is cut.
        let pause = [Float](repeating: 0, count: 9600)
        let long = Array((0..<24).map { _ in samples + pause }.joined())
        let longOneShot = try await provider.transcribeFinal(long).text
        XCTAssertEqual(provider.lastFinalRoute, .oneShot)
        end = 0
        while end + 32_000 < long.count {
            end += 32_000
            _ = try await provider.transcribeStreaming(Array(long[..<end]))
        }
        let longStreamed = try await provider.transcribeFinal(long).text
        print("CohereV2 E2E long one-shot: \(longOneShot)")
        print("CohereV2 E2E long streamed: \(longStreamed)")
        XCTAssertTrue([.draftedWindow, .lastPreview].contains(provider.lastFinalRoute))
        XCTAssertFalse(longOneShot.isEmpty)
        XCTAssertLessThanOrEqual(
            Self.wordEdits(longStreamed, longOneShot),
            max(1, Self.normalize(longOneShot).split(separator: " ").count / 50)
        )

        if let extra = environment["ROGERTHAT_COHERE_V2_EXTRA_AUDIO"], !extra.isEmpty {
            let url = URL(fileURLWithPath: extra)
            let text = try await provider.transcribeFile(at: url).text
            print("CohereV2 E2E file: \(text)")
            XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            // The same recording dictated: a preview each 0.8 s, Stop half a second after the last one. Whether Stop
            // drafts a final or takes the last preview depends on how the recording ends. Past 15 s the live windows
            // are shorter than the one-go window, so a word may rarely come out another way.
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
                XCTAssertLessThanOrEqual(
                    Self.wordEdits(dictated, text),
                    max(1, Self.normalize(text).split(separator: " ").count / 50)
                )
            }
        }
        #else
        throw XCTSkip("Cohere Transcribe 2 Nano needs Apple Silicon")
        #endif
    }

    /// Needs the real model, like `testNanoEndToEnd_downloadsLoadsAndTranscribesEnglish`, and runs when that one
    /// does. On a Mac that has not built the model in that folder for its Neural Engine, the build takes about a
    /// minute.
    func testNanoEndToEnd_startsOnTheCPUAndMovesToTheNeuralEngine() async throws {
        #if arch(arm64)
        guard let path = ProcessInfo.processInfo.environment["ROGERTHAT_COHERE_V2_MODELS_DIR"], !path.isEmpty else {
            throw XCTSkip("Set ROGERTHAT_COHERE_V2_MODELS_DIR to a folder for the Cohere Transcribe 2 Nano download")
        }
        let modelsDirectory = URL(fileURLWithPath: path, isDirectory: true)
        let notes = FileManager.default.temporaryDirectory.appendingPathComponent("CohereV2Notes-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: notes) }
        let samples = try AudioFixtureLoader.load16kMonoFloatSamples(named: "dictation_fixture", ext: "wav")

        // Nothing says the model is built for the Neural Engine: dictation is ready on the CPU, without the build.
        let provider = CohereV2Provider(model: .cohereV2Nano, modelsDirectory: modelsDirectory, neuralEngineNotesDirectory: notes, languageCode: "en")
        let startedAt = Date()
        try await provider.prepare()
        XCTAssertTrue(provider.isReady)
        XCTAssertTrue(provider.isStandingInForNeuralEngine)
        let onCPU = try await provider.transcribeFinal(samples).text
        print("CohereV2 E2E on the CPU after \(String(format: "%.2f", Date().timeIntervalSince(startedAt)))s: \(onCPU)")
        XCTAssertTrue(Self.normalize(onCPU).contains("hello"), "Expected 'hello'. Got: \(onCPU)")

        let deadline = Date().addingTimeInterval(300)
        while provider.isStandingInForNeuralEngine, Date() < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTAssertFalse(provider.isStandingInForNeuralEngine)
        let onNeuralEngine = try await provider.transcribeFinal(samples).text
        print("CohereV2 E2E on the Neural Engine after \(String(format: "%.2f", Date().timeIntervalSince(startedAt)))s: \(onNeuralEngine)")
        XCTAssertEqual(Self.normalize(onNeuralEngine), Self.normalize(onCPU))

        // The build is noted, so the next load goes straight to the Neural Engine.
        let next = CohereV2Provider(model: .cohereV2Nano, modelsDirectory: modelsDirectory, neuralEngineNotesDirectory: notes, languageCode: "en")
        try await next.prepare()
        XCTAssertTrue(next.isReady)
        XCTAssertFalse(next.isStandingInForNeuralEngine)
        let again = try await next.transcribeFinal(samples).text
        XCTAssertEqual(Self.normalize(again), Self.normalize(onCPU))
        #else
        throw XCTSkip("Cohere Transcribe 2 Nano needs Apple Silicon")
        #endif
    }

    /// Words inserted, deleted or replaced to turn one text into the other, ignoring case and punctuation.
    private static func wordEdits(_ lhs: String, _ rhs: String) -> Int {
        let left = self.normalize(lhs).split(separator: " ")
        let right = self.normalize(rhs).split(separator: " ")
        var previous = Array(0...right.count)
        for (row, word) in left.enumerated() {
            var current = [row + 1] + Array(repeating: 0, count: right.count)
            for column in right.indices {
                let replaced = previous[column] + (word == right[column] ? 0 : 1)
                current[column + 1] = min(replaced, previous[column + 1] + 1, current[column] + 1)
            }
            previous = current
        }
        return previous[right.count]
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
