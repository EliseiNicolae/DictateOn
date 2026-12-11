import AppIntents
import Foundation

/// Opens Roger That and starts recording a new note: the Lock Screen and Control Center button, Siri, Shortcuts and
/// Back Tap (Settings › Accessibility › Touch › Back Tap) all run this.
struct StartNoteIntent: AppIntent {
    static let title: LocalizedStringResource = "Record a Note"
    static let description = IntentDescription("Opens Roger That and starts recording a new note.")
    static let supportedModes: IntentModes = .foreground(.immediate)

    @MainActor
    func perform() async throws -> some IntentResult & OpensIntent {
        // The same link the widgets use; the app starts the note when it opens it.
        .result(opensIntent: OpenURLIntent(KeyboardLink.recordURL))
    }
}
