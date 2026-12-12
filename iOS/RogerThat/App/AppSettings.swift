import Foundation
import Observation

@MainActor
@Observable
final class AppSettings {
    private let defaults = UserDefaults.standard

    var hasFinishedOnboarding: Bool {
        didSet { self.defaults.set(self.hasFinishedOnboarding, forKey: Keys.onboarding) }
    }

    /// Filler words ("um", "uh") are taken out of the text. On until turned off.
    var removesFillerWords: Bool {
        didSet { self.defaults.set(self.removesFillerWords, forKey: Keys.fillers) }
    }

    init() {
        self.hasFinishedOnboarding = self.defaults.bool(forKey: Keys.onboarding)
        self.removesFillerWords = self.defaults.object(forKey: Keys.fillers) as? Bool ?? true
    }

    private enum Keys {
        static let onboarding = "hasFinishedOnboarding"
        static let fillers = "removesFillerWords"
    }
}
