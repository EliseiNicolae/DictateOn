@testable import DictateOn_Debug
import Foundation
import XCTest

@MainActor
final class OnboardingSetupTests: XCTestCase {
    private var domainName = ""
    private var savedDomain: [String: Any] = [:]
    private var hadSavedDomain = false

    /// Every test edits the app's real defaults; restore them exactly afterwards.
    override func setUpWithError() throws {
        try super.setUpWithError()
        self.domainName = try XCTUnwrap(Bundle.main.bundleIdentifier)
        let domain = UserDefaults.standard.persistentDomain(forName: self.domainName)
        self.hadSavedDomain = domain != nil
        self.savedDomain = domain ?? [:]
    }

    override func tearDown() {
        if self.hadSavedDomain {
            UserDefaults.standard.setPersistentDomain(self.savedDomain, forName: self.domainName)
        } else {
            UserDefaults.standard.removePersistentDomain(forName: self.domainName)
        }
        super.tearDown()
    }

    // MARK: - Step migration

    func testEverySixPageStepMapsToTheThreePageFlow() {
        let expected: [Int: OnboardingStep] = [
            -1: .welcome,
            0: .welcome, // landing
            1: .permissions, // language
            2: .permissions, // voice model
            3: .permissions, // permissions
            4: .howToDictate, // playground
            5: .howToDictate, // AI enhancement
            9: .howToDictate,
        ]
        for (legacyStep, step) in expected {
            XCTAssertEqual(OnboardingStep(legacyStep: legacyStep), step, "legacy step \(legacyStep)")
        }
    }

    func testStoredStepsOutsideTheFlowClampToTheNearestPage() {
        XCTAssertEqual(OnboardingStep(storedValue: -3), .welcome)
        XCTAssertEqual(OnboardingStep(storedValue: 1), .permissions)
        XCTAssertEqual(OnboardingStep(storedValue: 5), .howToDictate)
        XCTAssertEqual(OnboardingStep.allCases.map(\.rawValue), [0, 1, 2])
    }

    func testPartwayInstallResumesFromTheLegacyStepUntilTheNewStepIsSaved() {
        let defaults = UserDefaults.standard
        let settings = SettingsStore.shared
        defaults.removeObject(forKey: "OnboardingFlowStep")
        defaults.removeObject(forKey: "OnboardingCurrentStep")
        XCTAssertEqual(settings.onboardingCurrentStep, OnboardingStep.welcome.rawValue)

        // The old flow stored 2 for its voice model page; the new flow's 2 is how-to-dictate.
        defaults.set(2, forKey: "OnboardingCurrentStep")
        XCTAssertEqual(settings.onboardingCurrentStep, OnboardingStep.permissions.rawValue)
        defaults.set(4, forKey: "OnboardingCurrentStep")
        XCTAssertEqual(settings.onboardingCurrentStep, OnboardingStep.howToDictate.rawValue)

        settings.onboardingCurrentStep = OnboardingStep.welcome.rawValue
        XCTAssertEqual(settings.onboardingCurrentStep, OnboardingStep.welcome.rawValue, "A saved new step wins over the legacy one")
        settings.onboardingCurrentStep = 7
        XCTAssertEqual(defaults.integer(forKey: "OnboardingFlowStep"), OnboardingStep.howToDictate.rawValue)
    }

    /// Writes go straight to defaults: reopening onboarding through SettingsStore would switch the test host's window to it.
    func testCompletedOnboardingStaysHiddenWhateverStepWasSaved() {
        let defaults = UserDefaults.standard
        let settings = SettingsStore.shared
        defaults.set(true, forKey: "OnboardingCompleted")
        defaults.set(3, forKey: "OnboardingCurrentStep")
        defaults.removeObject(forKey: "OnboardingFlowStep")
        XCTAssertFalse(settings.shouldShowOnboarding)

        settings.bootstrapOnboardingState(isTrueFirstOpen: true)
        XCTAssertFalse(settings.shouldShowOnboarding, "Bootstrapping must not reopen a finished onboarding")
    }

    // MARK: - Default dictation shortcut

    /// Everything that tells a new install from an earlier one, plus the saved shortcut and the new-install mark.
    private func removeInstallHistory() {
        for key in [
            "OnboardingCompleted", "AnalyticsFirstOpenAt", "PlaygroundUsed", "HotkeyShortcutKey",
            "PrimaryDictationShortcuts", "SelectedSpeechModel", "CustomDictionaryEntries",
            "DictationShortcutDefaultsToCommandSection",
        ] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    func testNewInstallStartsOnCommandSectionOnlyWhereTheKeyboardHasThatKey() {
        let settings = SettingsStore.shared
        self.removeInstallHistory()
        settings.adoptCommandSectionDictationDefaultIfNewInstall(keyboardHasSectionKey: false)
        XCTAssertEqual(
            settings.primaryDictationShortcuts,
            [HotkeyShortcut(keyCode: 61, modifierFlags: [])],
            "ANSI and JIS keyboards have no § key"
        )

        settings.adoptCommandSectionDictationDefaultIfNewInstall(keyboardHasSectionKey: true)
        let commandSection = HotkeyShortcut(keyCode: 10, modifierFlags: [.command])
        XCTAssertEqual(settings.primaryDictationShortcuts, [commandSection])
        XCTAssertEqual(settings.hotkeyShortcut, commandSection)
        XCTAssertNil(UserDefaults.standard.object(forKey: "HotkeyShortcutKey"), "A saved shortcut would count as earlier use and skip onboarding")
    }

    /// Earlier versions never saved Right ⌥, so an install that opened before must not move to ⌘§.
    func testInstallThatOpenedBeforeKeepsRightOptionAndASavedShortcutWins() throws {
        let defaults = UserDefaults.standard
        let settings = SettingsStore.shared
        let rightOption = HotkeyShortcut(keyCode: 61, modifierFlags: [])
        let earlierUse: [(key: String, value: Any)] = [
            ("OnboardingCompleted", true), ("AnalyticsFirstOpenAt", 1_700_000_000.0), ("PlaygroundUsed", true),
        ]
        for sign in earlierUse {
            self.removeInstallHistory()
            defaults.set(sign.value, forKey: sign.key)
            settings.adoptCommandSectionDictationDefaultIfNewInstall(keyboardHasSectionKey: true)
            XCTAssertEqual(settings.primaryDictationShortcuts, [rightOption], sign.key)
        }

        self.removeInstallHistory()
        settings.adoptCommandSectionDictationDefaultIfNewInstall(keyboardHasSectionKey: true)
        let saved = HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])
        try defaults.set(JSONEncoder().encode([saved]), forKey: "PrimaryDictationShortcuts")
        XCTAssertEqual(settings.primaryDictationShortcuts, [saved])
    }

    // MARK: - Default speech model

    func testCohereTranscribe2NanoIsTheDefaultWhereItRuns() {
        XCTAssertEqual(SettingsStore.SpeechModel.defaultModel(cohereV2NanoRuns: true, isAppleSilicon: true), .cohereV2Nano)
        XCTAssertEqual(SettingsStore.SpeechModel.defaultModel(cohereV2NanoRuns: false, isAppleSilicon: true), .parakeetTDT)
        XCTAssertEqual(SettingsStore.SpeechModel.defaultModel(cohereV2NanoRuns: false, isAppleSilicon: false), .whisperBase)

        let runsHere = SettingsStore.SpeechModel.availableModels.contains(.cohereV2Nano)
        XCTAssertEqual(runsHere, CPUArchitecture.isAppleSilicon)
        XCTAssertEqual(SettingsStore.SpeechModel.defaultModel, runsHere ? .cohereV2Nano : .whisperBase)
    }

    func testNewInstallGetsTheDefaultAndSavedChoicesAreKept() {
        let defaults = UserDefaults.standard
        let settings = SettingsStore.shared
        defaults.removeObject(forKey: "SelectedSpeechModel")
        defaults.removeObject(forKey: "SelectedTranscriptionProvider")
        XCTAssertEqual(settings.selectedSpeechModel, SettingsStore.SpeechModel.defaultModel)
        XCTAssertEqual(defaults.string(forKey: "SelectedSpeechModel"), SettingsStore.SpeechModel.defaultModel.rawValue)

        for saved: SettingsStore.SpeechModel in [.parakeetTDT, .parakeetTDTv2] {
            defaults.set(saved.rawValue, forKey: "SelectedSpeechModel")
            let expected = CPUArchitecture.isAppleSilicon ? saved : .whisperBase
            XCTAssertEqual(settings.selectedSpeechModel, expected, "An existing \(saved.rawValue) choice must survive the new default")
        }
    }
}
