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

        // Dictation with a live preview: audio arrives in pieces, then Stop finishes the same stream.
        var end = 0
        while end < samples.count {
            end = min(samples.count, end + 6400)
            _ = try await provider.transcribeStreaming(Array(samples[..<end]))
        }
        let streamed = try await provider.transcribeFinal(samples).text
        print("CohereV2 E2E streamed: \(streamed)")
        XCTAssertEqual(Self.normalize(streamed), words)

        if let extra = environment["FLUIDVOICE_COHERE_V2_EXTRA_AUDIO"], !extra.isEmpty {
            let text = try await provider.transcribeFile(at: URL(fileURLWithPath: extra)).text
            print("CohereV2 E2E file: \(text)")
            XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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
