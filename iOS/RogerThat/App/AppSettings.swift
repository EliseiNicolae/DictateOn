import Foundation
import Observation

@MainActor
@Observable
final class AppSettings {
    /// The languages Cohere Transcribe 2 Nano writes, as its manifest names them.
    static let languageCodes = ["en", "de", "es", "fr", "it", "pt", "nl", "pl", "el", "ar", "ja", "ko", "zh", "vi"]
    static let keepReadyChoices = [1, 5, 15, 60]

    private let defaults = UserDefaults.standard

    var hasFinishedOnboarding: Bool {
        didSet { self.defaults.set(self.hasFinishedOnboarding, forKey: Keys.onboarding) }
    }

    /// A language code from `languageCodes`, or `auto`.
    var language: String {
        didSet { self.defaults.set(self.language, forKey: Keys.language) }
    }

    /// Clean mode: the model leaves out fillers ("um", "uh") and repeated words. On until turned off.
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
        self.language = self.defaults.string(forKey: Keys.language) ?? "en"
        self.removesFillerWords = self.defaults.object(forKey: Keys.fillers) as? Bool ?? true
        let minutes = self.defaults.integer(forKey: Keys.keepReady)
        self.keepReadyMinutes = minutes > 0 ? minutes : 5
    }

    static func displayName(forLanguage code: String) -> String {
        if code == "auto" { return "Detect automatically" }
        return Locale.current.localizedString(forLanguageCode: code)?.localizedCapitalized ?? code
    }

    private enum Keys {
        static let onboarding = "hasFinishedOnboarding"
        static let language = "language"
        static let fillers = "removesFillerWords"
        static let keepReady = "keepReadyMinutes"
    }
}
