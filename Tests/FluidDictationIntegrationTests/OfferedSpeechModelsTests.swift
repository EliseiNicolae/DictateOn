@testable import Roger_That_Debug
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

    func testLanguagePickerFollowsTheOfferedModels() throws {
        try XCTSkipUnless(CPUArchitecture.isAppleSilicon, "All three offered models need Apple Silicon")
        XCTAssertEqual(
            VoiceEngineLanguageCatalog.routes(forLanguageID: "en").map(\.model),
            [.parakeetTDTv2, .cohereV2Nano, .parakeetTDT]
        )
        XCTAssertEqual(VoiceEngineLanguageCatalog.routes(forLanguageID: "de").map(\.model), [.parakeetTDT, .cohereV2Nano])
        XCTAssertEqual(VoiceEngineLanguageCatalog.routes(forLanguageID: "ro").map(\.model), [.parakeetTDT])
        XCTAssertEqual(VoiceEngineLanguageCatalog.routes(forLanguageID: "ja").map(\.model), [.cohereV2Nano])
        let cohereLanguages = Set(SettingsStore.CohereLanguage.allCases.map(\.rawValue))
        let languages = Set(VoiceEngineLanguageCatalog.allLanguages().map(\.id))
        XCTAssertEqual(languages, VoiceEngineLanguageCatalog.parakeetV3LanguageIDs.union(cohereLanguages))
    }
}
