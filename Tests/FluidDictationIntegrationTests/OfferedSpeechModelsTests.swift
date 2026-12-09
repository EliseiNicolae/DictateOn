@testable import FluidVoice_Debug
import XCTest

@MainActor
final class OfferedSpeechModelsTests: XCTestCase {
    func testOnlyTheThreeOfferedModelsAreListed() throws {
        try XCTSkipUnless(CPUArchitecture.isAppleSilicon, "All three offered models need Apple Silicon")
        let listed = SettingsStore.SpeechModel.availableModels
        XCTAssertEqual(listed.count, 3)
        XCTAssertEqual(Set(listed), [.cohereV2Nano, .parakeetTDTv2, .parakeetTDT])
        XCTAssertTrue(listed.contains(SettingsStore.SpeechModel.defaultModel))
    }

    func testProviderFilterMenuHasNoEmptyChoice() throws {
        try XCTSkipUnless(CPUArchitecture.isAppleSilicon, "All three offered models need Apple Silicon")
        XCTAssertEqual(SpeechProviderFilter.options(for: SettingsStore.SpeechModel.availableModels), [.all, .nvidia, .cohere])
        XCTAssertEqual(SpeechProviderFilter.options(for: SettingsStore.SpeechModel.allCases), SpeechProviderFilter.allCases)
        XCTAssertEqual(SpeechProviderFilter.options(for: []), [.all])
    }

    func testLanguagePickerFollowsTheOfferedModels() throws {
        try XCTSkipUnless(CPUArchitecture.isAppleSilicon, "All three offered models need Apple Silicon")
        XCTAssertEqual(
            VoiceEngineLanguageCatalog.routes(forLanguageID: "en").map(\.model),
            [.parakeetTDTv2, .cohereV2Nano, .parakeetTDT]
        )
        XCTAssertEqual(VoiceEngineLanguageCatalog.routes(forLanguageID: "de").map(\.model), [.parakeetTDT])
        XCTAssertTrue(
            VoiceEngineLanguageCatalog.routes(forLanguageID: "ja").isEmpty,
            "Japanese was only covered by models this build no longer lists"
        )
        let languages = Set(VoiceEngineLanguageCatalog.allLanguages().map(\.id))
        XCTAssertTrue(languages.isSubset(of: VoiceEngineLanguageCatalog.parakeetV3LanguageIDs))
        XCTAssertTrue(languages.isSuperset(of: ["en", "de", "ro"]))
    }

    func testModelsThatAreNotListedStillRunWhenSelectedDirectly() {
        let settings = SettingsStore.shared
        let previous = settings.selectedSpeechModel
        defer { settings.selectedSpeechModel = previous }

        settings.selectedSpeechModel = .whisperBase
        XCTAssertEqual(settings.selectedSpeechModel, .whisperBase)
        XCTAssertFalse(SettingsStore.SpeechModel.availableModels.contains(.whisperBase))
    }
}
