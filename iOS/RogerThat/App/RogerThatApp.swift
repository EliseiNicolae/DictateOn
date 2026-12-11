import SwiftUI

@main
struct RogerThatApp: App {
    @State private var notes: NoteStore
    @State private var settings: AppSettings
    @State private var engine: DictationEngine

    init() {
        let notes = NoteStore()
        let settings = AppSettings()
        self._notes = State(initialValue: notes)
        self._settings = State(initialValue: settings)
        self._engine = State(initialValue: DictationEngine(notes: notes, settings: settings))
        #if DEBUG
        // Debug builds: ROGERTHAT_KEYBOARD_DEMO=preview:q or accents:e holds that key down in the keyboard, for
        // screenshots. Passed through the app group; cleared when not set.
        UserDefaults(suiteName: KeyboardLink.appGroup)?.set(
            ProcessInfo.processInfo.environment["ROGERTHAT_KEYBOARD_DEMO"], forKey: "debugKeyboardDemo")
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(self.notes)
                .environment(self.settings)
                .environment(self.engine)
                .tint(Brand.accent)
                .onOpenURL { self.engine.handle(url: $0) }
                .task { self.engine.launch() }
        }
    }
}
