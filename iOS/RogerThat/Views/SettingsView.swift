import SwiftUI

struct SettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(DictationEngine.self) private var engine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var settings = self.settings
        NavigationStack {
            Form {
                Section {
                    Toggle("Leave out filler words", isOn: $settings.removesFillerWords)
                } header: {
                    Text("Transcription")
                } footer: {
                    Text("Leaving out filler words drops “um”, “uh” and similar sounds.")
                }

                Section {
                    LabeledContent("Model", value: SpeechModel.displayName)
                    LabeledContent("Language", value: "English")
                    LabeledContent("Status") {
                        ModelStatusLabel()
                    }
                    if let seconds = self.engine.model.loadSeconds {
                        LabeledContent("Loaded in", value: seconds.formatted(.number.precision(.fractionLength(1))) + " s")
                    }
                } header: {
                    Text("Voice model")
                } footer: {
                    Text("Runs entirely on this iPhone. Nothing you say leaves it.")
                }

                Section {
                    Button("Show the welcome screens again") {
                        UserDefaults.standard.set(0, forKey: OnboardingView.stepKey)
                        self.settings.hasFinishedOnboarding = false
                        self.dismiss()
                    }
                }

                Section {
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { self.dismiss() }
                }
            }
        }
    }
}

struct ModelStatusLabel: View {
    @Environment(DictationEngine.self) private var engine

    var body: some View {
        switch self.engine.model.state {
        case .idle:
            Text("Not loaded")
        case .loading:
            Text("Preparing…")
        case .ready:
            Self.status("Ready", systemImage: "checkmark.circle.fill", color: .green)
        case .failed:
            Self.status("Failed", systemImage: "exclamationmark.triangle.fill", color: .red)
        }
    }

    /// An icon beside the word. A `Label` here grows the row several lines tall in a form.
    private static func status(_ title: LocalizedStringKey, systemImage: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .accessibilityHidden(true)
            Text(title)
        }
        .foregroundStyle(color)
    }
}
