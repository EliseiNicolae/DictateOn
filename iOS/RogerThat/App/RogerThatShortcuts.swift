import AppIntents

/// "Hey Siri, record a note in Roger That", and the action in the Shortcuts app.
struct RogerThatShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartNoteIntent(),
            phrases: [
                "Record a note in \(.applicationName)",
                "New note in \(.applicationName)",
                "Take a note with \(.applicationName)",
            ],
            shortTitle: "Record a Note",
            systemImageName: "mic.fill")
    }
}
