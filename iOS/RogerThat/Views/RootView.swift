import SwiftUI

struct RootView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(DictationEngine.self) private var engine
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        @Bindable var engine = self.engine
        Group {
            if self.settings.hasFinishedOnboarding, !Self.forcesOnboarding {
                NotesHomeView()
            } else {
                OnboardingView()
            }
        }
        .onChange(of: self.scenePhase, initial: true) { _, phase in
            self.engine.scenePhaseChanged(phase)
        }
        .fullScreenCover(isPresented: $engine.showsKeyboardSession) {
            KeyboardSessionView()
        }
    }

    /// Debug builds only: ROGERTHAT_ONBOARDING_STEP shows that welcome screen even after onboarding was finished.
    private static var forcesOnboarding: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["ROGERTHAT_ONBOARDING_STEP"] != nil
        #else
        false
        #endif
    }
}
