/// The onboarding pages, in order. The raw value is what `SettingsStore.onboardingCurrentStep` stores.
enum OnboardingStep: Int, CaseIterable {
    case welcome = 0
    case permissions = 1
    case howToDictate = 2

    /// Reads a stored step, clamping values outside the range to the nearest page.
    init(storedValue: Int) {
        let clamped = min(max(storedValue, Self.welcome.rawValue), Self.howToDictate.rawValue)
        self = Self(rawValue: clamped) ?? .welcome
    }

    /// Maps a step saved by the earlier six-page onboarding (landing 0, language 1, voice model 2,
    /// permissions 3, playground 4, AI enhancement 5) to the page that now covers it.
    /// Language and voice model are gone, so their users resume at permissions.
    init(legacyStep: Int) {
        switch legacyStep {
        case ..<1: self = .welcome
        case 1...3: self = .permissions
        default: self = .howToDictate
        }
    }
}
