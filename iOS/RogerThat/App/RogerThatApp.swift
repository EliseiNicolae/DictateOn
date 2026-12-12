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
