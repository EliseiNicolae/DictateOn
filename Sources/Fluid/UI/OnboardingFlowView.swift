import AppKit
import AVFoundation
import SwiftUI

/// First-run setup in three pages: welcome, the two permissions dictation needs, and how to dictate.
/// The selected voice engine (Cohere Transcribe 2 Nano on new Apple Silicon installs) downloads and
/// loads in the background from the first page, so dictation works when setup ends.
struct OnboardingFlowView: View {
    @EnvironmentObject var appServices: AppServices
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var asr: ASRService {
        self.appServices.asr
    }

    @ObservedObject private var settings = SettingsStore.shared

    @Binding var currentStep: Int
    let accessibilityEnabled: Bool
    let accessibilitySetupInProgress: Bool
    let finishOnboarding: () -> Void
    let openAccessibilitySettings: () -> Void
    @Binding var activeShortcutRecordingTarget: ShortcutRecordingTarget?
    @Binding var shortcutRecordingMessage: String?
    let theme: AppTheme

    @State private var hoveredPermissionButtonID: String?
    @State private var hoveredInlineButtonID: String?
    @State private var hoveredFooterButton: OnboardingFooterButton?
    @State private var onboardingInputDevices: [AudioDevice.Device] = []
    @State private var hasLoadedOnboardingInputDevices = false
    @State private var selectedOnboardingInputUID = ""
    @State private var previewedOnboardingInputUID: String?
    @State private var onboardingMicrophoneLevel: CGFloat = 0
    @State private var lastOnboardingMicrophoneLevelUpdate: TimeInterval = 0
    @State private var microphonePreviewTask: Task<Void, Never>?
    @State private var microphonePreviewGeneration: UInt64 = 0
    @State private var onboardingMicrophoneRefreshGeneration: UInt64 = 0
    @State private var isOnboardingFlowVisible = false
    @State private var modelPreparationTask: Task<Void, Never>?
    @State private var modelPreparationError: String?
    /// Where the engine-load bar stood when the engine last reported, and when; the bar creeps on from there.
    @State private var modelLoadAnchor: (fraction: Double, date: Date)?
    @FocusState private var isTryoutEditorFocused: Bool

    private enum OnboardingFooterButton {
        case back
        case next
    }

    private enum OnboardingPillButtonTone {
        case primary
        case secondary
    }

    private struct OnboardingPillButtonConfiguration {
        let title: String
        let systemImage: String?
        let tone: OnboardingPillButtonTone
        let width: CGFloat?
        let height: CGFloat
        let fontSize: CGFloat
        let iconSize: CGFloat
        let isHovered: Bool
        let isEnabled: Bool
    }

    private var step: OnboardingStep {
        OnboardingStep(storedValue: self.currentStep)
    }

    private var compactProgressValue: Double {
        Double(self.step.rawValue + 1) / Double(OnboardingStep.allCases.count)
    }

    private var isMicrophoneReady: Bool {
        self.asr.micStatus == .authorized
    }

    private var isAccessibilityReady: Bool {
        self.accessibilityEnabled
    }

    private var isPermissionsReady: Bool {
        self.isMicrophoneReady && self.isAccessibilityReady
    }

    private var isRecordingAnyShortcut: Bool {
        self.activeShortcutRecordingTarget != nil
    }

    private var isRecordingPrimaryShortcut: Bool {
        self.activeShortcutRecordingTarget?.isPrimaryDictation == true
    }

    private var isDictating: Bool {
        self.asr.isRunning || self.asr.isStarting
    }

    private var canFinish: Bool {
        self.isModelReady && !self.isDictating && !self.isRecordingAnyShortcut
    }

    var body: some View {
        VStack(spacing: 0) {
            self.stepContent
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
        .background {
            FluidOnboardingWindowTransparency()
        }
        .onAppear {
            self.isOnboardingFlowVisible = true
            self.refreshOnboardingMicrophoneAuthorization()
            self.prepareSpeechModelInBackground()
        }
        .onChange(of: self.currentStep) { _, _ in
            if self.step == .permissions, self.isMicrophoneReady {
                self.refreshOnboardingMicrophones(startPreview: true)
            } else {
                self.stopOnboardingMicrophonePreview()
            }
        }
        .onChange(of: self.isMicrophoneReady) { _, isReady in
            guard self.step == .permissions else { return }
            if isReady {
                self.refreshOnboardingMicrophones(startPreview: true)
            } else {
                self.stopOnboardingMicrophonePreview()
            }
        }
        .onChange(of: self.asr.modelLoadProgress, initial: true) { _, reported in
            guard let reported else {
                self.modelLoadAnchor = nil
                return
            }
            let now = Date()
            self.modelLoadAnchor = (max(reported, self.shownModelLoadFraction(at: now) ?? 0), now)
        }
        .onChange(of: self.asr.isStarting) { _, isStarting in
            guard self.isOnboardingFlowVisible,
                  self.step == .permissions,
                  self.isMicrophoneReady
            else { return }
            if isStarting {
                self.suspendOnboardingMicrophonePreviewForDictation()
            }
        }
        .onReceive(self.asr.audioCaptureStateDidSettle) {
            guard self.isOnboardingFlowVisible,
                  self.step == .permissions,
                  self.isMicrophoneReady
            else { return }
            if self.asr.isRunning || self.asr.isStarting {
                self.suspendOnboardingMicrophonePreviewForDictation()
            } else {
                self.refreshOnboardingMicrophones(startPreview: true)
            }
        }
        .onDisappear {
            // The voice engine keeps preparing: leaving onboarding must not cancel its download.
            self.isOnboardingFlowVisible = false
            self.onboardingMicrophoneRefreshGeneration &+= 1
            self.stopOnboardingMicrophonePreview()
        }
        .onReceive(self.asr.audioLevelPublisher) { level in
            guard self.step == .permissions,
                  self.isMicrophoneReady,
                  self.asr.isMicrophonePreviewActive,
                  self.asr.isRunning == false,
                  self.asr.isStarting == false
            else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard level == 0 || now - self.lastOnboardingMicrophoneLevelUpdate >= 0.05 else {
                return
            }
            self.lastOnboardingMicrophoneLevelUpdate = now
            self.onboardingMicrophoneLevel = level
        }
        .onChange(of: self.appServices.audioObserver.changeTick) { _, _ in
            guard self.step == .permissions, self.isMicrophoneReady else { return }
            self.refreshOnboardingMicrophones(startPreview: true)
        }
        .onChange(of: self.appServices.audioObserver.inputAvailabilityTick) { _, _ in
            guard self.step == .permissions, self.isMicrophoneReady else { return }
            self.refreshOnboardingMicrophones(startPreview: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            self.refreshOnboardingMicrophoneAuthorization()
        }
    }

    @ViewBuilder
    private var stepContent: some View {
        switch self.step {
        case .welcome:
            self.welcomeStep
        case .permissions:
            self.permissionsStep
        case .howToDictate:
            self.howToDictateStep
        }
    }

    // MARK: - Welcome

    private var welcomeStep: some View {
        VStack(spacing: 0) {
            self.welcomeHero
                .frame(maxHeight: .infinity)
                // The brand mark takes the top of the page, so the hero sits a little below the middle of the rest.
                .offset(y: 30)

            HStack {
                Spacer()
                FluidOnboardingLandingPrimaryButton(title: "Next") { self.goNext() }
                    .frame(
                        width: FluidOnboardingLandingPrimaryButton.size.width,
                        height: FluidOnboardingLandingPrimaryButton.size.height
                    )
            }
            .padding(.horizontal, FluidOnboardingLayout.footerHorizontalInset)
            .padding(.bottom, FluidOnboardingLayout.footerBottomInset)
        }
        .overlay(alignment: .topLeading) {
            FluidOnboardingBrandMark()
                .padding(.leading, 40)
                .padding(.top, 34)
        }
        // The ribbon runs past both sides of the page; this cuts it at the card's edge.
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .background {
            FluidOnboardingLandingBackdrop()
        }
        .background {
            FluidOnboardingWindowTitleHidden()
        }
    }

    private var welcomeHero: some View {
        VStack(spacing: 0) {
            // Wider than the page, so its tilted ends stay out of sight.
            FluidOnboardingRibbon()
                .padding(.horizontal, -100)
                .rotationEffect(.degrees(-3))

            VStack(spacing: -6) {
                Text("Just speak.")
                    .foregroundStyle(.white)

                Text("We'll handle the rest.")
                    .foregroundStyle(FluidOnboardingLandingColors.accentText)
            }
            .font(.fluidSystem(size: 58, weight: .semibold))
            .tracking(-1.2)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .shadow(color: .black.opacity(0.34), radius: 10, x: 0, y: 5)
            .accessibilityElement(children: .combine)
            .padding(.top, 56)

            Text("Accurate. Fast. Private. Free.")
                .font(.fluidSystem(size: 20, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.68))
                .padding(.top, 22)
        }
    }

    // MARK: - Page Chrome

    /// The backdrop, progress bar, app icon, fitted content and footer shared by the inner pages.
    private func onboardingPage<Content: View, Footer: View>(
        @ViewBuilder content: () -> Content,
        @ViewBuilder footer: () -> Footer
    ) -> some View {
        let content = content()
        let footer = footer()

        return GeometryReader { proxy in
            ZStack {
                FluidOnboardingLandingBackdrop()

                VStack(spacing: 0) {
                    FluidOnboardingCompactProgress(value: self.compactProgressValue)
                        .padding(.top, 28)

                    OnboardingFittedContent(width: 760) {
                        VStack(spacing: 0) {
                            FluidOnboardingCompactAppIconMark(size: 66)
                                .padding(.bottom, 22)

                            content
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 34)
                        .padding(.bottom, 12)
                    }

                    footer
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
    }

    private func pageTitle(_ title: String, subtitle: String) -> some View {
        VStack(spacing: 0) {
            Text(title)
                .font(.fluidSystem(size: 28, weight: .semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 16)

            Text(subtitle)
                .font(.fluidSystem(size: 15, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.62))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 32)
                .padding(.bottom, 28)
        }
    }

    private func cinematicFooter(
        continueTitle: String,
        canContinue: Bool,
        continueAction: @escaping () -> Void
    ) -> some View {
        let canNavigateBack = !self.isDictating && !self.isRecordingAnyShortcut

        return HStack(spacing: 16) {
            self.cinematicFooterButton(
                title: "Back",
                kind: .back,
                isEnabled: canNavigateBack
            ) {
                self.goBack()
            }
            .keyboardShortcut(.cancelAction)

            Spacer(minLength: 0)

            self.cinematicFooterButton(
                title: continueTitle,
                kind: .next,
                isEnabled: canContinue
            ) {
                continueAction()
            }
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, FluidOnboardingLayout.footerHorizontalInset)
        .padding(.bottom, FluidOnboardingLayout.footerBottomInset)
    }

    private func cinematicFooterButton(
        title: String,
        kind: OnboardingFooterButton,
        isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let isPrimary = kind == .next
        let isHovered = self.hoveredFooterButton == kind && isEnabled

        return self.onboardingPillButton(
            configuration: OnboardingPillButtonConfiguration(
                title: title,
                systemImage: nil,
                tone: isPrimary ? .primary : .secondary,
                width: 132,
                height: 48,
                fontSize: 16,
                iconSize: 14,
                isHovered: isHovered,
                isEnabled: isEnabled
            ),
            action: action
        ) { isHovered in
            self.setHoveredFooterButton(isHovered ? kind : nil)
        }
        .accessibilityLabel(title)
    }

    private func inlineButton(
        id: String,
        title: String,
        systemImage: String?,
        tone: OnboardingPillButtonTone,
        width: CGFloat,
        height: CGFloat = 36,
        isEnabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        self.onboardingPillButton(
            configuration: OnboardingPillButtonConfiguration(
                title: title,
                systemImage: systemImage,
                tone: tone,
                width: width,
                height: height,
                fontSize: 12,
                iconSize: 10,
                isHovered: self.hoveredInlineButtonID == id && isEnabled,
                isEnabled: isEnabled
            ),
            action: action
        ) { isHovered in
            self.setHoveredInlineButton(isHovered ? id : nil)
        }
    }

    private func onboardingPillButton(
        configuration: OnboardingPillButtonConfiguration,
        action: @escaping () -> Void,
        onHover: @escaping (Bool) -> Void
    ) -> some View {
        let shape = Capsule()
        let accentColor = FluidOnboardingLandingColors.blue
        let isFilledTone = configuration.tone == .primary
        let fillColor: Color = {
            switch configuration.tone {
            case .primary:
                return accentColor.opacity(configuration.isEnabled ? 1 : 0.34)
            case .secondary:
                return Color.white.opacity(configuration.isEnabled ? (configuration.isHovered ? 0.11 : 0.07) : 0.045)
            }
        }()
        let borderColor: Color = {
            switch configuration.tone {
            case .primary:
                return Color.white.opacity(configuration.isHovered && configuration.isEnabled ? 0.30 : 0)
            case .secondary:
                return configuration.isHovered && configuration.isEnabled ? accentColor.opacity(0.30) : Color.white.opacity(0.07)
            }
        }()
        let foregroundOpacity: Double = configuration.isEnabled ? (isFilledTone ? 1.0 : (configuration.isHovered ? 0.94 : 0.78)) : 0.42
        let shadowOpacity: Double = {
            guard configuration.isEnabled else { return 0 }
            switch configuration.tone {
            case .primary:
                return configuration.isHovered ? 0.56 : 0.26
            case .secondary:
                return configuration.isHovered ? 0.08 : 0
            }
        }()
        let ringOpacity: Double = configuration.isHovered && configuration.isEnabled ? 0.50 : 0

        return Button {
            action()
        } label: {
            HStack(spacing: configuration.systemImage == nil ? 0 : 8) {
                if let systemImage = configuration.systemImage {
                    Image(systemName: systemImage)
                        .font(.fluidSystem(size: configuration.iconSize, weight: .bold))
                }

                Text(configuration.title)
                    .font(.fluidSystem(size: configuration.fontSize, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }
            .foregroundStyle(.white.opacity(foregroundOpacity))
            .frame(width: configuration.width, height: configuration.height)
            .frame(maxWidth: configuration.width == nil ? .infinity : nil)
            .background(
                shape
                    .fill(fillColor)
                    .overlay(shape.fill(Color.white.opacity(isFilledTone && configuration.isHovered && configuration.isEnabled ? 0.10 : 0)))
                    .overlay(shape.stroke(borderColor, lineWidth: configuration.isHovered && configuration.isEnabled ? 1.2 : 1))
                    .overlay(
                        shape
                            .stroke(accentColor.opacity(ringOpacity), lineWidth: configuration.isHovered && configuration.isEnabled ? 1.4 : 1)
                            .padding(-2)
                    )
                    .shadow(
                        color: accentColor.opacity(shadowOpacity),
                        radius: configuration.isHovered && configuration.isEnabled ? 16 : 9,
                        x: 0,
                        y: configuration.isHovered && configuration.isEnabled ? 6 : 3
                    )
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .contentShape(shape)
        .disabled(!configuration.isEnabled)
        .onHover { isHovered in
            onHover(isHovered && configuration.isEnabled)
        }
    }

    private func setHoveredFooterButton(_ button: OnboardingFooterButton?) {
        guard self.hoveredFooterButton != button else { return }
        if self.reduceMotion {
            self.hoveredFooterButton = button
        } else {
            withAnimation(.easeOut(duration: 0.14)) {
                self.hoveredFooterButton = button
            }
        }
    }

    private func setHoveredInlineButton(_ buttonID: String?) {
        guard self.hoveredInlineButtonID != buttonID else { return }
        if self.reduceMotion {
            self.hoveredInlineButtonID = buttonID
        } else {
            withAnimation(.easeOut(duration: 0.14)) {
                self.hoveredInlineButtonID = buttonID
            }
        }
    }

    private func setHoveredPermissionButton(_ buttonID: String?) {
        guard self.hoveredPermissionButtonID != buttonID else { return }
        if self.reduceMotion {
            self.hoveredPermissionButtonID = buttonID
        } else {
            withAnimation(.easeOut(duration: 0.14)) {
                self.hoveredPermissionButtonID = buttonID
            }
        }
    }

    // MARK: - Permissions

    private var permissionsStep: some View {
        self.onboardingPage {
            self.pageTitle(
                "Let Roger That\nlisten and type",
                subtitle: "Two quick permissions make dictation work anywhere."
            )

            // Both rows keep their height in every state, so granting a permission never moves the page.
            VStack(spacing: 14) {
                self.permissionRow(
                    stepNumber: 1,
                    title: self.isMicrophoneReady ? "Microphone" : "Allow microphone",
                    subtitle: self.microphonePermissionSubtitle,
                    subtitleColor: self.hasMicrophoneProblem ? Color.orange.opacity(0.9) : nil,
                    systemImage: "mic.fill",
                    isReady: self.isMicrophoneReady
                ) {
                    if self.isMicrophoneReady {
                        OnboardingMicrophonePicker(
                            devices: self.orderedOnboardingInputDevices,
                            selectedUID: self.selectedOnboardingInputUID,
                            level: self.onboardingMicrophoneLevel,
                            onSelect: { self.selectOnboardingMicrophone(uid: $0) }
                        )
                        .transition(.opacity)
                    } else {
                        self.permissionActionButton(stepNumber: 1, title: self.microphoneActionButtonTitle) {
                            self.handleMicrophoneAction()
                        }
                        .transition(.opacity)
                    }
                }

                self.permissionRow(
                    stepNumber: 2,
                    title: self.accessibilityPermissionTitle,
                    subtitle: self.accessibilityPermissionSubtitle,
                    systemImage: "keyboard.fill",
                    isReady: self.isAccessibilityReady,
                    statusTitle: self.accessibilityPermissionStatusTitle
                ) {
                    if !self.isAccessibilityReady {
                        self.permissionActionButton(stepNumber: 2, title: self.accessibilityPermissionActionTitle) {
                            self.openAccessibilitySettings()
                        }
                        .transition(.opacity)
                    }
                }

                // Hidden rather than removed once access is granted, so the rows above stay put.
                Text("Already enabled it? Roger That will update when macOS confirms access.")
                    .font(.fluidSystem(size: 12, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.42))
                    .padding(.top, 2)
                    .opacity(self.isAccessibilityReady ? 0 : 1)
                    .accessibilityHidden(self.isAccessibilityReady)
            }
            .frame(width: 560)
            .animation(self.reduceMotion ? nil : .easeOut(duration: 0.2), value: self.isMicrophoneReady)
            .animation(self.reduceMotion ? nil : .easeOut(duration: 0.2), value: self.isAccessibilityReady)
        } footer: {
            self.cinematicFooter(
                continueTitle: "Continue",
                canContinue: self.isPermissionsReady,
                continueAction: { self.goNext() }
            )
        }
    }

    /// True once the device list has loaded and the chosen microphone can't be previewed.
    private var hasMicrophoneProblem: Bool {
        guard self.isMicrophoneReady, self.hasLoadedOnboardingInputDevices else { return false }
        return self.onboardingInputDevices.isEmpty || self.asr.microphonePreviewError?.isEmpty == false
    }

    private var microphonePermissionSubtitle: String {
        guard self.isMicrophoneReady else {
            return "macOS will ask once. Click Allow to start dictating."
        }
        guard self.hasMicrophoneProblem else {
            return "Speak to check the input level."
        }
        return self.onboardingInputDevices.isEmpty
            ? "No microphone found. Connect one to dictate."
            : "This microphone is unavailable. Pick another one."
    }

    private var microphoneActionButtonTitle: String {
        switch self.asr.micStatus {
        case .denied, .restricted:
            return "Open Settings"
        default:
            return "Allow"
        }
    }

    private var accessibilityPermissionTitle: String {
        if self.isAccessibilityReady {
            return "Typing access is ready"
        }
        return self.accessibilitySetupInProgress ? "Finish Accessibility Access" : "Enable Accessibility Access"
    }

    private var accessibilityPermissionSubtitle: String {
        if self.isAccessibilityReady {
            return "\(self.appDisplayName) can place text into the app you're using."
        }
        if self.accessibilitySetupInProgress {
            return "Use the floating guide to drag \(self.appDisplayName) into the Accessibility apps list."
        }
        return "Open Settings, then use the floating guide to add \(self.appDisplayName)."
    }

    private var appDisplayName: String {
        Bundle.main.fluidAppDisplayName
    }

    private var accessibilityPermissionStatusTitle: String {
        if self.isAccessibilityReady {
            return "Ready"
        }
        return self.accessibilitySetupInProgress ? "In Settings" : "Needed"
    }

    private var accessibilityPermissionActionTitle: String {
        self.accessibilitySetupInProgress ? "Show Guide" : "Open Settings"
    }

    /// One permission card. `trailing` is the control at its end: the button that asks for access,
    /// then whatever replaces it once access is granted. The card is the same size either way.
    private func permissionRow<Trailing: View>(
        stepNumber: Int,
        title: String,
        subtitle: String,
        subtitleColor: Color? = nil,
        systemImage: String,
        isReady: Bool,
        statusTitle: String? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let resolvedStatusTitle = statusTitle ?? (isReady ? "Ready" : "Needed")

        return HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(isReady ? Color.green.opacity(0.16) : FluidOnboardingLandingColors.blue.opacity(0.12))
                    .frame(width: 46, height: 46)

                if isReady {
                    Image(systemName: "checkmark")
                        .font(.fluidSystem(size: 17, weight: .bold))
                        .foregroundStyle(Color.green.opacity(0.92))
                } else {
                    VStack(spacing: 1) {
                        Image(systemName: systemImage)
                            .font(.fluidSystem(size: 14, weight: .bold))

                        Text("\(stepNumber)")
                            .font(.fluidSystem(size: 10, weight: .bold))
                    }
                    .foregroundStyle(FluidOnboardingLandingColors.blue)
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.fluidSystem(size: 17, weight: .semibold))
                        .foregroundStyle(.white)

                    Text(resolvedStatusTitle)
                        .font(.fluidSystem(size: 10, weight: .bold))
                        .foregroundStyle(isReady ? Color.green.opacity(0.92) : FluidOnboardingLandingColors.blue)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            Capsule()
                                .fill((isReady ? Color.green : FluidOnboardingLandingColors.blue).opacity(0.12))
                        )
                }

                Text(subtitle)
                    .font(.fluidSystem(size: 12, weight: .medium))
                    .foregroundStyle(subtitleColor ?? Color.white.opacity(0.55))
                    .lineLimit(2)
            }
            // The text takes the width it needs before the spacer does, so it only wraps when it must.
            .layoutPriority(1)

            Spacer(minLength: 0)

            trailing()
        }
        .padding(.horizontal, 18)
        .frame(height: 88)
        .background(
            shape
                .fill(Color.white.opacity(isReady ? 0.045 : 0.070))
                .overlay(
                    shape.stroke(
                        isReady ? Color.green.opacity(0.18) : FluidOnboardingLandingColors.blue.opacity(0.26),
                        lineWidth: 1
                    )
                )
        )
    }

    private func permissionActionButton(
        stepNumber: Int,
        title: String,
        action: @escaping () -> Void
    ) -> some View {
        let icon = ["Open Settings", "Show Guide"].contains(title) ? "arrow.up.right" : "hand.tap.fill"
        let buttonID = "permission-\(stepNumber)"

        return self.onboardingPillButton(
            configuration: OnboardingPillButtonConfiguration(
                title: title,
                systemImage: icon,
                tone: .primary,
                width: 132,
                height: 36,
                fontSize: 12,
                iconSize: 10,
                isHovered: self.hoveredPermissionButtonID == buttonID,
                isEnabled: true
            ),
            action: action
        ) { isHovered in
            self.setHoveredPermissionButton(isHovered ? buttonID : nil)
        }
    }

    private func handleMicrophoneAction() {
        if self.asr.micStatus == .notDetermined {
            self.asr.requestMicAccess()
        } else {
            self.asr.openSystemSettingsForMic()
        }
    }

    // MARK: - How to Dictate

    private var howToDictateStep: some View {
        self.onboardingPage {
            self.pageTitle("Dictate anywhere", subtitle: self.dictationSummary)

            self.howToDictateCard
                .frame(width: 560)
        } footer: {
            self.cinematicFooter(
                continueTitle: "Finish",
                canContinue: self.canFinish,
                continueAction: { self.finish() }
            )
        }
    }

    /// The first primary dictation shortcut, one entry per physical key, e.g. ["Right ⌥"] or ["⌘", "⇧", "D"].
    private var shortcutKeys: [String] {
        guard let shortcut = self.settings.primaryDictationShortcuts.first else { return [] }
        return shortcut.displayString
            .components(separatedBy: " + ")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private var shortcutName: String {
        let keys = self.shortcutKeys
        return keys.isEmpty ? "your shortcut" : keys.joined(separator: " + ")
    }

    private var dictationSummary: String {
        self.shortcutKeys.isEmpty
            ? "Set a dictation shortcut, then use it in any app where you can type."
            : "Your shortcut works in any app where you can type."
    }

    private var dictationInstructionLines: [String] {
        let shortcut = self.shortcutName
        let stopLine = "Roger That pastes what you said where your cursor is."
        switch self.settings.hotkeyMode {
        case .toggle:
            return [
                "Click where you want to type, in any app.",
                "Press \(shortcut) once and start speaking.",
                "Press \(shortcut) again to stop. \(stopLine)",
            ]
        case .hold:
            return [
                "Click where you want to type, in any app.",
                "Hold \(shortcut) down while you speak.",
                "Let go to stop. \(stopLine)",
            ]
        case .automatic:
            return [
                "Click where you want to type, in any app.",
                "Tap \(shortcut) once, or hold it down, and start speaking.",
                "Tap it again, or let go, to stop. \(stopLine)",
            ]
        }
    }

    private var howToDictateCard: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)

        return VStack(spacing: 14) {
            HStack {
                Spacer()
                self.inlineButton(
                    id: "change-shortcut",
                    title: self.isRecordingPrimaryShortcut ? "Cancel" : (self.shortcutKeys.isEmpty ? "Set" : "Change"),
                    systemImage: nil,
                    tone: .secondary,
                    width: 72,
                    height: 32,
                    isEnabled: !self.isDictating
                ) {
                    self.togglePrimaryShortcutRecording()
                }
                .accessibilityLabel(self.isRecordingPrimaryShortcut ? "Cancel shortcut change" : "Change dictation shortcut")
            }
            .frame(height: 0)
            .offset(y: 8)

            OnboardingShortcutKeycapRow(
                keys: self.shortcutKeys,
                isListening: self.asr.isRunning,
                isRecordingShortcut: self.isRecordingPrimaryShortcut
            )
            .padding(.top, 10)

            if self.isRecordingPrimaryShortcut {
                Text(self.shortcutRecordingHint)
                    .font(self.theme.typography.captionStrong)
                    .foregroundStyle(self.shortcutRecordingMessage == nil ? FluidOnboardingLandingColors.blue : Color.orange.opacity(0.92))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }

            self.dictationInstructions
                .padding(.top, 2)

            if self.isModelReady {
                self.tryoutEditor
            } else {
                self.modelPreparationPanel
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 18)
        .background(
            shape
                .fill(Color.white.opacity(0.040))
                .overlay(shape.stroke(Color.white.opacity(0.11), lineWidth: 1))
                .overlay(
                    shape.stroke(
                        FluidOnboardingLandingColors.blue.opacity(self.asr.isRunning ? 0.30 : 0.12),
                        lineWidth: self.asr.isRunning ? 1.3 : 1
                    )
                )
        )
    }

    private var shortcutRecordingHint: String {
        if let message = self.shortcutRecordingMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
            return message
        }
        return "Press the keys you want to use for dictation."
    }

    private var dictationInstructions: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(self.dictationInstructionLines.enumerated()), id: \.offset) { index, line in
                HStack(spacing: 10) {
                    Text("\(index + 1)")
                        .font(.fluidSystem(size: 11, weight: .bold))
                        .foregroundStyle(FluidOnboardingLandingColors.blue)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(FluidOnboardingLandingColors.blue.opacity(0.12)))

                    Text(line)
                        .font(.fluidSystem(size: 13, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.72))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
    }

    private var tryoutText: Binding<String> {
        Binding(
            get: { self.asr.finalText },
            set: { self.asr.finalText = $0 }
        )
    }

    private var hasTryoutText: Bool {
        !self.asr.finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var tryoutPlaceholder: String {
        if self.asr.isRunning {
            return "Listening..."
        }
        let action = self.settings.hotkeyMode == .hold ? "hold" : "press"
        return "Try it here: click this box, \(action) \(self.shortcutName) and say something."
    }

    private var tryoutEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                TextEditor(text: self.tryoutText)
                    .font(self.theme.typography.bodyStrong)
                    .foregroundStyle(.white)
                    .frame(height: 96)
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.white.opacity(self.asr.isRunning ? 0.075 : 0.045))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(
                                        self.asr.isRunning ? FluidOnboardingLandingColors.blue.opacity(0.46) : Color.white.opacity(0.08),
                                        lineWidth: self.asr.isRunning ? 1.4 : 1
                                    )
                            )
                    )
                    .scrollContentBackground(.hidden)
                    .focused(self.$isTryoutEditorFocused)
                    .accessibilityLabel("Dictation practice box")

                if !self.hasTryoutText, !self.isTryoutEditorFocused || self.asr.isRunning {
                    // The editor's font and text origin (its padding, plus the 5 points a text view
                    // keeps beside each line), so the caret stands at the start of the placeholder.
                    Text(self.tryoutPlaceholder)
                        .font(self.theme.typography.bodyStrong)
                        .foregroundStyle(Color.white.opacity(0.38))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 15)
                        .padding(.top, 10)
                        .allowsHitTesting(false)
                }
            }

            if self.settings.onboardingPlaygroundValidated, self.hasTryoutText {
                Label("It works. Use the same shortcut in any app.", systemImage: "checkmark.circle.fill")
                    .font(self.theme.typography.captionStrong)
                    .foregroundStyle(Color.green.opacity(0.92))
            } else {
                Text("Not sure what to say? Try “Remind me to send the notes before five.”")
                    .font(self.theme.typography.captionStrong)
                    .foregroundStyle(Color.white.opacity(0.44))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
        }
        .padding(.horizontal, 2)
    }

    private func togglePrimaryShortcutRecording() {
        guard !self.isDictating else { return }
        if self.isRecordingPrimaryShortcut {
            self.activeShortcutRecordingTarget = nil
            self.shortcutRecordingMessage = nil
        } else {
            self.shortcutRecordingMessage = nil
            self.activeShortcutRecordingTarget = .primaryDictation(.replace(0))
        }
    }

    // MARK: - Voice Engine Preparation

    private var speechModel: SettingsStore.SpeechModel {
        self.settings.selectedSpeechModel
    }

    private var isModelReady: Bool {
        self.asr.isAsrReady
    }

    private var isModelPreparationRunning: Bool {
        self.modelPreparationTask != nil
            || self.asr.hasActiveModelPreparation
            || self.asr.isDownloadingModel
            || self.asr.isLoadingModel
    }

    /// Set only once preparation has stopped without a loaded model, so Try Again never races a running task.
    private var modelPreparationFailure: String? {
        guard !self.isModelReady, !self.isModelPreparationRunning else { return nil }
        return self.modelPreparationError
    }

    private var modelDownloadFraction: Double? {
        guard self.asr.modelPreparationPhase == .downloading else { return nil }
        return self.asr.downloadProgress
    }

    /// The engine reports its load after each piece, which on a first run is every ten seconds or so. In between the
    /// bar creeps a little further, slower the longer the next report takes; it never goes back, and only a report
    /// brings it to the end.
    private func shownModelLoadFraction(at date: Date) -> Double? {
        guard let anchor = self.modelLoadAnchor else { return nil }
        let room = max(0, min(0.2, 0.97 - anchor.fraction))
        let waited = max(0, date.timeIntervalSince(anchor.date))
        return anchor.fraction + room * (1 - exp(-waited / 8))
    }

    /// App-hosted test runs start on a fresh defaults domain, which opens onboarding; they must not download a model.
    private static var isHostingTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    /// Downloads and loads the selected voice engine while the user goes through the other pages.
    /// The task is deliberately not cancelled when onboarding closes, so the engine is ready afterwards.
    private func prepareSpeechModelInBackground() {
        guard self.modelPreparationTask == nil, !Self.isHostingTests else { return }
        self.modelPreparationError = nil
        self.modelPreparationTask = Task { @MainActor in
            defer { self.modelPreparationTask = nil }
            await AudioStartupGate.shared.scheduleOpenAfterInitialUISettled()
            await AudioStartupGate.shared.waitUntilOpen()
            await self.asr.checkIfModelsExistAsync()
            guard !self.asr.isAsrReady else { return }

            let model = self.settings.selectedSpeechModel
            DebugLogger.shared.info("Preparing \(model.displayName) during onboarding", source: "OnboardingFlowView")
            do {
                try await self.asr.ensureAsrReady()
            } catch is CancellationError {
                DebugLogger.shared.info("Onboarding setup of \(model.displayName) was cancelled", source: "OnboardingFlowView")
            } catch {
                DebugLogger.shared.error("Onboarding setup of \(model.displayName) failed: \(error)", source: "OnboardingFlowView")
                self.modelPreparationError = error.localizedDescription
                return
            }
            if !self.asr.isAsrReady {
                self.modelPreparationError = "Setup stopped before \(model.displayName) was ready."
            }
        }
    }

    private var modelPreparationPanel: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

        return VStack(alignment: .leading, spacing: 10) {
            if let failure = self.modelPreparationFailure {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.fluidSystem(size: 13, weight: .bold))
                        .foregroundStyle(Color.orange.opacity(0.92))

                    Text("\(self.speechModel.displayName) couldn't be set up")
                        .font(.fluidSystem(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                }

                Text(failure)
                    .font(.fluidSystem(size: 12, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.55))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                self.inlineButton(
                    id: "retry-model",
                    title: "Try Again",
                    systemImage: "arrow.clockwise",
                    tone: .primary,
                    width: 124
                ) {
                    self.prepareSpeechModelInBackground()
                }
            } else if self.modelLoadAnchor != nil {
                // Redrawn between the engine's reports, so the load bar and its percentage keep moving.
                TimelineView(.periodic(from: .now, by: 0.25)) { timeline in
                    self.modelPreparationProgress(loadFraction: self.shownModelLoadFraction(at: timeline.date))
                }
            } else {
                self.modelPreparationProgress(loadFraction: nil)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 116, alignment: .topLeading)
        .background(
            shape
                .fill(Color.white.opacity(0.045))
                .overlay(shape.stroke(Color.white.opacity(0.08), lineWidth: 1))
        )
        .padding(.horizontal, 2)
        .accessibilityElement(children: .contain)
    }

    /// - Parameter loadFraction: how far the engine load is shown to be; nil while downloading and for engines
    ///   that don't report their load.
    private func modelPreparationProgress(loadFraction: Double?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)

                Text("Getting \(self.speechModel.displayName) ready")
                    .font(.fluidSystem(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)

                Spacer(minLength: 8)

                Text(loadFraction.map { ASRService.loadingStatusText(fraction: $0) } ?? self.asr.modelPreparationStatusText)
                    .font(self.theme.typography.captionStrong)
                    .foregroundStyle(Color.white.opacity(0.56))
                    .lineLimit(1)
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }

            if let fraction = self.modelDownloadFraction ?? loadFraction {
                ProgressView(value: fraction)
                    .tint(FluidOnboardingLandingColors.blue)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(FluidOnboardingLandingColors.blue)
            }

            Text(self.modelPreparationHint)
                .font(.fluidSystem(size: 12, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.48))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var modelPreparationHint: String {
        let wait = "You can try dictation here as soon as it's ready."
        if self.asr.modelsExistOnDisk {
            return "Loading the voice engine into memory. \(wait)"
        }
        return "A one-time download of \(self.speechModel.downloadSize) that stays on this Mac. \(wait)"
    }

    // MARK: - Navigation

    private func goBack() {
        self.activeShortcutRecordingTarget = nil
        self.shortcutRecordingMessage = nil
        self.currentStep = max(OnboardingStep.welcome.rawValue, self.step.rawValue - 1)
    }

    private func goNext() {
        self.activeShortcutRecordingTarget = nil
        self.shortcutRecordingMessage = nil
        self.currentStep = min(OnboardingStep.howToDictate.rawValue, self.step.rawValue + 1)
    }

    private func finish() {
        guard self.canFinish else { return }
        if !self.settings.onboardingPlaygroundValidated {
            self.settings.onboardingPlaygroundSkipped = true
        }
        self.activeShortcutRecordingTarget = nil
        self.shortcutRecordingMessage = nil
        self.finishOnboarding()
    }
}

// MARK: - Microphone Setup

private extension OnboardingFlowView {
    var orderedOnboardingInputDevices: [AudioDevice.Device] {
        let devicesByUID = Dictionary(
            self.onboardingInputDevices.map { ($0.uid, $0) },
            uniquingKeysWith: { current, _ in current }
        )
        var ordered = self.settings.microphonePriority.compactMap { devicesByUID[$0.uid] }
        let knownUIDs = Set(ordered.map(\.uid))
        ordered.append(contentsOf: self.onboardingInputDevices.filter { !knownUIDs.contains($0.uid) })
        return ordered
    }

    func refreshOnboardingMicrophoneAuthorization() {
        Task { @MainActor in
            await AudioStartupGate.shared.scheduleOpenAfterInitialUISettled()
            await AudioStartupGate.shared.waitUntilOpen()
            guard self.isOnboardingFlowVisible else { return }

            self.asr.micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            if self.step == .permissions, self.isMicrophoneReady {
                self.refreshOnboardingMicrophones(startPreview: true)
            }
        }
    }

    func refreshOnboardingMicrophones(startPreview: Bool) {
        guard self.isOnboardingFlowVisible else { return }
        self.onboardingMicrophoneRefreshGeneration &+= 1
        let generation = self.onboardingMicrophoneRefreshGeneration
        let suppressedUIDs = self.settings.suppressedMicrophoneUIDs

        Task { @MainActor in
            await AudioStartupGate.shared.scheduleOpenAfterInitialUISettled()
            await AudioStartupGate.shared.waitUntilOpen()
            guard generation == self.onboardingMicrophoneRefreshGeneration,
                  self.isOnboardingFlowVisible,
                  self.step == .permissions,
                  self.isMicrophoneReady
            else { return }

            DispatchQueue.global(qos: .userInitiated).async {
                let inputs = AudioDevice.listInputDevicesRefreshingLiveness()
                let defaultInputUID = AudioDevice.getDefaultInputDevice()?.uid
                let usableInputs = inputs.filter { device in
                    suppressedUIDs.contains(device.uid) == false && AudioDevice.isInputDeviceUsable(device)
                }

                DispatchQueue.main.async {
                    guard generation == self.onboardingMicrophoneRefreshGeneration,
                          self.isOnboardingFlowVisible,
                          self.step == .permissions,
                          self.isMicrophoneReady
                    else { return }

                    let selectedInput = self.appServices.microphonePreferenceCoordinator
                        .reconcileMicrophoneSelection(
                            availableInputs: inputs,
                            defaultInputUID: defaultInputUID
                        )
                    self.onboardingInputDevices = usableInputs
                    self.hasLoadedOnboardingInputDevices = true
                    self.selectedOnboardingInputUID = selectedInput?.uid ?? usableInputs.first?.uid ?? ""

                    if startPreview {
                        self.startOnboardingMicrophonePreviewIfNeeded()
                    }
                }
            }
        }
    }

    func selectOnboardingMicrophone(uid: String) {
        guard let device = self.onboardingInputDevices.first(where: { $0.uid == uid }) else {
            return
        }

        self.settings.recordInputDeviceSelection(device.uid, name: device.name)
        self.selectedOnboardingInputUID = device.uid
        self.onboardingMicrophoneLevel = 0
        self.lastOnboardingMicrophoneLevelUpdate = 0
        self.startOnboardingMicrophonePreviewIfNeeded(forceRestart: true)
    }

    func startOnboardingMicrophonePreviewIfNeeded(forceRestart: Bool = false) {
        guard self.step == .permissions,
              self.isOnboardingFlowVisible,
              self.isMicrophoneReady,
              self.selectedOnboardingInputUID.isEmpty == false
        else { return }
        if forceRestart == false,
           self.previewedOnboardingInputUID == self.selectedOnboardingInputUID,
           self.asr.isMicrophonePreviewActive || self.microphonePreviewTask != nil
        {
            return
        }

        let selectedUID = self.selectedOnboardingInputUID
        self.microphonePreviewGeneration &+= 1
        let generation = self.microphonePreviewGeneration
        self.microphonePreviewTask?.cancel()
        self.previewedOnboardingInputUID = selectedUID
        self.microphonePreviewTask = Task { @MainActor in
            await self.asr.stopMicrophonePreview(retainPreparedCapture: false)
            guard generation == self.microphonePreviewGeneration,
                  Task.isCancelled == false,
                  self.step == .permissions,
                  self.isMicrophoneReady,
                  self.selectedOnboardingInputUID == selectedUID
            else {
                if generation == self.microphonePreviewGeneration {
                    self.microphonePreviewTask = nil
                }
                return
            }

            await self.asr.startMicrophonePreview()
            guard generation == self.microphonePreviewGeneration,
                  Task.isCancelled == false,
                  self.step == .permissions,
                  self.selectedOnboardingInputUID == selectedUID
            else {
                if generation == self.microphonePreviewGeneration {
                    await self.asr.stopMicrophonePreview()
                    self.microphonePreviewTask = nil
                }
                return
            }
            if self.asr.isMicrophonePreviewActive == false {
                self.previewedOnboardingInputUID = nil
            }
            self.microphonePreviewTask = nil
        }
    }

    func stopOnboardingMicrophonePreview() {
        self.microphonePreviewGeneration &+= 1
        let generation = self.microphonePreviewGeneration
        self.microphonePreviewTask?.cancel()
        self.microphonePreviewTask = Task { @MainActor in
            await self.asr.stopMicrophonePreview()
            guard generation == self.microphonePreviewGeneration else { return }
            self.onboardingMicrophoneLevel = 0
            self.lastOnboardingMicrophoneLevelUpdate = 0
            self.previewedOnboardingInputUID = nil
            self.microphonePreviewTask = nil
        }
    }

    func suspendOnboardingMicrophonePreviewForDictation() {
        self.microphonePreviewGeneration &+= 1
        self.microphonePreviewTask?.cancel()
        self.microphonePreviewTask = nil
        self.onboardingMicrophoneLevel = 0
        self.lastOnboardingMicrophoneLevelUpdate = 0
        self.previewedOnboardingInputUID = nil
    }
}

/// The dictation shortcut drawn as keyboard keys, pressed and lit while dictation runs.
private struct OnboardingShortcutKeycapRow: View {
    let keys: [String]
    let isListening: Bool
    let isRecordingShortcut: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPressed = false
    @State private var isGlowActive = false
    @State private var animationRevision = 0

    var body: some View {
        HStack(spacing: 10) {
            if self.keys.isEmpty {
                OnboardingShortcutKeycap(text: "Not set", isPressed: false, isListening: self.isRecordingShortcut)
            } else {
                ForEach(Array(self.keys.enumerated()), id: \.offset) { index, key in
                    if index > 0 {
                        Text("+")
                            .font(.fluidSystem(size: 18, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.42))
                    }
                    OnboardingShortcutKeycap(
                        text: key,
                        isPressed: self.isPressed,
                        isListening: self.isGlowActive || self.isRecordingShortcut
                    )
                }
            }
        }
        .opacity(self.isRecordingShortcut ? 0.62 : 1)
        .frame(maxWidth: .infinity)
        .onAppear {
            self.isGlowActive = self.isListening
        }
        .onChange(of: self.isListening) { _, isListening in
            self.animateKeyToggle(to: isListening)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            self.keys.isEmpty ? "No dictation shortcut set" : "Dictation shortcut \(self.keys.joined(separator: " plus "))"
        )
    }

    private func animateKeyToggle(to isListening: Bool) {
        self.animationRevision += 1
        let revision = self.animationRevision

        if self.reduceMotion {
            self.isPressed = false
            self.isGlowActive = isListening
            return
        }

        withAnimation(.easeOut(duration: 0.055)) {
            self.isPressed = true
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.11) {
            guard self.animationRevision == revision else { return }
            withAnimation(.spring(response: 0.18, dampingFraction: 0.72, blendDuration: 0.02)) {
                self.isPressed = false
                self.isGlowActive = isListening
            }
        }
    }
}

/// The microphone choice and its live input level, sized to sit at the end of the permission card.
private struct OnboardingMicrophonePicker: View {
    static let width: CGFloat = 220

    let devices: [AudioDevice.Device]
    let selectedUID: String
    let level: CGFloat
    let onSelect: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var clampedLevel: CGFloat {
        min(max(self.level, 0), 1)
    }

    var body: some View {
        VStack(spacing: 9) {
            FluidDropdownPicker(
                "Input microphone",
                selectedTitle: self.devices.first(where: { $0.uid == self.selectedUID })?.name ?? "Choose microphone",
                selection: Binding(
                    get: { self.selectedUID },
                    set: self.onSelect
                )
            ) {
                ForEach(self.devices) { device in
                    Text(device.name).tag(device.uid)
                }
            }
            .fluidDropdownStyle(fillsWidth: true)
            .lineLimit(1)
            .truncationMode(.tail)
            .tint(.white)
            .accessibilityHint("Moves the selected microphone to first in Roger That priority")

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.10))

                    Capsule()
                        .fill(FluidOnboardingLandingColors.blue)
                        .frame(width: proxy.size.width * self.clampedLevel)
                }
            }
            .frame(height: 3)
            .padding(.horizontal, 2)
            .animation(self.reduceMotion ? nil : .linear(duration: 0.08), value: self.clampedLevel)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Microphone input level")
            .accessibilityValue("\(Int((self.clampedLevel * 100).rounded())) percent")
        }
        .frame(width: Self.width)
        // Until the device list arrives there is nothing to choose; the space is held either way.
        .opacity(self.devices.isEmpty ? 0 : 1)
        .allowsHitTesting(!self.devices.isEmpty)
        .accessibilityHidden(self.devices.isEmpty)
    }
}
