import AVFoundation
import SwiftUI

struct OnboardingView: View {
    enum Step: Int, CaseIterable {
        case welcome, microphone, model, keyboard, tryIt
    }

    @Environment(AppSettings.self) private var settings
    /// Saved, because iOS quits the app when you change its microphone or keyboard access in Settings: reopening
    /// continues where you were.
    @AppStorage(OnboardingView.stepKey) private var savedStep = 0
    static let stepKey = "onboardingStep"

    private var step: Step {
        #if DEBUG
        // Debug builds only: ROGERTHAT_ONBOARDING_STEP=<0-4> opens a step directly, for screenshots.
        if let raw = ProcessInfo.processInfo.environment["ROGERTHAT_ONBOARDING_STEP"].flatMap(Int.init),
           let step = Step(rawValue: raw) {
            return step
        }
        #endif
        return Step(rawValue: self.savedStep) ?? .welcome
    }

    var body: some View {
        VStack(spacing: 0) {
            StepDots(current: self.step.rawValue, count: Step.allCases.count)
                .padding(.top, 12)
            Group {
                switch self.step {
                case .welcome: WelcomeStep(next: self.next)
                case .microphone: MicrophoneStep(next: self.next)
                case .model: ModelStep(next: self.next)
                case .keyboard: KeyboardStep(next: self.next)
                case .tryIt: TryItStep(next: self.next)
                }
            }
            .id(self.step)
            .transition(.asymmetric(
                insertion: .move(edge: .trailing).combined(with: .opacity),
                removal: .move(edge: .leading).combined(with: .opacity)
            ))
        }
        .background {
            LinearGradient(colors: [Brand.accent.opacity(0.2), .clear], startPoint: .top, endPoint: .center)
                .ignoresSafeArea()
        }
    }

    private func next() {
        withAnimation(.snappy) {
            if let following = Step(rawValue: self.step.rawValue + 1) {
                self.savedStep = following.rawValue
            } else {
                self.savedStep = 0
                self.settings.hasFinishedOnboarding = true
            }
        }
    }
}

private struct StepDots: View {
    let current: Int
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<self.count, id: \.self) { index in
                Capsule()
                    .fill(index == self.current ? Brand.accent : Color.secondary.opacity(0.3))
                    .frame(width: index == self.current ? 22 : 7, height: 7)
            }
        }
        .animation(.snappy, value: self.current)
        .accessibilityHidden(true)
    }
}

/// A page: a symbol in glass, a title, a message, the page's own content, and its buttons at the bottom.
struct OnboardingPage<Content: View, Actions: View>: View {
    let symbol: String
    let title: String
    let message: String
    @ViewBuilder var content: Content
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 20) {
                    Image(systemName: self.symbol)
                        .font(.system(size: 42, weight: .semibold))
                        .foregroundStyle(Brand.accent)
                        .frame(width: 96, height: 96)
                        .glassEffect(.regular, in: .circle)
                        .padding(.top, 24)
                    Text(self.title)
                        .font(.largeTitle.bold())
                        .multilineTextAlignment(.center)
                    Text(self.message)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    self.content
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 24)
            }
            .scrollBounceBehavior(.basedOnSize)
            VStack(spacing: 12) {
                self.actions
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 12)
        }
    }
}

/// The main button of a page.
struct PrimaryActionButton: View {
    let title: String
    var isEnabled = true
    let action: () -> Void

    var body: some View {
        Button(action: self.action) {
            Text(self.title)
                .font(.headline)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent)
        .controlSize(.large)
        .tint(Brand.accent)
        .disabled(!self.isEnabled)
    }
}

struct SecondaryActionButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: self.action) {
            Text(self.title)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
        .controlSize(.large)
    }
}

// MARK: - Steps

private struct WelcomeStep: View {
    let next: () -> Void

    var body: some View {
        OnboardingPage(
            symbol: "waveform",
            title: "Roger That",
            message: "Talk, and Roger That writes it down."
        ) {
            VStack(alignment: .leading, spacing: 18) {
                Feature(symbol: "text.bubble", title: "Live text", detail: "Words appear while you speak.")
                Feature(symbol: "lock.iphone", title: "Stays on your iPhone", detail: "The voice model runs on your iPhone. Nothing is uploaded, and it works offline.")
                Feature(symbol: "keyboard", title: "A keyboard with a microphone", detail: "Dictate into any app: Messages, Mail, Notes, anywhere you type.")
            }
            .padding(20)
            .glassEffect(.regular, in: .rect(cornerRadius: 24))
            .padding(.top, 8)
        } actions: {
            PrimaryActionButton(title: "Get started", action: self.next)
        }
    }
}

private struct Feature: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: self.symbol)
                .font(.title3)
                .foregroundStyle(Brand.accent)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(self.title).font(.headline)
                Text(self.detail).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}

private struct MicrophoneStep: View {
    let next: () -> Void
    @Environment(\.openURL) private var openURL
    @State private var permission = AVAudioApplication.shared.recordPermission

    var body: some View {
        OnboardingPage(
            symbol: "mic.fill",
            title: "Let Roger That hear you",
            message: "The microphone is used only while you dictate. Your voice is turned into text on your iPhone and never uploaded."
        ) {
            if self.permission == .denied {
                Label("Microphone access is off. Turn it on in Settings to dictate.", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .padding(16)
                    .glassEffect(.regular, in: .rect(cornerRadius: 18))
            }
        } actions: {
            switch self.permission {
            case .granted:
                PrimaryActionButton(title: "Continue", action: self.next)
            case .denied:
                PrimaryActionButton(title: "Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { self.openURL(url) }
                }
                SecondaryActionButton(title: "Continue without it", action: self.next)
            default:
                PrimaryActionButton(title: "Allow microphone") {
                    Task {
                        let granted = await AVAudioApplication.requestRecordPermission()
                        self.permission = AVAudioApplication.shared.recordPermission
                        if granted { self.next() }
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            self.permission = AVAudioApplication.shared.recordPermission
        }
    }
}

private struct ModelStep: View {
    let next: () -> Void
    @Environment(DictationEngine.self) private var engine

    var body: some View {
        OnboardingPage(
            symbol: "cpu",
            title: "Getting your voice model ready",
            message: "\(SpeechModel.displayName) runs right on your iPhone. The first time, iOS prepares it for your iPhone's chip. This can take a few minutes and happens only once."
        ) {
            VStack(spacing: 12) {
                switch self.engine.model.state {
                case .idle, .loading:
                    ProgressView(value: self.progress)
                        .tint(Brand.accent)
                    Text("Preparing… \(Int(self.progress * 100))%")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                case .ready:
                    Label("Ready", systemImage: "checkmark.circle.fill")
                        .font(.headline)
                        .foregroundStyle(.green)
                case let .failed(message):
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity)
            .glassEffect(.regular, in: .rect(cornerRadius: 24))
            .padding(.top, 8)
        } actions: {
            if self.engine.model.isReady {
                PrimaryActionButton(title: "Continue", action: self.next)
            } else {
                SecondaryActionButton(title: "Continue while it prepares", action: self.next)
            }
        }
        .onAppear { self.engine.model.load() }
    }

    private var progress: Double {
        if case let .loading(fraction) = self.engine.model.state { return fraction }
        return 0
    }
}

private struct KeyboardStep: View {
    let next: () -> Void
    @Environment(DictationEngine.self) private var engine
    @Environment(\.openURL) private var openURL

    var body: some View {
        OnboardingPage(
            symbol: "keyboard",
            title: "Add the Roger That keyboard",
            message: "Dictate into any app. Tap the microphone on the keyboard, talk, and your words are typed where your cursor is."
        ) {
            KeyboardSetupSteps(showsButton: false)
                .padding(.top, 8)
        } actions: {
            PrimaryActionButton(title: "Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { self.openURL(url) }
            }
            SecondaryActionButton(title: self.engine.keyboardStatus?.hasFullAccess == true ? "Continue" : "I've done it", action: self.next)
        }
    }
}

private struct TryItStep: View {
    let next: () -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    @ViewBuilder private var field: some View {
        #if DEBUG
        // Debug builds only: ROGERTHAT_TRYIT_SUBMIT=<send, go, done…> makes a one-line field with that return key,
        // for comparing return keys with Apple's keyboard.
        if let label = Self.testSubmitLabel {
            TextField("Your words appear here", text: self.$text).submitLabel(label)
        } else {
            TextField("Your words appear here", text: self.$text, axis: .vertical).lineLimit(3...6)
        }
        #else
        TextField("Your words appear here", text: self.$text, axis: .vertical).lineLimit(3...6)
        #endif
    }

    #if DEBUG
    private static let testSubmitLabel: SubmitLabel? = switch ProcessInfo.processInfo.environment["ROGERTHAT_TRYIT_SUBMIT"] {
    case "return": .return
    case "send": .send
    case "go": .go
    case "done": .done
    case "next": .next
    case "search": .search
    case "join": .join
    case "route": .route
    case "continue": .continue
    default: nil
    }
    #endif

    var body: some View {
        OnboardingPage(
            symbol: "sparkles",
            title: "Try it",
            message: "Tap the box below. Switch to the Roger That keyboard with the globe key 🌐, then tap the microphone and say something."
        ) {
            VStack(alignment: .leading, spacing: 12) {
                self.field
                    .focused(self.$focused)
                    .accessibilityIdentifier("tryItField")
                    .padding(16)
                    .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 20))
                if !self.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Label("It works. Roger that!", systemImage: "checkmark.circle.fill")
                        .font(.headline)
                        .foregroundStyle(.green)
                }
            }
            .padding(.top, 8)
        } actions: {
            PrimaryActionButton(title: "Finish", action: self.next)
        }
    }
}

/// The steps to turn on the keyboard, with what the keyboard last reported.
struct KeyboardSetupSteps: View {
    var showsButton = true
    @Environment(DictationEngine.self) private var engine
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 14) {
                SetupStep(number: 1, text: "Tap **Open Settings**.")
                SetupStep(number: 2, text: "Tap **Keyboards**.")
                SetupStep(number: 3, text: "Turn on **Roger That**.")
                SetupStep(number: 4, text: "Turn on **Allow Full Access**.")
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: .rect(cornerRadius: 24))

            self.status

            Text("**Why Full Access?** iOS does not let keyboards use the microphone, so the keyboard asks the app to listen. Full Access lets the two talk. Nothing you type is sent anywhere.")
                .font(.footnote)
                .foregroundStyle(.secondary)

            if self.showsButton {
                PrimaryActionButton(title: "Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { self.openURL(url) }
                }
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        if let status = self.engine.keyboardStatus, status.hasFullAccess {
            Label("The keyboard is on with Full Access.", systemImage: "checkmark.circle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.green)
        }
    }
}

private struct SetupStep: View {
    let number: Int
    let text: LocalizedStringKey

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(self.number)")
                .font(.subheadline.bold())
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(Brand.accent, in: .circle)
            Text(self.text)
                .font(.body)
        }
    }
}
