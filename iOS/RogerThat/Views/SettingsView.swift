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
                    Picker("Language", selection: $settings.language) {
                        Text(AppSettings.displayName(forLanguage: "auto")).tag("auto")
                        ForEach(AppSettings.languageCodes, id: \.self) { code in
                            Text(AppSettings.displayName(forLanguage: code)).tag(code)
                        }
                    }
                    Toggle("Leave out filler words", isOn: $settings.removesFillerWords)
                } header: {
                    Text("Transcription")
                } footer: {
                    Text("Choosing the language you speak is more accurate than detecting it. Leaving out filler words drops “um”, “uh” and repeated words.")
                }

                Section {
                    Toggle("Auto-Correction", isOn: $settings.keyboardAutocorrects)
                    Picker("Keep the microphone on", selection: $settings.keepReadyMinutes) {
                        ForEach(AppSettings.keepReadyChoices, id: \.self) { minutes in
                            Text(minutes == 60 ? "1 hour" : "\(minutes) min").tag(minutes)
                        }
                    }
                    if self.engine.microphoneIsOn, self.engine.phase == .idle {
                        Button("Turn the microphone off now") {
                            self.engine.turnOffMicrophone()
                        }
                    }
                    NavigationLink("Set up the keyboard") {
                        ScrollView {
                            KeyboardSetupSteps()
                                .padding(24)
                        }
                        .navigationTitle("Keyboard")
                    }
                } header: {
                    Text("Keyboard")
                } footer: {
                    Text("Auto-Correction fixes misspelled words when you type a space, as Apple's keyboard does; a word you keep from the bar is not corrected again. After you dictate with the keyboard, the microphone stays on this long, so the next dictation starts without opening Roger That. iOS shows an orange dot while it is on.")
                }

                Section {
                    LabeledContent("Model", value: SpeechModel.displayName)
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
        case let .loading(fraction):
            Text("Preparing \(Int(fraction * 100))%")
        case .ready:
            Label("Ready", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed:
            Label("Failed", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        }
    }
}
