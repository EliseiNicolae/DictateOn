@testable import Roger_That_Debug
import Foundation
import XCTest

@MainActor
final class ParakeetSpeechModelCatalogTests: XCTestCase {
    func testPronunciationKeysResolveOnlyTheTwoParakeetModels() {
        XCTAssertEqual(ParakeetSpeechModelCatalog.descriptor(forPronunciationModelKey: "parakeet-v2"), ParakeetSpeechModelCatalog.v2)
        XCTAssertEqual(ParakeetSpeechModelCatalog.descriptor(forPronunciationModelKey: "parakeet-v3"), ParakeetSpeechModelCatalog.v3)
        let removedKey = "fluid-parakeet-mini:sha256:" + String(repeating: "a", count: 64)
        for key in ["fluid-parakeet-mini", "fluid-parakeet-pro", removedKey, "parakeet-v4", ""] {
            XCTAssertNil(ParakeetSpeechModelCatalog.descriptor(forPronunciationModelKey: key))
            XCTAssertFalse(ParakeetSpeechModelCatalog.sharesPronunciationFamily(key, with: "parakeet-v3"))
        }
        XCTAssertTrue(ParakeetSpeechModelCatalog.sharesPronunciationFamily("parakeet-v2", with: "parakeet-v3"))
        XCTAssertTrue(ParakeetSpeechModelCatalog.sharesPronunciationFamily("parakeet-v3", with: "parakeet-v2"))
    }

    func testBothParakeetVariantsHaveIndependentStableCacheAndPronunciationKeys() throws {
        let descriptors = ParakeetSpeechModelCatalog.descriptors
        XCTAssertEqual(Set(descriptors.map(\.variant)), Set(ParakeetSpeechModelCatalog.Variant.allCases))
        XCTAssertEqual(Set(descriptors.map(\.modelID)).count, 2)
        XCTAssertEqual(Set(descriptors.map(\.folderName)).count, 2)
        XCTAssertEqual(Set(descriptors.map(\.pronunciationModelKey)).count, 2)
        let root = URL(fileURLWithPath: "/fixture/FluidAudio/Models", isDirectory: true)
        for descriptor in descriptors {
            let model = try XCTUnwrap(SettingsStore.SpeechModel(rawValue: descriptor.modelID))
            XCTAssertEqual(model.parakeetDescriptor, descriptor)
            XCTAssertEqual(ParakeetSpeechModelCatalog.descriptor(for: descriptor.variant), descriptor)
            XCTAssertEqual(descriptor.cacheDirectory(in: root).deletingLastPathComponent(), root)
            XCTAssertEqual(descriptor.cacheDirectory(in: root).lastPathComponent, descriptor.folderName)
            XCTAssertEqual(model.expectedDownloadBytes, descriptor.expectedDownloadBytes)
            XCTAssertEqual(model.displayName, descriptor.displayName)
            XCTAssertEqual(model.humanReadableName, descriptor.humanReadableName)
            XCTAssertEqual(model.provider, .nvidia)
            XCTAssertTrue(model.requiresAppleSilicon)
            XCTAssertTrue(model.supportsCustomVocabulary)
            XCTAssertEqual(try JSONDecoder().decode(SettingsStore.SpeechModel.self, from: JSONEncoder().encode(model)), model)
        }
        XCTAssertNil(ParakeetSpeechModelCatalog.descriptor(forModelID: "missing"))
        XCTAssertNil(ParakeetSpeechModelCatalog.descriptor(forModelID: "fluid-parakeet-mini"))
        XCTAssertNil(SettingsStore.SpeechModel.cohereV2Nano.parakeetDescriptor)
    }

    func testLegacyV2V3IdentityStaysAndDownloadsArePinnedToTheGitHubRelease() throws {
        let v2 = ParakeetSpeechModelCatalog.v2
        let v3 = ParakeetSpeechModelCatalog.v3
        XCTAssertEqual(v2.modelID, "parakeet-tdt-v2")
        XCTAssertEqual(v3.modelID, "parakeet-tdt")
        XCTAssertEqual(v2.folderName, "parakeet-tdt-0.6b-v2-coreml")
        XCTAssertEqual(v3.folderName, "parakeet-tdt-0.6b-v3-coreml")
        XCTAssertEqual(v2.pronunciationModelKey, "parakeet-v2")
        XCTAssertEqual(v3.pronunciationModelKey, "parakeet-v3")
        XCTAssertEqual(v2.expectedDownloadBytes, 464_438_272)
        XCTAssertEqual(v3.expectedDownloadBytes, 483_280_896)
        XCTAssertEqual(v2.downloadSize, "~464 MB")
        XCTAssertEqual(v3.downloadSize, "~483 MB")
        XCTAssertEqual(
            v2.archiveURL?.absoluteString,
            "https://github.com/EliseiNicolae/RogerThat/releases/download/models-v1/parakeet-tdt-0.6b-v2-coreml.tar"
        )
        XCTAssertEqual(
            v3.archiveURL?.absoluteString,
            "https://github.com/EliseiNicolae/RogerThat/releases/download/models-v1/parakeet-tdt-0.6b-v3-coreml.tar"
        )
        for descriptor in [v2, v3] {
            let url = try XCTUnwrap(descriptor.archiveURL)
            XCTAssertTrue(SpeechModelDownloadSource.isArchiveURL(url))
            let hash = try XCTUnwrap(descriptor.archiveSHA256)
            XCTAssertEqual(hash.count, 64)
            XCTAssertTrue(hash.allSatisfy { $0.isHexDigit && !$0.isUppercase })
            XCTAssertEqual(descriptor.creditLine, "Built on NVIDIA Parakeet.")
        }
        XCTAssertNotEqual(v2.archiveSHA256, v3.archiveSHA256)
        XCTAssertEqual(SettingsStore.SpeechModel.parakeetTDTv2.humanReadableName, "Blazing Fast - English")
        XCTAssertEqual(SettingsStore.SpeechModel.parakeetTDT.humanReadableName, "Blazing Fast - Multilingual")
        XCTAssertEqual(SettingsStore.SpeechModel.parakeetTDTv2.accuracyPercent, 0.96)
        XCTAssertEqual(SettingsStore.SpeechModel.parakeetTDT.accuracyPercent, 0.92)
        XCTAssertEqual(SettingsStore.SpeechModel.parakeetTDTv2.speedPercent, 0.99)
        XCTAssertEqual(SettingsStore.SpeechModel.parakeetTDT.speedPercent, 0.99)
        XCTAssertTrue(SettingsStore.SpeechModel.parakeetTDTv2.hasPerformanceRatings)
        XCTAssertTrue(SettingsStore.SpeechModel.parakeetTDT.hasPerformanceRatings)
        for model: SettingsStore.SpeechModel in [.parakeetTDT, .parakeetTDTv2] {
            XCTAssertEqual(model.brandName, "NVIDIA")
            XCTAssertEqual(model.brandColorHex, "#76B900")
            XCTAssertEqual(model.provider, .nvidia)
        }
        XCTAssertEqual(Set(v2.requiredModelNames), Set(["Preprocessor.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc", "JointDecision.mlmodelc"]))
        XCTAssertEqual(v2.requiredModelNames, v3.requiredModelNames)
        XCTAssertEqual(v2.supportedLanguageCodes, ["en"])
        XCTAssertTrue(v2.isEnglishOnly)
        XCTAssertFalse(v3.isEnglishOnly)
        XCTAssertEqual(Set(v3.supportedLanguageCodes), Set([
            "bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu", "it",
            "lv", "lt", "mt", "pl", "pt", "ro", "sk", "sl", "es", "sv", "ru", "uk",
        ]))
        XCTAssertEqual(SettingsStore.SpeechModel.defaultModel, .parakeetTDTv2)
    }

    func testLanguageRoutesUseOnlyTheThreeModels() {
        let models: [SettingsStore.SpeechModel] = [.parakeetTDT, .parakeetTDTv2, .cohereV2Nano]
        XCTAssertEqual(
            VoiceEngineLanguageCatalog.routes(forLanguageID: "en", availableModels: models).map(\.model),
            [.parakeetTDTv2, .cohereV2Nano, .parakeetTDT]
        )
        XCTAssertEqual(
            VoiceEngineLanguageCatalog.routes(forLanguageID: "en", availableModels: models).first { $0.model == .cohereV2Nano }?.binding,
            .cohere(.english)
        )
        XCTAssertEqual(VoiceEngineLanguageCatalog.routes(forLanguageID: "fr", availableModels: models).map(\.model), [.parakeetTDT, .cohereV2Nano])
        XCTAssertEqual(VoiceEngineLanguageCatalog.routes(forLanguageID: "bg", availableModels: models).map(\.model), [.parakeetTDT])
        let japanese = VoiceEngineLanguageCatalog.routes(forLanguageID: "ja", availableModels: models)
        XCTAssertEqual(japanese.map(\.model), [.cohereV2Nano])
        XCTAssertEqual(japanese.first?.binding, .cohere(.japanese))
        for route in VoiceEngineLanguageCatalog.routes(forLanguageID: "en", availableModels: models) {
            XCTAssertEqual(route.badgeText != nil, route.model != .cohereV2Nano)
        }
        XCTAssertEqual(
            Set(VoiceEngineLanguageCatalog.allLanguages(availableModels: [.parakeetTDT]).map(\.id)),
            VoiceEngineLanguageCatalog.parakeetV3LanguageIDs
        )
        XCTAssertTrue(VoiceEngineLanguageCatalog.routes(forLanguageID: "hi", availableModels: models).isEmpty)
        XCTAssertTrue(VoiceEngineLanguageCatalog.routes(forLanguageID: "missing", availableModels: models).isEmpty)
    }

    func testCatalogReadsPreserveExistingPersistedSelectionsAndRemovedModelsFallBack() throws {
        let defaults = UserDefaults.standard
        let domain = try XCTUnwrap(Bundle.main.bundleIdentifier)
        let original = defaults.persistentDomain(forName: domain)
        defer {
            if let original {
                defaults.setPersistentDomain(original, forName: domain)
            } else {
                defaults.removePersistentDomain(forName: domain)
            }
        }
        let settings = SettingsStore.shared
        let models: [SettingsStore.SpeechModel] = [.parakeetTDT, .parakeetTDTv2, .cohereV2Nano]
        for model in models {
            // A direct persisted fixture avoids sending model-switch UI events.
            defaults.set(model.rawValue, forKey: "SelectedSpeechModel")
            let before = defaults.persistentDomain(forName: domain)
            _ = model.parakeetDescriptor
            _ = model.displayName
            _ = model.expectedDownloadBytes
            _ = SettingsStore.SpeechModel.availableModels
            XCTAssertEqual(settings.selectedSpeechModel, model)
            XCTAssertEqual(defaults.string(forKey: "SelectedSpeechModel"), model.rawValue)
            XCTAssertEqual(defaults.persistentDomain(forName: domain) as NSDictionary?, before as NSDictionary?)
        }
        for removed in ["whisper-base", "fluid-parakeet-mini", "nemotron-3.5-streaming", "apple-speech"] {
            defaults.set(removed, forKey: "SelectedSpeechModel")
            let before = defaults.persistentDomain(forName: domain)
            XCTAssertNil(SettingsStore.SpeechModel(rawValue: removed))
            XCTAssertEqual(settings.selectedSpeechModel, .defaultModel)
            XCTAssertEqual(defaults.persistentDomain(forName: domain) as NSDictionary?, before as NSDictionary?)
            let decoded = try JSONDecoder().decode([SettingsStore.SpeechModel].self, from: Data("[\"\(removed)\"]".utf8))
            XCTAssertEqual(decoded, [.defaultModel])
        }
    }

    func testCompletenessRequiresEveryModelAndVocabularyWithoutBorrowingSiblingCache() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let v3 = ParakeetSpeechModelCatalog.v3
        let v2 = ParakeetSpeechModelCatalog.v2
        let v3Directory = v3.cacheDirectory(in: root)
        try self.installFixture(v3, at: v3Directory)
        XCTAssertTrue(v3.artifactsAreComplete(at: v3Directory))
        XCTAssertFalse(v2.artifactsAreComplete(at: v2.cacheDirectory(in: root)))
        let encoder = v3Directory.appendingPathComponent("Encoder.mlmodelc", isDirectory: true)
        try FileManager.default.removeItem(at: encoder)
        XCTAssertFalse(v3.artifactsAreComplete(at: v3Directory))
        try self.installCompiledFixture(at: encoder)
        let vocabulary = v3Directory.appendingPathComponent(v3.vocabularyFile)
        try Data().write(to: vocabulary)
        XCTAssertFalse(v3.artifactsAreComplete(at: v3Directory))
        try Data("{}".utf8).write(to: vocabulary)
        XCTAssertTrue(v3.artifactsAreComplete(at: v3Directory))
        let weights = encoder.appendingPathComponent("weights/weight.bin")
        try Data().write(to: weights)
        XCTAssertFalse(v3.artifactsAreComplete(at: v3Directory))
    }

    private func installFixture(_ descriptor: ParakeetSpeechModelCatalog.Descriptor, at directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: directory.appendingPathComponent(descriptor.vocabularyFile))
        for name in descriptor.requiredModelNames {
            try self.installCompiledFixture(at: directory.appendingPathComponent(name, isDirectory: true))
        }
    }

    private func installCompiledFixture(at directory: URL) throws {
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("weights", isDirectory: true), withIntermediateDirectories: true)
        try Data([1]).write(to: directory.appendingPathComponent("coremldata.bin"))
        try Data("{}".utf8).write(to: directory.appendingPathComponent("metadata.json"))
        try Data([1]).write(to: directory.appendingPathComponent("weights/weight.bin"))
    }
}
