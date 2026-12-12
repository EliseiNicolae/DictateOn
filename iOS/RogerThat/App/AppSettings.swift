import Foundation
import Observation

@MainActor
@Observable
final class AppSettings {
    static let keepReadyChoices = [1, 5, 15, 60]

    private let defaults = UserDefaults.standard

    var hasFinishedOnboarding: Bool {
        didSet { self.defaults.set(self.hasFinishedOnboarding, forKey: Keys.onboarding) }
    }

    /// Filler words ("um", "uh") are taken out of the text. On until turned off.
    var removesFillerWords: Bool {
        didSet { self.defaults.set(self.removesFillerWords, forKey: Keys.fillers) }
    }

    /// How long the microphone stays on in the background after a keyboard dictation, so the next one starts
    /// without opening the app.
    var keepReadyMinutes: Int {
        didSet { self.defaults.set(self.keepReadyMinutes, forKey: Keys.keepReady) }
    }

    /// The keyboard corrects misspelled words when you type a space. Kept in the app group, where the keyboard reads it.
    var keyboardAutocorrects: Bool {
        didSet { UserDefaults(suiteName: KeyboardLink.appGroup)?.set(self.keyboardAutocorrects, forKey: KeyboardLink.autocorrectKey) }
    }

    init() {
        self.keyboardAutocorrects = UserDefaults(suiteName: KeyboardLink.appGroup)?
            .object(forKey: KeyboardLink.autocorrectKey) as? Bool ?? true
        self.hasFinishedOnboarding = self.defaults.bool(forKey: Keys.onboarding)
        self.removesFillerWords = self.defaults.object(forKey: Keys.fillers) as? Bool ?? true
        let minutes = self.defaults.integer(forKey: Keys.keepReady)
        self.keepReadyMinutes = minutes > 0 ? minutes : 5
    }

    private enum Keys {
        static let onboarding = "hasFinishedOnboarding"
        static let fillers = "removesFillerWords"
        static let keepReady = "keepReadyMinutes"
    }
}
