//
//  ContentView.swift
//  fluid
//
//  Created by Barathwaj Anandan on 7/30/25.
//

import AppKit
import AVFoundation
import Combine
import CoreAudio
import CoreGraphics
import Security
import SwiftUI

enum PrimaryDictationShortcutEdit: Hashable {
    case add
    case replace(Int)

    var replacementIndex: Int? {
        if case let .replace(index) = self { return index }
        return nil
    }
}

enum ShortcutRecordingTarget: Hashable {
    case primaryDictation(PrimaryDictationShortcutEdit)
    case cancel
    case pasteLast

    var title: String {
        switch self {
        case .primaryDictation:
            return "Primary Dictation Shortcut"
        case .cancel:
            return "Cancel Recording"
        case .pasteLast:
            return "Paste Last Transcription"
        }
    }

    var enablesFeatureOnAssignment: Bool {
        switch self {
        case .pasteLast:
            return true
        case .primaryDictation, .cancel:
            return false
        }
    }

    var allowsMouseShortcut: Bool {
        switch self {
        case .primaryDictation, .pasteLast:
            return true
        case .cancel:
            return false
        }
    }

    var isPrimaryDictation: Bool {
        if case .primaryDictation = self { return true }
        return false
    }

    var primaryDictationReplacementIndex: Int? {
        if case let .primaryDictation(edit) = self {
            return edit.replacementIndex
        }
        return nil
    }
}

// MARK: - Minimal FluidAudio ASR Service (finalized text, macOS)

// Removed deprecated inline service and model

// swiftlint:disable type_body_length
struct ContentView: View {
    private enum ActiveRecordingMode: String {
        case none
        case dictate
    }

    enum DictationOutputRoute: String {
        case normal
        case onboardingSandbox
        case cancelled

        var isSandboxed: Bool { self == .onboardingSandbox }
        var deliversText: Bool { self == .normal }
        var publishesEditorResult: Bool { self != .cancelled }
    }

    @EnvironmentObject private var appServices: AppServices
    @StateObject private var mouseTracker = MousePositionTracker()
    @EnvironmentObject private var menuBarManager: MenuBarManager
    @ObservedObject private var settings = SettingsStore.shared

    /// Computed properties to access shared services from AppServices container
    /// This maintains backward compatibility with the existing code while
    /// removing the duplicate service instances that cause startup crashes.
    private var asr: ASRService {
        self.appServices.asr
    }

    private var audioObserver: AudioHardwareObserver {
        self.appServices.audioObserver
    }

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @State private var hotkeyManager: GlobalHotkeyManager? = nil
    @State private var hotkeyManagerInitialized: Bool = false
    @State private var processingDictationLifecycleID: UInt64?
    @State private var cancelledOutputLifecycleID: UInt64?

    @State private var appear = false
    @State private var accessibilityEnabled = false
    @State private var primaryDictationShortcuts: [HotkeyShortcut] = SettingsStore.shared.primaryDictationShortcuts
    @State private var cancelRecordingHotkeyShortcut: HotkeyShortcut? = SettingsStore.shared.cancelRecordingHotkeyShortcut
    @State private var pasteLastTranscriptionHotkeyShortcut: HotkeyShortcut? = SettingsStore.shared.pasteLastTranscriptionHotkeyShortcut
    @State private var isPasteLastTranscriptionShortcutEnabled: Bool = SettingsStore.shared.pasteLastTranscriptionShortcutEnabled
    @State private var activeRecordingMode: ActiveRecordingMode = .none
    @State private var activeShortcutRecordingTarget: ShortcutRecordingTarget? = nil
    @State private var currentRecordingModifierKeyCodes: Set<UInt16> = []
    @State private var pendingModifierKeyCodes: Set<UInt16> = []
    @State private var pendingModifierFlags: NSEvent.ModifierFlags = []
    @State private var pendingModifierKeyCode: UInt16?
    @State private var pendingModifierOnly = false
    @State private var shortcutRecordingMessage: String? = nil
    @State private var shortcutCaptureMonitor: Any?
    @FocusState private var isTranscriptionFocused: Bool

    @State private var selectedSidebarItem: SidebarItem?
    @State private var previousSidebarItem: SidebarItem? = nil // Track previous for mode transitions
    @State private var settingsNavigation = SettingsNavigationState()
    @State private var settingsSearchQuery = ""
    @State private var settingsSearchScrollRequest = 0
    /// A settings row chosen from the sidebar search, highlighted like a settings
    /// search match until the user searches or leaves settings.
    @State private var settingsRevealTarget: SettingsSearchTarget?
    @ObservedObject private var appSearch = AppSearchService.shared
    @State private var appSearchCursor: AppSearchHit.Target?
    /// A dictionary, vocabulary or punctuation row chosen from the sidebar
    /// search. The screen it belongs to opens that row and clears this.
    @State private var appSearchRevealTarget: AppSearchHit.Target?
    @State private var appSearchExpanded: Set<AppSearchKind> = []

    @State private var isSettingsEntryHovered = false
    @State private var isSettingsBackHovered = false
    @FocusState private var isSettingsSearchFocused: Bool
    @State private var playgroundUsed: Bool = SettingsStore.shared.playgroundUsed
    @State private var recordingAppInfo: (name: String, bundleId: String, windowTitle: String)? = nil
    @State private var recordingPrecedingText: String = ""
    @State private var recordingFocusTarget: TypingService.CapturedFocusTarget? = nil

    // Audio Settings Tab State
    @State private var visualizerNoiseThreshold: Double = SettingsStore.shared.visualizerNoiseThreshold
    @State private var inputDevices: [AudioDevice.Device] = []
    @State private var outputDevices: [AudioDevice.Device] = []
    // Populated by gated audio initialization; querying Core Audio while SwiftUI
    // constructs this view can race AttributeGraph metadata processing.
    @State private var selectedInputUID: String = ""
    @State private var selectedOutputUID: String = SettingsStore.shared.preferredOutputDeviceUID ?? ""

    @State private var enableDebugLogs: Bool = SettingsStore.shared.enableDebugLogs
    @State private var hotkeyMode: HotkeyActivationMode = SettingsStore.shared.hotkeyMode
    @State private var enableStreamingPreview: Bool = SettingsStore.shared.enableStreamingPreview
    @State private var copyToClipboard: Bool = SettingsStore.shared.copyTranscriptionToClipboard

    // Preferences Tab State
    @State private var launchAtStartup: Bool = SettingsStore.shared.launchAtStartup
    @State private var showInDock: Bool = SettingsStore.shared.showInDock
    @State private var showRestartPrompt: Bool = false
    @State private var didOpenAccessibilityPane: Bool = false
    @State private var accessibilityPollingTask: Task<Void, Never>?
    @State private var accessibilityGuidePanel: NSPanel?
    @State private var accessibilityGuideMonitorTask: Task<Void, Never>?
    @State private var accessibilityGuideRequestID: UUID?
    @State private var overlayLifecycleID: UInt64 = 0
    @State private var spokenSendAutoStopTask: Task<Void, Never>?
    @State private var spokenSendAutoStopTriggered = false
    @State private var spokenSendArming = SpokenSendArmingState()
    @State private var spokenSendCountdownStartedAt: TimeInterval?
    @State private var spokenSendLastVoiceActivityAt: TimeInterval = 0
    @State private var spokenSendVoiceActivityCancellable: AnyCancellable?

    private var isRecordingAnyShortcutCapture: Bool {
        self.activeShortcutRecordingTarget != nil
    }

    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var toolbarTrailingInset: CGFloat = 80

    var body: some View {
        self.appBody
    }

    private var appBody: some View {
        let layout = AnyView(
            Group {
                if self.settings.shouldShowOnboarding {
                    self.onboardingOnlyView
                } else {
                    NavigationSplitView(columnVisibility: self.$columnVisibility) {
                        self.sidebarContent
                            .frame(minWidth: 264, maxWidth: 360)
                            .navigationSplitViewColumnWidth(min: 264, ideal: 300, max: 360)
                            .toolbar(removing: .sidebarToggle)
                    } detail: {
                        self.detailView
                            .onGeometryChange(for: CGFloat.self) { geometry in
                                (geometry.size.width * 0.1).rounded()
                            } action: { inset in
                                self.toolbarTrailingInset = inset
                            }
                    }
                    .navigationSplitViewStyle(.balanced)
                }
            }
        )

        let tracked = layout.withMouseTracking(self.mouseTracker)
        let env = tracked.environmentObject(self.mouseTracker)
        let nav = env.onChange(of: self.menuBarManager.requestedNavigationDestination) { _, destination in
            self.handleMenuBarNavigation(destination)
        }
        let sized = nav.fluidWindowSizing(self.windowSizing)

        let observed = self.applyShortcutStateChanges(to: sized)
        let withToolbar = self.applyMainWindowToolbar(to: observed)

        return withToolbar
            .environment(\.fluidToolbarTrailingInset, self.toolbarTrailingInset)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                self.refreshAccessibilityPermissionState()
            }
            .onReceive(NotificationCenter.default.publisher(for: .openCustomDictionaryFromVoiceEngine)) { _ in
                self.navigateToApp(.customDictionary)
            }
            .onReceive(NotificationCenter.default.publisher(for: .appNavigationRequested)) { _ in
                self.handlePendingAppNavigation()
            }
            // Local UI diagnostics, same defaults gate as GlobalHotkeyManager+DebugTrigger.
            .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.FluidApp.debug.toggleSidebar"))) { _ in
                guard UserDefaults.standard.bool(forKey: "FluidDebugRemoteToggleEnabled") else { return }
                self.toggleSidebar()
            }
            .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.FluidApp.debug.openSettings"))) { _ in
                guard UserDefaults.standard.bool(forKey: "FluidDebugRemoteToggleEnabled") else { return }
                self.menuBarManager.openPreferencesFromUI()
            }
            .onReceive(NotificationCenter.default.publisher(for: .settingsBackupDidRestore)) { _ in
                self.reloadSettingsStateAfterBackupRestore()
            }
            .onReceive(self.asr.$partialTranscription) { text in
                self.handleSpokenSendPartialTranscription(text)
            }
            .overlay(alignment: .center) {}
            .alert(
                self.asr.errorTitle,
                isPresented: Binding(
                    get: { self.asr.showError },
                    set: { self.asr.showError = $0 }
                )
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(self.asr.errorMessage)
            }
            .onChange(of: self.audioObserver.changeTick) { _, _ in
                // Hardware change detected → refresh device lists
                self.refreshDevices()

                if let sysOut = AudioDevice.getDefaultOutputDevice()?.uid {
                    self.selectedOutputUID = sysOut
                }
            }
            .onChange(of: self.audioObserver.inputAvailabilityTick) { _, _ in
                self.refreshInputDevices()
            }
            .onDisappear {
                Task { await self.asr.stopWithoutTranscription() }
                // Note: Overlay lifecycle is now managed by MenuBarManager
                // Note: NotchContentState handlers capture self (a struct value copy) and are
                // intentionally kept alive so the overlay remains fully functional when the
                // settings window is closed. No retain cycle risk since ContentView is a value type.

                // Stop accessibility polling
                self.finishAccessibilityPermissionFlow()
                self.removeShortcutCaptureMonitor()
            }
            .onChange(of: self.primaryDictationShortcuts) { _, newValue in
                SettingsStore.shared.primaryDictationShortcuts = newValue
                let storedShortcuts = SettingsStore.shared.primaryDictationShortcuts
                if storedShortcuts != newValue {
                    self.primaryDictationShortcuts = storedShortcuts
                    return
                }

                let display = storedShortcuts.map(\.displayString).joined(separator: ", ")
                DebugLogger.shared.debug("Primary dictation shortcuts changed to \(display)", source: "ContentView")
                self.hotkeyManager?.updatePrimaryShortcuts(storedShortcuts)

                // Update initialization status after shortcut change
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.hotkeyManagerInitialized = self.hotkeyManager?.validateEventTapHealth() ?? false
                    DebugLogger.shared.debug(
                        "Hotkey manager initialized: \(self.hotkeyManagerInitialized)",
                        source: "ContentView"
                    )
                }
            }
            .onChange(of: self.selectedSidebarItem) { _, newValue in
                self.handleModeTransition(from: self.previousSidebarItem, to: newValue)
                self.previousSidebarItem = newValue
            }
    }

    private func applyShortcutStateChanges<Content: View>(to view: Content) -> some View {
        view
            .onAppear {
                self.handleContentAppear()
            }
            .onChange(of: self.accessibilityEnabled) { _, enabled in
                if enabled {
                    self.finishAccessibilityPermissionFlow()
                }

                if enabled && self.hotkeyManager != nil && !self.hotkeyManagerInitialized {
                    DebugLogger.shared.debug("Accessibility enabled, reinitializing hotkey manager", source: "ContentView")
                    self.hotkeyManager?.reinitialize()
                    // The app is not relaunched after the grant, so report the new tap once it is up.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        self.hotkeyManagerInitialized = self.hotkeyManager?.validateEventTapHealth() ?? false
                        DebugLogger.shared.debug(
                            "Hotkey manager initialized after accessibility grant: \(self.hotkeyManagerInitialized)",
                            source: "ContentView"
                        )
                    }
                }
            }
            .onChange(of: self.activeShortcutRecordingTarget) { _, _ in
                self.hotkeyManager?.resetModifierOnlyShortcutTracking()
            }
            .onChange(of: self.cancelRecordingHotkeyShortcut) { _, newValue in
                SettingsStore.shared.cancelRecordingHotkeyShortcut = newValue
            }
            .onChange(of: self.pasteLastTranscriptionHotkeyShortcut) { _, newValue in
                SettingsStore.shared.pasteLastTranscriptionHotkeyShortcut = newValue
                self.hotkeyManager?.refreshMouseShortcutTapIfNeeded()
            }
            .onChange(of: self.isPasteLastTranscriptionShortcutEnabled) { newValue in
                self.handlePasteLastTranscriptionShortcutEnabledChange(newValue)
            }
    }

    private func handlePasteLastTranscriptionShortcutEnabledChange(_ isEnabled: Bool) {
        SettingsStore.shared.pasteLastTranscriptionShortcutEnabled = isEnabled
        self.hotkeyManager?.refreshMouseShortcutTapIfNeeded()
        if !isEnabled, self.activeShortcutRecordingTarget == .pasteLast {
            self.clearShortcutRecordingMode()
        }
    }

    private func handleContentAppear() {
        self.appear = true
        self.refreshAccessibilityPermissionState()

        Task {
            await AudioStartupGate.shared.scheduleOpenAfterInitialUISettled()
        }

        self.handleMenuBarNavigation(self.menuBarManager.requestedNavigationDestination)

        if self.accessibilityEnabled {
            self.finishAccessibilityPermissionFlow()
        }

        if self.selectedSidebarItem == nil, !self.settingsNavigation.isPresented {
            self.selectedSidebarItem = .voiceEngine
        }
        self.handlePendingAppNavigation()

        self.menuBarManager.initializeMenuBar()
        self.scheduleDelayedAudioInitialization()
        self.startAccessibilityPolling()
        self.initializeHotkeyManagerIfNeeded()

        Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            await self.preloadASRModel()
        }

        self.installShortcutCaptureMonitor()
    }

    private func scheduleDelayedAudioInitialization() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            DebugLogger.shared.info("🚦 Startup delay complete, signaling UI ready...", source: "ContentView")
            self.appServices.signalUIReady()

            Task { @MainActor in
                await AudioStartupGate.shared.scheduleOpenAfterInitialUISettled()
                await AudioStartupGate.shared.waitUntilOpen()

                DebugLogger.shared.info("🔊 Starting gated audio initialization...", source: "ContentView")
                self.audioObserver.startObserving()
                await self.asr.initialize()
                self.menuBarManager.configure(asrService: self.appServices.asr)
                self.refreshDevices()

                if self.selectedOutputUID.isEmpty, let defOut = AudioDevice.getDefaultOutputDevice()?.uid {
                    self.selectedOutputUID = defOut
                }

                if let prefOut = SettingsStore.shared.preferredOutputDeviceUID,
                   !prefOut.isEmpty,
                   outputDevices.first(where: { $0.uid == prefOut }) != nil
                {
                    self.selectedOutputUID = prefOut
                }

                DebugLogger.shared.info("✅ Audio subsystems initialized", source: "ContentView")
            }
        }
    }

    private func installShortcutCaptureMonitor() {
        self.removeShortcutCaptureMonitor()
        self.shortcutCaptureMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { event in
            self.handleShortcutCaptureEvent(event)
        }
    }

    private func removeShortcutCaptureMonitor() {
        guard let monitor = self.shortcutCaptureMonitor else { return }
        NSEvent.removeMonitor(monitor)
        self.shortcutCaptureMonitor = nil
    }

    private func handleShortcutCaptureEvent(_ event: NSEvent) -> NSEvent? {
        let eventModifiers = event.modifierFlags.intersection(HotkeyShortcut.shortcutModifierMask)
        let isRecordingAnyShortcut = self.isRecordingAnyShortcutCapture
        let recordingTarget = self.activeShortcutRecordingTarget

        if event.type == .keyDown {
            return self.handleShortcutKeyDownEvent(event, modifiers: eventModifiers, isRecordingAnyShortcut: isRecordingAnyShortcut, recordingTarget: recordingTarget)
        } else if event.type == .flagsChanged {
            return self.handleShortcutFlagsChangedEvent(event, modifiers: eventModifiers.intersection(HotkeyShortcut.relevantModifierMask), isRecordingAnyShortcut: isRecordingAnyShortcut, recordingTarget: recordingTarget)
        } else if event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .otherMouseDown {
            return self.handleShortcutMouseDownEvent(event, modifiers: eventModifiers, isRecordingAnyShortcut: isRecordingAnyShortcut, recordingTarget: recordingTarget)
        }

        return event
    }

    private func handleShortcutKeyDownEvent(
        _ event: NSEvent,
        modifiers eventModifiers: NSEvent.ModifierFlags,
        isRecordingAnyShortcut: Bool,
        recordingTarget: ShortcutRecordingTarget?
    ) -> NSEvent? {
        guard isRecordingAnyShortcut else {
            if self.cancelRecordingHotkeyShortcut?.matches(keyCode: event.keyCode, modifiers: eventModifiers) == true,
               self.handleCancelShortcut()
            {
                return nil
            }
            self.shortcutRecordingMessage = nil
            self.resetPendingShortcutState()
            return event
        }

        let keyCode = event.keyCode
        if keyCode == 53, eventModifiers.isEmpty, recordingTarget != .cancel {
            DebugLogger.shared.debug("NSEvent monitor: Escape pressed, cancelling shortcut recording", source: "ContentView")
            self.clearShortcutRecordingMode()
            return nil
        }

        let newShortcut = HotkeyShortcut(keyCode: keyCode, modifierFlags: eventModifiers)
        if recordingTarget != .cancel, recordingTarget != .pasteLast, newShortcut.requiresModifierForRecording {
            self.shortcutRecordingMessage = "\(newShortcut.displayString) needs a modifier key"
            self.resetPendingShortcutState()
            return nil
        }
        DebugLogger.shared.debug("NSEvent monitor: Recording new shortcut: \(newShortcut.displayString)", source: "ContentView")

        if let recordingTarget,
           let conflictMessage = self.shortcutConflictMessage(for: newShortcut, target: recordingTarget)
        {
            self.shortcutRecordingMessage = conflictMessage
            self.resetPendingShortcutState()
            DebugLogger.shared.debug("NSEvent monitor: Shortcut conflict while recording: \(conflictMessage)", source: "ContentView")
            return nil
        }

        self.shortcutRecordingMessage = nil
        if let recordingTarget {
            self.assignRecordedShortcut(newShortcut, to: recordingTarget)
        }
        self.resetPendingShortcutState()
        DebugLogger.shared.debug("NSEvent monitor: Finished recording shortcut", source: "ContentView")
        return nil
    }

    private func handleShortcutMouseDownEvent(
        _ event: NSEvent,
        modifiers eventModifiers: NSEvent.ModifierFlags,
        isRecordingAnyShortcut: Bool,
        recordingTarget: ShortcutRecordingTarget?
    ) -> NSEvent? {
        guard isRecordingAnyShortcut else {
            self.shortcutRecordingMessage = nil
            self.resetPendingShortcutState()
            return event
        }

        let newShortcut = HotkeyShortcut(mouseButton: event.buttonNumber, modifierFlags: eventModifiers)
        DebugLogger.shared.debug("NSEvent monitor: Recording new mouse shortcut: \(newShortcut.displayString)", source: "ContentView")

        if newShortcut.isUnmodifiedLeftOrRightClick, let mouseButton = newShortcut.mouseButton {
            self.shortcutRecordingMessage = "\(HotkeyShortcut.mouseButtonToString(mouseButton)) needs a modifier key"
            self.resetPendingShortcutState()
            return event
        }

        if let recordingTarget,
           let conflictMessage = self.shortcutConflictMessage(for: newShortcut, target: recordingTarget)
        {
            self.shortcutRecordingMessage = conflictMessage
            self.resetPendingShortcutState()
            DebugLogger.shared.debug("NSEvent monitor: Mouse shortcut conflict while recording: \(conflictMessage)", source: "ContentView")
            return nil
        }

        self.shortcutRecordingMessage = nil
        if let recordingTarget {
            self.assignRecordedShortcut(newShortcut, to: recordingTarget)
        }
        self.resetPendingShortcutState()
        DebugLogger.shared.debug("NSEvent monitor: Finished recording mouse shortcut", source: "ContentView")
        return nil
    }

    private func handleShortcutFlagsChangedEvent(
        _ event: NSEvent,
        modifiers eventModifiers: NSEvent.ModifierFlags,
        isRecordingAnyShortcut: Bool,
        recordingTarget: ShortcutRecordingTarget?
    ) -> NSEvent? {
        guard isRecordingAnyShortcut else {
            self.shortcutRecordingMessage = nil
            self.resetPendingShortcutState()
            return event
        }

        let changedModifierFlag = HotkeyShortcut.modifierFlag(forKeyCode: event.keyCode)

        if eventModifiers.isEmpty {
            if self.pendingModifierOnly, let modifierKeyCode = pendingModifierKeyCode {
                let newShortcut = HotkeyShortcut(
                    keyCode: modifierKeyCode,
                    modifierFlags: self.pendingModifierFlags,
                    modifierKeyCodes: Array(self.pendingModifierKeyCodes)
                )
                DebugLogger.shared.debug("NSEvent monitor: Recording modifier-only shortcut: \(newShortcut.displayString)", source: "ContentView")

                if let recordingTarget,
                   let conflictMessage = self.shortcutConflictMessage(for: newShortcut, target: recordingTarget)
                {
                    self.shortcutRecordingMessage = conflictMessage
                    self.resetPendingShortcutState()
                    DebugLogger.shared.debug("NSEvent monitor: Modifier shortcut conflict while recording: \(conflictMessage)", source: "ContentView")
                    return nil
                }

                self.shortcutRecordingMessage = nil
                if let recordingTarget {
                    self.assignRecordedShortcut(newShortcut, to: recordingTarget)
                }
                self.resetPendingShortcutState()
                DebugLogger.shared.debug("NSEvent monitor: Finished recording modifier shortcut", source: "ContentView")
                return nil
            }

            self.resetPendingShortcutState()
            DebugLogger.shared.debug("NSEvent monitor: Modifiers released without recording, continuing to wait", source: "ContentView")
            return nil
        }

        if let changedModifierFlag {
            let isRelease = self.currentRecordingModifierKeyCodes.contains(event.keyCode)

            if isRelease {
                self.currentRecordingModifierKeyCodes.remove(event.keyCode)
            } else if eventModifiers.contains(changedModifierFlag) {
                self.currentRecordingModifierKeyCodes.insert(event.keyCode)
                self.pendingModifierKeyCodes.insert(event.keyCode)
                self.pendingModifierFlags = self.pendingModifierFlags.union(eventModifiers)
                self.pendingModifierKeyCode = event.keyCode
                self.pendingModifierOnly = true
                DebugLogger.shared.debug("NSEvent monitor: Modifier key pressed during recording, pending modifiers: \(self.pendingModifierFlags)", source: "ContentView")
            }
        }
        return nil
    }

    // MARK: - Mode Transition Handler

    /// Centralized handler for sidebar mode transitions to ensure proper cleanup and state management
    private func handleModeTransition(from oldValue: SidebarItem?, to newValue: SidebarItem?) {
        DebugLogger.shared.debug("Mode transition: \(String(describing: oldValue)) → \(String(describing: newValue))", source: "ContentView")

        if oldValue != newValue {
            self.clearShortcutRecordingMode()
        }

        self.menuBarManager.setOverlayMode(.dictation)
    }

    @MainActor
    private func handleMenuBarNavigation(_ destination: MenuBarNavigationDestination?) {
        guard let destination else { return }
        guard !self.settings.shouldShowOnboarding else { return }

        switch destination {
        case .microphoneSettings:
            self.openSettings(.audio)
        case .permissions:
            self.openSettings(.dictation)
        case .settings:
            self.openSettings(.general)
        case .preferences:
            self.openSettings(.general)
        }
    }

    private func handlePendingAppNavigation() {
        guard let destination = AppNavigationRouter.shared.consumePendingDestination() else { return }

        switch destination {
        case .dictationShortcuts:
            self.openSettings(.shortcuts)
        }
    }

    private func navigateToApp(_ destination: SidebarItem) {
        self.clearShortcutRecordingMode()
        self.resetSettingsSearch()
        self.settingsNavigation.leaveForApp()
        self.selectedSidebarItem = destination
    }

    private func openSettings(_ section: SettingsSection) {
        self.clearShortcutRecordingMode()
        self.resetSettingsSearch()
        self.settingsNavigation.present(section, returningTo: self.selectedSidebarItem)
    }

    private func closeSettings() {
        self.clearShortcutRecordingMode()
        self.resetSettingsSearch()
        self.selectedSidebarItem = self.settingsNavigation.dismiss()
    }

    private func resetSettingsSearch() {
        self.settingsSearchQuery = ""
        self.settingsRevealTarget = nil
        self.settingsSearchScrollRequest += 1
    }

    private func resetPendingShortcutState() {
        self.currentRecordingModifierKeyCodes = []
        self.pendingModifierKeyCodes = []
        self.pendingModifierFlags = []
        self.pendingModifierKeyCode = nil
        self.pendingModifierOnly = false
    }

    func shortcutConflictMessage(for shortcut: HotkeyShortcut, target: ShortcutRecordingTarget) -> String? {
        if target == .cancel, shortcut.isModifierOnlyShortcut {
            return "Modifier-only keys can't cancel recording. Use Esc or include a regular key."
        }
        if shortcut.isMouseShortcut {
            guard target.allowsMouseShortcut else {
                return "Mouse clicks can only be assigned to Primary Dictation or Paste Last Transcription"
            }

            if shortcut.isUnmodifiedLeftOrRightClick, let mouseButton = shortcut.mouseButton {
                return "\(HotkeyShortcut.mouseButtonToString(mouseButton)) needs a modifier key"
            }
        }

        let replacingPrimaryIndex = target.primaryDictationReplacementIndex
        for (index, configuredShortcut) in self.primaryDictationShortcuts.enumerated() where replacingPrimaryIndex != index {
            if configuredShortcut.hasSameTrigger(as: shortcut) {
                return "Duplicate with Primary Dictation Shortcut"
            }
            if shortcut.conflictsWith(configuredShortcut) {
                return "Overlaps Primary Dictation Shortcut — use a different modifier key"
            }
        }

        var configuredShortcuts: [(ShortcutRecordingTarget, HotkeyShortcut)] = []
        if self.isPasteLastTranscriptionShortcutEnabled, let shortcut = self.pasteLastTranscriptionHotkeyShortcut {
            configuredShortcuts.append((.pasteLast, shortcut))
        }
        let optionalConfiguredShortcuts: [(ShortcutRecordingTarget, HotkeyShortcut?)] = [
            (.cancel, self.cancelRecordingHotkeyShortcut),
        ]

        for (otherTarget, configuredShortcut) in configuredShortcuts where otherTarget != target {
            if configuredShortcut.hasSameTrigger(as: shortcut) {
                return "Duplicate with \(otherTarget.title)"
            }
            if shortcut.conflictsWith(configuredShortcut) {
                return "Overlaps \(otherTarget.title) — use a different modifier key"
            }
        }
        for (otherTarget, configuredShortcut) in optionalConfiguredShortcuts where otherTarget != target {
            guard let configuredShortcut else { continue }
            if configuredShortcut.hasSameTrigger(as: shortcut) {
                return "Duplicate with \(otherTarget.title)"
            }
            if shortcut.conflictsWith(configuredShortcut) {
                return "Overlaps \(otherTarget.title) — use a different modifier key"
            }
        }

        return nil
    }

    private func assignRecordedShortcut(_ shortcut: HotkeyShortcut, to target: ShortcutRecordingTarget) {
        self.applyRecordedShortcut(shortcut, to: target)
        if target.enablesFeatureOnAssignment {
            self.setShortcutTargetEnabled(true, for: target)
        }
        self.setShortcutRecording(false, for: target)
    }

    private func applyRecordedShortcut(_ shortcut: HotkeyShortcut, to target: ShortcutRecordingTarget) {
        switch target {
        case let .primaryDictation(edit):
            self.applyPrimaryDictationShortcut(shortcut, edit: edit)
        case .cancel:
            self.cancelRecordingHotkeyShortcut = shortcut
            SettingsStore.shared.cancelRecordingHotkeyShortcut = shortcut
        case .pasteLast:
            // The hotkey manager reads this shortcut directly from SettingsStore, so no manager update is needed.
            self.pasteLastTranscriptionHotkeyShortcut = shortcut
            SettingsStore.shared.pasteLastTranscriptionHotkeyShortcut = shortcut
        }
    }

    private func applyPrimaryDictationShortcut(_ shortcut: HotkeyShortcut, edit: PrimaryDictationShortcutEdit) {
        var shortcuts = self.primaryDictationShortcuts
        switch edit {
        case .add:
            shortcuts.append(shortcut)
        case let .replace(index):
            if shortcuts.indices.contains(index) {
                shortcuts[index] = shortcut
            } else {
                shortcuts.append(shortcut)
            }
        }
        self.primaryDictationShortcuts = shortcuts
    }

    private func setShortcutTargetEnabled(_ enabled: Bool, for target: ShortcutRecordingTarget) {
        switch target {
        case .pasteLast:
            self.isPasteLastTranscriptionShortcutEnabled = enabled
            SettingsStore.shared.pasteLastTranscriptionShortcutEnabled = enabled
        case .primaryDictation, .cancel:
            break
        }
    }

    private func setShortcutRecording(_ isRecording: Bool, for target: ShortcutRecordingTarget) {
        if isRecording {
            self.activeShortcutRecordingTarget = target
        } else if self.activeShortcutRecordingTarget == target {
            self.activeShortcutRecordingTarget = nil
        }
    }

    private func clearShortcutRecordingMode() {
        self.activeShortcutRecordingTarget = nil
        self.shortcutRecordingMessage = nil
        self.resetPendingShortcutState()
    }

    private var sidebarContent: some View {
        ZStack {
            // Keep both sidebars mounted so navigation feedback never waits on view construction.
            self.appSidebarView
                .opacity(self.settingsNavigation.isPresented ? 0 : 1)
                .offset(x: self.settingsNavigation.isPresented ? -self.sidebarTransitionDistance : 0)
                .allowsHitTesting(!self.settingsNavigation.isPresented)
                .accessibilityHidden(self.settingsNavigation.isPresented)

            // No flat backdrop: the settings sidebar shows the same system material as the app one.
            self.settingsSidebarView
                .opacity(self.settingsNavigation.isPresented ? 1 : 0)
                .offset(x: self.settingsNavigation.isPresented ? 0 : self.sidebarTransitionDistance)
                .allowsHitTesting(self.settingsNavigation.isPresented)
                .accessibilityHidden(!self.settingsNavigation.isPresented)
        }
        .clipped()
        .tint(self.theme.palette.accent)
        .animation(self.modeTransitionAnimation, value: self.settingsNavigation.isPresented)
    }

    private var appSidebarView: some View {
        VStack(spacing: 0) {
            SidebarSearchField(
                text: self.$appSearch.query,
                placeholder: "Search",
                isActive: !self.settingsNavigation.isPresented,
                onCommand: self.handleAppSearchCommand
            )
            .padding(.horizontal, self.theme.metrics.spacing.md)
            .padding(.top, self.theme.metrics.spacing.sm)
            .padding(.bottom, self.theme.metrics.spacing.sm)

            Group {
                if self.isAppSearchActive {
                    AppSearchResultsView(
                        service: self.appSearch,
                        cursor: self.$appSearchCursor,
                        expanded: self.$appSearchExpanded,
                        open: self.open(searchHit:)
                    )
                } else {
                    self.appSidebarSections
                }
            }
            .frame(maxHeight: .infinity)
            .clipped()

            // Reserve real layout space for the footer. A safe-area inset can let
            // the native sidebar list draw its last rows beneath these controls.
            VStack(spacing: 0) {
                self.settingsEntryButton
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .onChange(of: self.appSearch.groups) {
            self.appSearchCursor = nil
            self.appSearchExpanded = []
        }
    }

    private var isAppSearchActive: Bool {
        !self.appSearch.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var appSidebarSections: some View {
        List(selection: self.$selectedSidebarItem) {
            Section {
                self.sidebarNavigationLink(.voiceEngine, title: "Voice Engine", systemImage: "waveform")
                self.sidebarNavigationLink(.customDictionary, title: "Custom Dictionary", systemImage: "text.book.closed.fill")
            } header: {
                self.sidebarSectionHeader("Configure")
            }

            Section {
                self.sidebarNavigationLink(.fileTranscription, title: "File Transcription", systemImage: "doc.text.fill")
            } header: {
                self.sidebarSectionHeader("Use")
            }
        }
        .listStyle(.sidebar)
        .accentColor(self.theme.palette.accent)
        .animation(nil, value: self.selectedSidebarItem)
    }

    // MARK: - App search

    /// Up and Down move the cursor through the visible rows, Return opens the
    /// cursor or the first row. Anything else is left to the field.
    private func handleAppSearchCommand(_ selector: Selector) -> Bool {
        let hits = AppSearchResultsView.visibleHits(self.appSearch.groups, expanded: self.appSearchExpanded)
        guard !hits.isEmpty else { return false }
        let position = hits.firstIndex { $0.target == self.appSearchCursor }
        switch selector {
        case #selector(NSResponder.moveDown(_:)):
            self.appSearchCursor = hits[min((position ?? -1) + 1, hits.count - 1)].target
        case #selector(NSResponder.moveUp(_:)):
            self.appSearchCursor = hits[max((position ?? hits.count) - 1, 0)].target
        case #selector(NSResponder.insertNewline(_:)):
            self.open(searchHit: hits[position ?? 0])
        default:
            return false
        }
        return true
    }

    private func open(searchHit hit: AppSearchHit) {
        switch hit.target {
        case let .transcript(id):
            FileTranscriptionHistoryStore.shared.selectedEntryID = id
            self.appSearchRevealTarget = hit.target
            self.navigateToApp(.fileTranscription)
        case .dictionaryEntry, .vocabulary, .punctuation:
            self.appSearchRevealTarget = hit.target
            self.navigateToApp(.customDictionary)
        case let .settings(target):
            self.openSettings(target.section)
            self.settingsRevealTarget = target
        }
        self.appSearch.query = ""
    }

    private var settingsSidebarView: some View {
        VStack(spacing: 0) {
            Button {
                self.closeSettings()
            } label: {
                HStack(spacing: self.theme.metrics.spacing.sm) {
                    Image(systemName: "chevron.left")
                        .font(.fluidSystem(size: 11, weight: .semibold))
                        .frame(width: 18, height: 28)

                    Text("Back to app")
                        .font(self.theme.typography.sidebarItem)

                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, self.theme.metrics.spacing.md)
                .padding(.top, self.theme.metrics.spacing.sm)
                .padding(.bottom, self.theme.metrics.spacing.xs)
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(SidebarChromeButtonStyle(
                isHovered: self.isSettingsBackHovered,
                reduceMotion: self.accessibilityReduceMotion
            ))
            .onHover { self.isSettingsBackHovered = $0 }
            .help("Back to DictateOn")
            .accessibilityLabel("Back to DictateOn")

            SidebarSearchField(
                text: Binding(
                    get: { self.settingsSearchQuery },
                    set: { self.updateSettingsSearchQuery($0) }
                ),
                placeholder: "Search Settings",
                isActive: self.settingsNavigation.isPresented
            )
            .padding(.horizontal, self.theme.metrics.spacing.md)
            .padding(.top, self.theme.metrics.spacing.xs)
            .padding(.bottom, self.theme.metrics.spacing.sm)

            List(selection: Binding(
                get: { self.settingsNavigation.selectedSection },
                set: { newValue in
                    guard let newValue else { return }
                    if self.settingsNavigation.isLeaving(.shortcuts, for: newValue) {
                        self.clearShortcutRecordingMode()
                    }
                    self.settingsNavigation.selectedSection = newValue
                    self.settingsSearchScrollRequest += 1
                }
            )) {
                ForEach(self.filteredSettingsSections) { section in
                    let isSelected = self.settingsNavigation.selectedSection == section
                    NavigationLink(value: section) {
                        HStack(spacing: self.theme.metrics.spacing.sm) {
                            Image(systemName: section.systemImage)
                                .symbolRenderingMode(.hierarchical)
                                .foregroundStyle(isSelected ? Color.white.opacity(0.9) : Color.secondary)
                                .frame(width: 18)

                            Text(section.title)
                                .foregroundStyle(isSelected ? Color.white : Color.primary)
                        }
                        .font(self.theme.typography.sidebarItem)
                    }
                    .sidebarOptionHover(
                        isSelected: isSelected,
                        reduceMotion: self.accessibilityReduceMotion
                    )
                }
            }
            .listStyle(.sidebar)
            .accentColor(self.theme.palette.accent)
            .animation(nil, value: self.settingsNavigation.selectedSection)
        }
    }

    private var isSettingsSearchActive: Bool {
        !self.settingsSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var settingsSearchResults: [SettingsSearchResult] {
        if let target = self.settingsRevealTarget {
            return [SettingsSearchResult(target: target, score: 0)]
        }
        return self.availableSettingsSearchResults(for: self.settingsSearchQuery)
    }

    private var filteredSettingsSections: [SettingsSection] {
        guard self.isSettingsSearchActive else { return SettingsSection.allCases }
        let matchingSections = Set(self.settingsSearchResults.map(\.section))
        return SettingsSection.allCases.filter(matchingSections.contains)
    }

    private func updateSettingsSearchQuery(_ query: String) {
        self.settingsSearchQuery = query
        self.settingsRevealTarget = nil
        self.settingsSearchScrollRequest += 1

        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let results = self.availableSettingsSearchResults(for: query)
        self.settingsNavigation.selectedSection = SettingsSearchIndex.preferredSection(
            current: self.settingsNavigation.selectedSection,
            results: results
        )
    }

    private func availableSettingsSearchResults(for query: String) -> [SettingsSearchResult] {
        SettingsSearchIndex.results(
            for: query,
            availability: SettingsSearchAvailability(
                microphoneAuthorized: self.asr.micStatus == .authorized,
                accessibilityEnabled: self.accessibilityEnabled,
                overlayAtBottom: self.settings.overlayPosition == .bottom
            )
        )
    }

    private var settingsEntryButton: some View {
        Button {
            self.openSettings(.general)
        } label: {
            HStack(spacing: self.theme.metrics.spacing.sm) {
                Image(systemName: "gearshape")
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .frame(width: 18)

                Text("Settings")

                Spacer(minLength: self.theme.metrics.spacing.sm)

                Image(systemName: "chevron.right")
                    .font(.fluidSystem(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .font(self.theme.typography.sidebarItem)
            .padding(.horizontal, self.theme.metrics.spacing.md)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(SidebarChromeButtonStyle(
            isHovered: self.isSettingsEntryHovered,
            reduceMotion: self.accessibilityReduceMotion
        ))
        .onHover { self.isSettingsEntryHovered = $0 }
        .help("Settings")
        .accessibilityLabel("Settings")
    }

    private var modeTransitionAnimation: Animation {
        let duration = self.settingsNavigation.isPresented ? 0.16 : 0.1
        return self.accessibilityReduceMotion
            ? .easeOut(duration: 0.08)
            : .snappy(duration: duration, extraBounce: 0)
    }

    private var sidebarTransitionDistance: CGFloat {
        self.accessibilityReduceMotion ? 0 : 8
    }

    private func sidebarSectionHeader(_ title: String) -> some View {
        Text(title)
            .font(self.theme.typography.sidebarSection)
            .foregroundStyle(.secondary)
            .textCase(nil)
            .padding(.top, self.theme.metrics.spacing.sm)
            .padding(.bottom, self.theme.metrics.spacing.xs)
    }

    private func sidebarNavigationLink(_ item: SidebarItem, title: String, systemImage: String) -> some View {
        let isSelected = self.selectedSidebarItem == item
        return NavigationLink(value: item) {
            HStack(spacing: self.theme.metrics.spacing.sm) {
                Image(nsImage: SidebarSymbolCache.image(named: systemImage))
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(isSelected ? Color.white.opacity(0.9) : Color.secondary)
                    .frame(width: 16, height: 16)
                    .accessibilityHidden(true)

                Text(title)
                    .foregroundStyle(isSelected ? Color.white : Color.primary)
            }
            .font(self.theme.typography.sidebarItem)
            .padding(.vertical, self.theme.metrics.spacing.xs / 2)
        }
        .sidebarOptionHover(
            isSelected: isSelected,
            reduceMotion: self.accessibilityReduceMotion
        )
    }

    private var detailView: some View {
        ZStack {
            self.theme.palette.contentBackground
                .ignoresSafeArea()

            // Preserve the app destination so Back never waits on expensive detail initialization.
            self.appDetailContent
                .environment(\.fluidPageToolbarVisible, self.pagePresentation.showsPageActions)
                .opacity(self.settingsNavigation.isPresented ? 0 : 1)
                .offset(x: self.settingsNavigation.isPresented ? -6 : 0)
                .allowsHitTesting(!self.settingsNavigation.isPresented)
                .accessibilityHidden(self.settingsNavigation.isPresented)

            if self.settingsNavigation.isPresented {
                self.preferencesView
                    .transition(self.settingsDetailTransition)
            }
        }
        .animation(self.modeTransitionAnimation, value: self.settingsNavigation.isPresented)
        .navigationTitle(self.pagePresentation.title)
    }

    private var pagePresentation: AppPagePresentation {
        AppPagePresentation(destination: self.selectedSidebarItem, settings: self.settingsNavigation)
    }

    private var settingsDetailTransition: AnyTransition {
        if self.accessibilityReduceMotion {
            return .opacity
        }
        return .offset(x: 8).combined(with: .opacity)
    }

    private var appDetailContent: AnyView {
        switch self.selectedSidebarItem ?? .voiceEngine {
        case .voiceEngine:
            return AnyView(VoiceEngineSettingsScreen(
                appServices: self.appServices,
                theme: self.theme
            ))
        case .fileTranscription:
            return AnyView(self.fileTranscriptionView)
        case .customDictionary:
            return AnyView(CustomDictionaryView(revealTarget: self.$appSearchRevealTarget))
        }
    }

    private var onboardingOnlyView: some View {
        OnboardingFlowView(
            currentStep: Binding(
                get: { self.settings.onboardingCurrentStep },
                set: { self.settings.onboardingCurrentStep = $0 }
            ),
            accessibilityEnabled: self.accessibilityEnabled,
            accessibilitySetupInProgress: self.didOpenAccessibilityPane,
            finishOnboarding: {
                self.completeOnboardingIfPossible(selecting: .voiceEngine)
            },
            openAccessibilitySettings: self.openAccessibilitySettings,
            activeShortcutRecordingTarget: self.$activeShortcutRecordingTarget,
            shortcutRecordingMessage: self.$shortcutRecordingMessage,
            theme: self.theme
        )
        .environmentObject(self.appServices)
        .ignoresSafeArea(.container, edges: .top)
    }

    // MARK: - Microphone Permission View (Kept inline for RecordingView)

    private var microphonePermissionView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                // Status indicator
                Circle()
                    .fill(self.asr.micStatus == .authorized ? self.theme.palette.success : self.theme.palette.warning)
                    .frame(width: 10, height: 10)

                VStack(alignment: .leading, spacing: 4) {
                    Text(self.labelFor(status: self.asr.micStatus))
                        .fontWeight(.medium)
                        .foregroundStyle(self.asr.micStatus == .authorized ? self.theme.palette.primaryText : self.theme.palette.warning)

                    if self.asr.micStatus != .authorized {
                        Text("Microphone access is required for voice recording")
                            .font(self.theme.typography.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()

                self.microphoneActionButton
            }

            // Step-by-step instructions when microphone is not authorized
            if self.asr.micStatus != .authorized {
                self.microphoneInstructionsView
            }
        }
    }

    /// Drawn inside the sidebar rather than as a toolbar item, so no macOS version can
    /// wrap it in its own glass capsule. Sits up in the title bar band, just right of the
    /// traffic lights, well clear of the detail toolbar's glass group.
    /// Same height, font and corner as the section rows below it, so it reads as part of the list.
    private var settingsSearchRow: some View {
        HStack(spacing: self.theme.metrics.spacing.sm) {
            Image(systemName: "magnifyingglass")
                .font(.fluidSystem(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
            TextField("Search Settings", text: Binding(
                get: { self.settingsSearchQuery },
                set: { self.updateSettingsSearchQuery($0) }
            ))
            .textFieldStyle(.plain)
            .font(self.theme.typography.sidebarItem)
            .focused(self.$isSettingsSearchFocused)
            if !self.settingsSearchQuery.isEmpty {
                Button {
                    self.updateSettingsSearchQuery("")
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.fluidSystem(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(self.isSettingsSearchFocused ? 0.10 : 0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(self.theme.palette.accent.opacity(self.isSettingsSearchFocused ? 0.5 : 0), lineWidth: 1)
        )
        .animation(.easeOut(duration: 0.12), value: self.isSettingsSearchFocused)
        .onChange(of: self.settingsNavigation.isPresented) { _, presented in
            if !presented { self.isSettingsSearchFocused = false }
        }
        .accessibilityLabel("Search Settings")
    }

    private func toggleSidebar() {
        withAnimation(self.accessibilityReduceMotion ? nil : .easeInOut(duration: 0.2)) {
            self.columnVisibility = self.columnVisibility == .detailOnly ? .all : .detailOnly
        }
    }

    private var windowSizing: FluidWindowSizing {
        let window = self.theme.metrics.window
        if self.settings.shouldShowOnboarding {
            return .minimum(width: window.onboardingMinWidth, height: window.onboardingMinHeight)
        }
        // Let SwiftUI and the screen choose the upper size; a hard cap can
        // fight the hosting view's content bounds while switching pages.
        return .minimum(width: window.mainMinWidth, height: window.mainMinHeight)
    }

    @ViewBuilder
    private func applyMainWindowToolbar<Content: View>(to content: Content) -> some View {
        if self.settings.shouldShowOnboarding {
            content
        } else {
            content
                .toolbar {
                    // Keep one navigation control alive in both sidebar states. An overlay
                    // belongs to the sidebar content and shifts below AppKit-hosted title bars.
                    ToolbarItem(placement: .navigation) {
                        Button(action: self.toggleSidebar) {
                            Image(systemName: "sidebar.left")
                                .fluidToolbarIcon()
                        }
                        .buttonStyle(.automatic)
                        .help(self.columnVisibility == .detailOnly ? "Show sidebar" : "Hide sidebar")
                        .accessibilityLabel(self.columnVisibility == .detailOnly ? "Show sidebar" : "Hide sidebar")
                    }
                    ToolbarItemGroup(placement: .primaryAction) {
                        UpdateAvailableToolbarButton()
                    }
                    if !self.hasPageToolbarActions {
                        FluidToolbarEdgeSpace(width: self.toolbarTrailingInset)
                    }
                }
                .toolbar(removing: .sidebarToggle)
        }
    }

    private var hasPageToolbarActions: Bool {
        guard !self.settingsNavigation.isPresented else { return false }
        return switch self.selectedSidebarItem ?? .voiceEngine {
        case .customDictionary: true
        default: false
        }
    }

    private var microphoneActionButton: some View {
        Group {
            if self.asr.micStatus == .notDetermined {
                Button {
                    self.asr.requestMicAccess()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "mic.fill")
                        Text("Grant Access")
                            .fontWeight(.medium)
                    }
                }
                .buttonStyle(GlassButtonStyle())
                .buttonHoverEffect()
            } else if self.asr.micStatus == .denied {
                Button {
                    self.asr.openSystemSettingsForMic()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "gear")
                        Text("Open Settings")
                            .fontWeight(.medium)
                    }
                }
                .buttonStyle(GlassButtonStyle())
                .buttonHoverEffect()
            }
        }
    }

    private var microphoneInstructionsView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(self.theme.palette.accent)
                    .font(self.theme.typography.caption)
                Text("How to enable microphone access:")
                    .font(self.theme.typography.caption)
                    .fontWeight(.medium)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                if self.asr.micStatus == .notDetermined {
                    self.instructionStep(number: "1", text: "Click **Grant Access** above")
                    self.instructionStep(number: "2", text: "Choose **Allow** in the system dialog")
                } else if self.asr.micStatus == .denied {
                    self.instructionStep(number: "1", text: "Click **Open Settings** above")
                    self.instructionStep(number: "2", text: "Find **DictateOn** in the microphone list")
                    self.instructionStep(number: "3", text: "Toggle **DictateOn ON** to allow access")
                }
            }
            .padding(.leading, 4)
        }
        .padding(12)
        .background(self.theme.palette.accent.opacity(0.12))
        .cornerRadius(8)
    }

    private func instructionStep(number: String, text: String) -> some View {
        HStack(spacing: 8) {
            Text(number + ".")
                .font(self.theme.typography.captionSmall)
                .foregroundStyle(self.theme.palette.accent)
                .fontWeight(.semibold)
                .frame(width: 16)
            Text(text)
                .font(self.theme.typography.caption)
                .foregroundStyle(.primary)
        }
    }

    // MARK: - Preferences View

    @ViewBuilder
    private var preferencesView: some View {
        if self.isSettingsSearchActive, self.settingsSearchResults.isEmpty {
            ContentUnavailableView {
                Label("No Settings Found", systemImage: "magnifyingglass")
            } description: {
                Text("No settings match “\(self.settingsSearchQuery)”.")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .combine)
        } else {
            SettingsView(
                selectedSection: self.settingsNavigation.selectedSection ?? .general,
                searchResults: self.settingsSearchResults,
                searchScrollRequest: self.settingsSearchScrollRequest,
                microphonePreferenceCoordinator: self.appServices.microphonePreferenceCoordinator,
                appear: self.$appear,
                visualizerNoiseThreshold: self.$visualizerNoiseThreshold,
                selectedInputUID: self.$selectedInputUID,
                selectedOutputUID: self.$selectedOutputUID,
                inputDevices: self.$inputDevices,
                outputDevices: self.$outputDevices,
                accessibilityEnabled: self.$accessibilityEnabled,
                primaryDictationShortcuts: self.$primaryDictationShortcuts,
                activeShortcutRecordingTarget: self.$activeShortcutRecordingTarget,
                shortcutRecordingMessage: self.$shortcutRecordingMessage,
                cancelRecordingShortcut: self.$cancelRecordingHotkeyShortcut,
                pasteLastTranscriptionShortcut: self.$pasteLastTranscriptionHotkeyShortcut,
                pasteLastTranscriptionShortcutEnabled: self.$isPasteLastTranscriptionShortcutEnabled,
                hotkeyManagerInitialized: self.$hotkeyManagerInitialized,
                hotkeyMode: self.$hotkeyMode,
                enableStreamingPreview: self.$enableStreamingPreview,
                copyToClipboard: self.$copyToClipboard,
                hotkeyManager: self.hotkeyManager,
                menuBarManager: self.menuBarManager,
                startRecording: { _ = self.startRecording() },
                refreshDevices: self.refreshDevices,
                openAccessibilitySettings: self.openAccessibilitySettings,
                restartApp: self.restartApp,
                revealAppInFinder: self.revealAppInFinder,
                openApplicationsFolder: self.openApplicationsFolder
            )
        }
    }

    private var recordingView: some View {
        RecordingView(
            appear: self.$appear,
            stopAndProcessTranscription: { await self.stopAndProcessTranscription() },
            startRecording: { _ = self.startRecording() }
        )
    }

    // MARK: - File Transcription

    private var fileTranscriptionView: some View {
        FileTranscriptionView(
            asrService: self.asr,
            transcriptionService: self.appServices.fileTranscriptionService,
            revealTarget: self.$appSearchRevealTarget
        )
    }

    // Audio settings merged into SettingsView

    private func refreshDevices() {
        // Query CoreAudio off the main thread — during device topology changes, synchronous
        // CoreAudio calls on main can deadlock while the HAL is still settling.
        DispatchQueue.global(qos: .userInitiated).async {
            let inputs = AudioDevice.listInputDevicesRefreshingLiveness()
            let outputs = AudioDevice.listOutputDevices()
            let defaultInputUID = AudioDevice.getDefaultInputDevice()?.uid
            DispatchQueue.main.async {
                self.inputDevices = inputs
                self.outputDevices = outputs
                if let selectedInput = self.appServices.microphonePreferenceCoordinator
                    .reconcileMicrophoneSelection(
                        availableInputs: inputs,
                        defaultInputUID: defaultInputUID
                    )
                {
                    self.selectedInputUID = selectedInput.uid
                }
            }
        }
    }

    private func refreshInputDevices() {
        DispatchQueue.global(qos: .userInitiated).async {
            let inputs = AudioDevice.listInputDevicesRefreshingLiveness()
            let defaultInputUID = AudioDevice.getDefaultInputDevice()?.uid
            DispatchQueue.main.async {
                self.inputDevices = inputs
                if let selectedInput = self.appServices.microphonePreferenceCoordinator
                    .reconcileMicrophoneSelection(
                        availableInputs: inputs,
                        defaultInputUID: defaultInputUID
                    )
                {
                    self.selectedInputUID = selectedInput.uid
                }
            }
        }
    }

    // MARK: - App Detection and Context-Aware Prompts

    private func getCurrentAppInfo() -> (name: String, bundleId: String, windowTitle: String) {
        if let frontmostApp = NSWorkspace.shared.frontmostApplication {
            let name = frontmostApp.localizedName ?? "Unknown"
            let bundleId = frontmostApp.bundleIdentifier ?? "unknown"
            let title = self.getFrontmostWindowTitle(ownerPid: frontmostApp.processIdentifier) ?? ""
            return (name: name, bundleId: bundleId, windowTitle: title)
        }
        return (name: "Unknown", bundleId: "unknown", windowTitle: "")
    }

    private func isSpokenSendBlockedApp(
        _ appInfo: (name: String, bundleId: String, windowTitle: String)
    ) -> Bool {
        let identity = "\(appInfo.name) \(appInfo.bundleId)".lowercased()
        return identity.contains("terminal")
            || identity.contains("iterm")
            || identity.contains("warp")
            || identity.contains("ghostty")
            || identity.contains("kitty")
            || identity.contains("alacritty")
    }

    private func deliverSpokenSend(
        _ outputPlan: DictationLiteralOutputPlan,
        targetPID: pid_t?,
        textReadyAt: TimeInterval,
        preserveTranscriptOnClipboard: Bool,
        stopSnapshot: DictationStopSnapshot? = nil,
        isOutputValid: @escaping @MainActor () -> Bool = { true }
    ) async -> TypingService.DeliveryOutcome {
        let sendsExistingDraft = outputPlan.plainText.isEmpty
        let outcome = await self.asr.typeOutputPlanToActiveFieldAndWait(
            outputPlan,
            preferredTargetPID: targetPID,
            textReadyAt: textReadyAt,
            postInsertionKey: self.settings.spokenSendKey,
            requiredFocusTarget: stopSnapshot == nil ? self.recordingFocusTarget : stopSnapshot?.focusTarget,
            preserveTranscriptOnClipboard: preserveTranscriptOnClipboard,
            isOutputValid: isOutputValid
        )
        guard isOutputValid() else { return outcome }
        if outcome.didDispatchAction {
            NotchContentState.shared.setSpokenSendIndicatorState(.sent)
            try? await Task.sleep(nanoseconds: 350_000_000)
            return outcome
        }

        NotchContentState.shared.setSpokenSendIndicatorState(.failed)
        DebugLogger.shared.warning(
            "Spoken Send skipped because delivery safety checks did not pass",
            source: "ContentView"
        )
        let message = outcome.didInsert
            ? "Text inserted — send skipped"
            : sendsExistingDraft ? "Couldn't send" : "Couldn't insert or send"
        NotchOverlayManager.shared.updateTranscriptionText(message)
        try? await Task.sleep(nanoseconds: 650_000_000)
        return outcome
    }

    /// Best-effort frontmost window title lookup for the current app
    private func getFrontmostWindowTitle(ownerPid: pid_t) -> String? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowInfo = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for info in windowInfo {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid == ownerPid else { continue }
            if let name = info[kCGWindowName as String] as? String, name.isEmpty == false {
                return name
            }
        }
        return nil
    }

    private func captureRecordingTargetContext() {
        // Capture the focused target PID BEFORE any overlay/UI changes.
        // Used to restore focus when the user interacts with overlay dropdowns.
        let targetContext = TypingService.captureRecordingTargetContext()
        if let targetContext, let element = targetContext.element {
            self.recordingFocusTarget = TypingService.CapturedFocusTarget(
                pid: targetContext.pid,
                window: targetContext.window,
                element: element
            )
        } else {
            self.recordingFocusTarget = TypingService.captureSystemFocusTarget()
        }
        NotchContentState.shared.recordingTargetContext = targetContext
        NotchContentState.shared.recordingTargetPID = targetContext?.pid
            ?? self.recordingFocusTarget?.pid
            ?? NSWorkspace.shared.frontmostApplication?.processIdentifier

        let info = self.getCurrentAppInfo()
        self.recordingAppInfo = info
        DebugLogger.shared.debug(
            "Captured recording app context: app=\(info.name), bundleId=\(info.bundleId), title=\(info.windowTitle)",
            source: "ContentView"
        )
    }

    private func captureRecordingFormattingContextIfNeeded() {
        // Capture text before the caret only when formatting needs focused-field context.
        if SettingsStore.shared.needsDictationFormattingContext {
            self.recordingPrecedingText = TypingService.textBeforeCursorInFocusedField()
            DebugLogger.shared.debug(
                "Captured preceding text for continuous dictation (chars=\(self.recordingPrecedingText.count))",
                source: "ContentView"
            )
        } else {
            self.recordingPrecedingText = ""
        }
    }

    private func captureRecordingContext() {
        self.captureRecordingTargetContext()
        self.captureRecordingFormattingContextIfNeeded()
    }

    private func captureDictationStopSnapshot() -> DictationStopSnapshot {
        let current = TypingService.captureRecordingTargetContext()
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let isOverlay = current?.pid == ownPID && (NSApp.keyWindow == nil || NSApp.keyWindow is NSPanel)
        let useOriginal = self.settings.returnDictationToStartingField || isOverlay
        let target = DictationStopSnapshot.selectTarget(
            current: current,
            original: NotchContentState.shared.recordingTargetContext,
            returnToStartingField: self.settings.returnDictationToStartingField,
            ownOverlayFocused: isOverlay
        )
        let app = target.flatMap { NSRunningApplication(processIdentifier: $0.pid) }
        // Window title and preceding text need WindowServer and Accessibility
        // round-trips; completeDictationStopSnapshot fills them after the
        // microphone has stopped.
        let info = (
            name: app?.localizedName ?? "Unknown",
            bundleId: target?.bundleIdentifier ?? "unknown",
            windowTitle: ""
        )
        return .capture(
            target: target,
            appInfo: info,
            precedingText: useOriginal ? self.recordingPrecedingText : "",
            readsContextFromFocusedField: !useOriginal
        )
    }

    private func completeDictationStopSnapshot(_ stopSnapshot: inout DictationStopSnapshot?) {
        guard var snapshot = stopSnapshot else { return }
        let windowTitle = snapshot.target.flatMap { self.getFrontmostWindowTitle(ownerPid: $0.pid) }
        var precedingText: String?
        if snapshot.readsContextFromFocusedField,
           self.settings.needsDictationFormattingContext,
           let target = snapshot.target,
           TypingService.currentFocusedPID() == target.pid
        {
            precedingText = TypingService.textBeforeCursorInFocusedField()
        }
        snapshot.completeContext(windowTitle: windowTitle, precedingText: precedingText)
        stopSnapshot = snapshot
    }

    private func prepareStoppedDictationDelivery(_ text: String, keepBackup: Bool, snapshot: DictationStopSnapshot?, needsRestoration: Bool, isOutputValid: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        if let snapshot { return await snapshot.prepareDelivery(text, keepBackup: keepBackup, isOutputValid: isOutputValid) }
        return await self.prepareRecordingTargetForDelivery(text, keepBackup: keepBackup, needsRestoration: needsRestoration, isOutputValid: isOutputValid)
    }

    private func showStoppedDictationDeliveryFailure(_ failure: TextDeliveryFailure, transcript: String, snapshot: DictationStopSnapshot?) {
        if let snapshot {
            // Retry retains its captured-target behavior, now for the field selected at stop.
            NotchContentState.shared.recordingTargetContext = snapshot.target
            NotchContentState.shared.recordingTargetPID = snapshot.target?.pid
        }
        self.showTextDeliveryFailure(failure, transcript: transcript)
    }

    private func resolveTypingTargetPID(returnToStartingField: Bool = true) -> (pid: pid_t?, shouldRestoreOriginalFocus: Bool) {
        let startedAt = ProcessInfo.processInfo.systemUptime
        let context = NotchContentState.shared.recordingTargetContext
        let focusedPID = TypingService.currentFocusedPID()
        let pidFinishedAt = ProcessInfo.processInfo.systemUptime
        let checksElement = returnToStartingField && context?.pid == focusedPID && context?.element != nil
        let elementIsFocused = !checksElement || context.map { TypingService.isCapturedFocusStillActive($0) } == true
        let target = DictationTargetPolicy.resolve(
            returnToStartingField: returnToStartingField,
            focusedPID: focusedPID,
            ownPID: ProcessInfo.processInfo.processIdentifier,
            originalPID: context?.pid ?? NotchContentState.shared.recordingTargetPID,
            originalFieldIsFocused: context != nil && context?.pid == focusedPID && elementIsFocused
        )
        let finishedAt = ProcessInfo.processInfo.systemUptime
        self.appBench(
            "focus_target_check totalMs=\((finishedAt - startedAt) * 1000) pidMs=\((pidFinishedAt - startedAt) * 1000) " +
                "elementMs=\((finishedAt - pidFinishedAt) * 1000) elementChecked=\(checksElement) returnToStartingField=\(returnToStartingField)"
        )
        return target
    }

    // MARK: - Stop and Process Transcription

    private func stopAndProcessTranscription(route: DictationOutputRoute = .normal, toggleStopRequestedAt: TimeInterval? = nil) async {
        guard self.processingDictationLifecycleID == nil else { return }
        let outputLifecycleID = self.overlayLifecycleID
        self.processingDictationLifecycleID = outputLifecycleID
        defer {
            if self.processingDictationLifecycleID == outputLifecycleID {
                self.processingDictationLifecycleID = nil
            }
        }
        var closeTrace = OverlayCloseTrace("content.stopCallback")
        defer { closeTrace.finish() }
        let pipelineID = UUID().uuidString
        await DebugLogger.$pipelineID.withValue(pipelineID) {
            await self.processStoppedTranscription(route: route, pipelineID: pipelineID, toggleStopRequestedAt: toggleStopRequestedAt)
        }
    }

    // Keep the ordered dictation delivery path intact during integration.

    private func processStoppedTranscription(route: DictationOutputRoute, pipelineID: String, toggleStopRequestedAt: TimeInterval?) async {
        let pipelineStartedAt = ProcessInfo.processInfo.systemUptime
        let expectedOverlayLifecycleID = self.overlayLifecycleID
        self.appBench("pipeline_begin id=\(pipelineID) route=\(route.rawValue) toggleStopRequestedAt=\(toggleStopRequestedAt.map { String($0) } ?? "nil") loadAvg1m=\(self.benchmarkLoadAverage())")
        defer {
            self.appBench("pipeline_handler_return id=\(pipelineID) elapsedMs=\((ProcessInfo.processInfo.systemUptime - pipelineStartedAt) * 1000) deliveryMayBePending=true")
        }
        DebugLogger.shared.info("Output route selected: \(route.rawValue)", source: "ContentView")
        self.appBench("stop_path_enter route=\(route.rawValue)")

        let modeAtStop = self.activeRecordingMode
        var stopSnapshot = !route.isSandboxed ? self.captureDictationStopSnapshot() : nil
        let shouldHideOverlayOnStop = self.cancelledOutputLifecycleID == expectedOverlayLifecycleID
            || (route == .normal && !self.settings.spokenSendEnabled)
        DebugLogger.shared.info(
            "Routing decision snapshot | activeMode=\(modeAtStop.rawValue)",
            source: "ContentView"
        )

        self.clearActiveRecordingMode()
        let stopOverlay = self.prepareOverlayForASRStop(shouldHideOverlayOnStop: shouldHideOverlayOnStop, lifecycleID: expectedOverlayLifecycleID)
        let stopUIInvalidationHold = self.holdStopUIInvalidation(whileProcessing: !stopOverlay.didRequestHide)
        defer { self.releaseStopUIInvalidation(stopUIInvalidationHold) }

        // Stop the ASR service and wait for transcription to complete
        // The processing indicator will stay visible during this phase
        let asrStopStartedAt = ProcessInfo.processInfo.systemUptime
        self.appBench("asr_stop_call")
        // Play the stop cue as soon as the audio engine has stopped, before the
        // (potentially slow) final transcription pass.
        let transcribedText = await asr.stop(
            onCaptureStopped: {
                TranscriptionSoundPlayer.shared.playStopSound()
            },
            onFinalTranscriptionStarted: stopOverlay.onFinalTranscriptionStarted
        )
        self.appBench("asr_stop_return elapsedMs=\(Int(((ProcessInfo.processInfo.systemUptime - asrStopStartedAt) * 1000).rounded()))")
        self.completeDictationStopSnapshot(&stopSnapshot)
        let dictionaryLearningRecording = self.asr.consumeDictionaryLearningRecording()
        let correctionRecording = self.asr.consumeCorrectionRecording()
        let transcriptionDurationMilliseconds = self.asr.consumeLastFinalTranscriptionDurationMs()
        DebugLogger.shared.info(
            "Stop transcription result | chars=\(transcribedText.count) | empty=\(transcribedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)",
            source: "ContentView"
        )

        guard transcribedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            // Empty results have no delivery callback, so clear their stale
            // preview before the existing empty-result dismissal path runs.
            NotchOverlayManager.shared.updateTranscriptionText("")
            DebugLogger.shared.debug("Transcription returned empty text", source: "ContentView")
            if route == .normal {
                self.recordEmptyDictationPerformance(startedAt: pipelineStartedAt, asrMs: transcriptionDurationMilliseconds)
            }
            // Finish the same short exit transition even when no text is emitted.
            if !stopOverlay.didRequestHide {
                await self.menuBarManager.finishProcessingAndHideOverlay()
            }
            return
        }

        let cancelledAtASRStop = self.cancelledOutputLifecycleID == expectedOverlayLifecycleID
        if cancelledAtASRStop, route == .onboardingSandbox { return }

        if NotchOverlayManager.shared.isBottomOverlayVisible {
            BottomOverlayWindowController.shared.beginReleaseTransition()
        }

        let appInfo = stopSnapshot?.appInfo ?? self.recordingAppInfo ?? self.getCurrentAppInfo()
        let punctuationFormattedText = ASRService.applySpokenPunctuationFormatting(
            transcribedText,
            appName: appInfo.name,
            bundleID: appInfo.bundleId,
            windowTitle: appInfo.windowTitle
        )
        let spokenSendParse = SpokenSendParser.parseArmed(
            punctuationFormattedText,
            phrase: self.settings.spokenSendPhrase,
            enabled: !cancelledAtASRStop && route.deliversText && self.settings.spokenSendEnabled,
            wasArmed: self.spokenSendArming.wasArmed
        )
        self.updateSpokenSendIndicatorForFinalParse(shouldSend: spokenSendParse.shouldSend)
        let textNormalizer = await DictationTextNormalizationService.shared.formatter(for: spokenSendParse.text)
        let normalizedTranscribedText = textNormalizer.normalize(spokenSendParse.text, phase: .beforeCleanup)
        let sendsExistingDraft = spokenSendParse.shouldSend &&
            normalizedTranscribedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        var finalText = normalizedTranscribedText
        finalText = textNormalizer.preservingLiteralCommands(in: finalText, from: normalizedTranscribedText)
        // Normalize literal command and mention syntax before final user preferences.
        finalText = ASRService.applyDictationLiteralFormatting(
            finalText,
            appName: appInfo.name,
            bundleID: appInfo.bundleId,
            windowTitle: appInfo.windowTitle
        )
        // Apply GAAV formatting as the FINAL step
        // This ensures the user's preference for no capitalization/period is respected
        finalText = ASRService.applyGAAVFormatting(finalText)
        // Apply Continuous Dictation Mode after GAAV so smart caps use the field
        // context captured at recording start, and the trailing space enables chaining.
        finalText = ASRService.applyContinuousDictationFormatting(finalText, precedingText: stopSnapshot?.precedingText ?? self.recordingPrecedingText)
        // Run after smart capitalization too: a continued sentence must not turn 5B into 5b.
        finalText = textNormalizer.normalize(finalText, phase: .afterCleanup)
        finalText = ASRService.applyTerminalLiteralAutocompleteSpacing(
            finalText,
            appName: appInfo.name,
            bundleID: appInfo.bundleId,
            windowTitle: appInfo.windowTitle
        )
        self.recordingPrecedingText = ""
        let outputRoute: DictationOutputRoute = route == .normal && self.cancelledOutputLifecycleID == expectedOverlayLifecycleID ? .cancelled : route
        if outputRoute.publishesEditorResult, self.cancelledOutputLifecycleID != expectedOverlayLifecycleID { self.asr.finalText = finalText }
        if route == .onboardingSandbox,
           self.cancelledOutputLifecycleID != expectedOverlayLifecycleID,
           self.isOnboardingVoicePlaygroundStepActive,
           !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            self.settings.onboardingPlaygroundValidated = true
            self.settings.playgroundUsed = true
            self.playgroundUsed = true
        }

        DebugLogger.shared.info("Transcription finalized (chars: \(finalText.count))", source: "ContentView")
        let finalTextReadyAt = ProcessInfo.processInfo.systemUptime
        self.recordCompletedDictationPerformance(
            route: route,
            pipelineStartedAt: pipelineStartedAt,
            readyAt: finalTextReadyAt,
            transcriptionDurationMilliseconds: transcriptionDurationMilliseconds,
            outcome: "success"
        )
        let finalOutputPlan = ASRService.makeDictationLiteralOutputPlan(
            for: finalText,
            appName: appInfo.name,
            bundleID: appInfo.bundleId,
            windowTitle: appInfo.windowTitle
        )
        self.appBench("transcription_finalized chars=\(finalText.count)")
        self.appBench("text_ready chars=\(finalText.count)")
        self.appBench("pipeline_text_ready id=\(pipelineID) stopToReadyMs=\((finalTextReadyAt - pipelineStartedAt) * 1000)")

        let shouldPersistOutputs = !outputRoute.isSandboxed
        let shouldDeliverOutputs = outputRoute.deliversText
        if !shouldPersistOutputs {
            DebugLogger.shared.info(
                "Sandbox route active: suppressing clipboard/external typing side effects",
                source: "ContentView"
            )
        }

        let isFluidFrontmost = stopSnapshot
            .map { $0.target?.pid == ProcessInfo.processInfo.processIdentifier } ?? (NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Bundle.main.bundleIdentifier)

        // Keep the delivered dictation in memory only, for "Paste last transcription".
        if shouldDeliverOutputs, !sendsExistingDraft {
            LastTranscriptionStore.shared.record(
                rawText: spokenSendParse.shouldSend ? normalizedTranscribedText : transcribedText,
                processedText: finalText
            )
        }
        // When DictateOn itself is frontmost, the bound editor already receives `finalText`.
        let shouldCopyToClipboard = shouldDeliverOutputs &&
            !sendsExistingDraft &&
            SettingsStore.shared.copyTranscriptionToClipboard
        let shouldTypeExternally = shouldDeliverOutputs && !isFluidFrontmost

        var didTypeExternally = false
        var didFailTextDelivery = false

        self.appBench("typing_decision snapshotTarget=\(stopSnapshot != nil) external=\(shouldTypeExternally)")

        // A sidebar search field that was already focused when recording began gets
        // the text through its field editor, which also fires change notifications.
        if isFluidFrontmost, shouldDeliverOutputs, !sendsExistingDraft,
           let focusTarget = self.recordingFocusTarget,
           focusTarget.pid == ProcessInfo.processInfo.processIdentifier,
           TypingService.isExactFocusTargetActive(focusTarget),
           let window = NSApp.keyWindow,
           let editor = window.firstResponder as? NSTextView,
           SidebarSearchField.owns(editor, in: window)
        {
            editor.insertText(finalText, replacementRange: editor.selectedRange())
        }

        if shouldTypeExternally {
            let typingTarget = stopSnapshot.map { (pid: $0.target?.pid, shouldRestoreOriginalFocus: true) }
                ?? self.resolveTypingTargetPID(returnToStartingField: self.settings.returnDictationToStartingField)
            let spokenSendRequested = spokenSendParse.shouldSend
            let sendFocus = stopSnapshot == nil ? self.recordingFocusTarget : stopSnapshot?.focusTarget
            let targetMatchesRecordingFocus = typingTarget.pid != nil
                && typingTarget.pid == sendFocus?.pid
            let spokenSendAllowed = spokenSendRequested
                && (sendsExistingDraft || !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                && targetMatchesRecordingFocus
                && (typingTarget.shouldRestoreOriginalFocus || sendFocus.map { TypingService.isExactFocusTargetActive($0) } == true)
                && !self.isSpokenSendBlockedApp(appInfo)
            // Dispatch insertion as soon as the destination app is ready; the
            // overlay hides asynchronously after output so it cannot delay paste.
            let focusReady = await self.prepareStoppedDictationDelivery(
                finalText,
                keepBackup: shouldCopyToClipboard,
                snapshot: stopSnapshot,
                needsRestoration: typingTarget.shouldRestoreOriginalFocus,
                isOutputValid: { self.cancelledOutputLifecycleID != expectedOverlayLifecycleID }
            )
            // Escape can arrive while focus restoration is suspended.
            guard self.cancelledOutputLifecycleID != expectedOverlayLifecycleID else { return }

            if spokenSendAllowed {
                NotchContentState.shared.setSpokenSendIndicatorState(.sending)
                NotchOverlayManager.shared.updateTranscriptionText("Sending")
            }

            let deliveryResult: TextDeliveryResult
            if !focusReady {
                deliveryResult = .recoverableFailure(.targetRestoreFailed)
            } else if spokenSendAllowed {
                self.appBench(
                    "text_ready_to_type_request elapsedMs=\(Int(((ProcessInfo.processInfo.systemUptime - finalTextReadyAt) * 1000).rounded()))"
                )
                let deliveryOutcome = await self.deliverSpokenSend(
                    finalOutputPlan,
                    targetPID: typingTarget.pid,
                    textReadyAt: finalTextReadyAt,
                    preserveTranscriptOnClipboard: shouldCopyToClipboard,
                    stopSnapshot: stopSnapshot,
                    isOutputValid: { self.cancelledOutputLifecycleID != expectedOverlayLifecycleID }
                )
                self.logPipelineCompletion(
                    outcome: deliveryOutcome.pipelineLogOutcome,
                    pipelineID: pipelineID,
                    pipelineStartedAt: pipelineStartedAt,
                    textReadyAt: finalTextReadyAt
                )
                didTypeExternally = deliveryOutcome.didInsert
                deliveryResult = deliveryOutcome.didInsert || deliveryOutcome.didDispatchAction
                    ? .commandPosted
                    : .recoverableFailure(.pasteCommandFailed)
            } else {
                self.appBench(
                    "text_ready_to_type_request elapsedMs=\(Int(((ProcessInfo.processInfo.systemUptime - finalTextReadyAt) * 1000).rounded()))"
                )
                deliveryResult = await self.asr.typeOutputPlanToActiveField(
                    finalOutputPlan,
                    preferredTargetPID: typingTarget.pid,
                    textReadyAt: finalTextReadyAt,
                    tracksDictionaryCorrections: true,
                    preserveTranscriptOnClipboard: shouldCopyToClipboard,
                    isOutputValid: { self.cancelledOutputLifecycleID != expectedOverlayLifecycleID }
                )
                didTypeExternally = deliveryResult.wasDispatched
                self.handleTypingDelivery(
                    deliveryResult.wasDispatched ? .inserted : .insertionFailed,
                    pipelineID: pipelineID,
                    pipelineStartedAt: pipelineStartedAt,
                    textReadyAt: finalTextReadyAt,
                    shouldHideOverlay: deliveryResult.wasDispatched && !stopOverlay.didRequestHide && !spokenSendRequested,
                    expectedOverlayLifecycleID: expectedOverlayLifecycleID
                )
            }

            guard self.overlayLifecycleID == expectedOverlayLifecycleID, self.cancelledOutputLifecycleID != expectedOverlayLifecycleID else {
                self.appBench("delivery_ui_skipped reason=stale_recording")
                return
            }
            if spokenSendRequested, !spokenSendAllowed {
                NotchContentState.shared.setSpokenSendIndicatorState(.failed)
                DebugLogger.shared.warning(
                    "Spoken Send skipped because delivery safety checks did not pass",
                    source: "ContentView"
                )
                NotchOverlayManager.shared.updateTranscriptionText("Text inserted — send skipped")
                try? await Task.sleep(nanoseconds: 650_000_000)
            }
            guard self.overlayLifecycleID == expectedOverlayLifecycleID else { return }
            NotchContentState.shared.setSpokenSendIndicatorState(.hidden)

            if case let .recoverableFailure(failure) = deliveryResult {
                didFailTextDelivery = true
                self.showStoppedDictationDeliveryFailure(failure, transcript: finalText, snapshot: stopSnapshot)
            } else if !stopOverlay.didRequestHide {
                self.hideOverlayAfterOutput()
            }
            // Delivery UI must complete before correction tracking queries Accessibility.
            if didTypeExternally, !spokenSendAllowed {
                AutomaticDictionaryCorrectionTracker.shared.beginObservingInsertion(
                    finalOutputPlan.plainText,
                    targetPID: typingTarget.pid,
                    learningRecording: dictionaryLearningRecording,
                    correctionRecording: correctionRecording
                )
                self.appBench("dictionary_tracking_scheduled afterDeliveryUI=true")
            }
        }

        if !shouldTypeExternally {
            await PasteDeliveryCoordinator.shared.copyBackup(finalText, enabled: shouldCopyToClipboard, isOutputValid: { self.cancelledOutputLifecycleID != expectedOverlayLifecycleID })
        }

        guard self.cancelledOutputLifecycleID != expectedOverlayLifecycleID || outputRoute == .cancelled else { return }

        if !didTypeExternally, !didFailTextDelivery, !stopOverlay.didRequestHide {
            self.hideOverlayAfterOutput()
        }
        if !shouldTypeExternally {
            self.logPipelineCompletion(
                outcome: outputRoute == .cancelled ? "cancelled" : (shouldPersistOutputs ? "internal_editor" : "sandbox"),
                pipelineID: pipelineID,
                pipelineStartedAt: pipelineStartedAt,
                textReadyAt: finalTextReadyAt
            )
        }
    }

    private func prepareOverlayForASRStop(
        shouldHideOverlayOnStop: Bool, lifecycleID: UInt64
    ) -> (didRequestHide: Bool, onFinalTranscriptionStarted: (@MainActor () -> Void)?) {
        if shouldHideOverlayOnStop {
            DebugLogger.shared.debug("Hiding dictation overlay at stop path", source: "ContentView")
            self.hideOverlayAsync(reason: "stop_path")
            return (true, nil)
        }

        guard self.asr.isFinalTranscriptionReady else {
            DebugLogger.shared.debug("Showing transcription processing state", source: "ContentView")
            self.appBench("processing_ui_request status=Transcribing")
            self.menuBarManager.setProcessing(true)
            NotchOverlayManager.shared.updateTranscriptionText("Transcribing")
            self.appBench("processing_ui_requested status=Transcribing")
            return (false, nil)
        }

        // Own the overlay before isRunning changes, but publish processing UI
        // only after final ASR has entered its executor.
        self.menuBarManager.reserveProcessingOverlay()
        self.appBench("processing_ui_reserved trigger=warm_final_asr")
        let onFinalTranscriptionStarted: @MainActor () -> Void = {
            guard self.overlayLifecycleID == lifecycleID, self.cancelledOutputLifecycleID != lifecycleID else { return }
            self.menuBarManager.flushDeferredStoppedRecordingState()
            self.appBench("processing_ui_request status=Transcribing trigger=final_executor")
            self.menuBarManager.setProcessing(true)
            NotchOverlayManager.shared.updateTranscriptionText("Transcribing")
            self.appBench("processing_ui_requested status=Transcribing trigger=final_executor")
        }
        return (false, onFinalTranscriptionStarted)
    }

    private func holdStopUIInvalidation(whileProcessing: Bool) -> UInt64? {
        whileProcessing ? self.asr.holdStopUIInvalidationForOutputPipeline() : nil
    }

    private func releaseStopUIInvalidation(_ generation: UInt64?) {
        guard let generation else { return }
        self.asr.releaseStopUIInvalidationForOutputPipeline(generation)
    }

    private func hideOverlayForDispatchedPaste(shouldHide: Bool, lifecycleID: UInt64) {
        guard shouldHide, self.overlayLifecycleID == lifecycleID else { return }
        self.appBench("overlay_hide_request reason=paste_dispatched")
        self.menuBarManager.beginProcessingCompletionAndHideOverlay()
    }

    private func handleTypingDelivery(
        _ outcome: TypingService.DeliveryOutcome,
        pipelineID: String,
        pipelineStartedAt: TimeInterval,
        textReadyAt: TimeInterval,
        shouldHideOverlay: Bool,
        expectedOverlayLifecycleID: UInt64
    ) {
        self.logPipelineCompletion(
            outcome: outcome.pipelineLogOutcome,
            pipelineID: pipelineID,
            pipelineStartedAt: pipelineStartedAt,
            textReadyAt: textReadyAt
        )
        guard shouldHideOverlay else { return }
        guard self.overlayLifecycleID == expectedOverlayLifecycleID else {
            self.appBench(
                "overlay_hide_skipped reason=delivery_complete staleLifecycle=\(expectedOverlayLifecycleID) currentLifecycle=\(self.overlayLifecycleID)"
            )
            return
        }
        // Preserve delivery-timed dismissal for the send-suppressed status path.
        // Ordinary dictation already hid in the dispatch turn and returns above.
        self.appBench("overlay_hide_request reason=delivery_complete outcome=\(outcome)")
        self.menuBarManager.beginProcessingCompletionAndHideOverlay()
    }

    private func logPipelineCompletion(
        outcome: String,
        pipelineID: String,
        pipelineStartedAt: TimeInterval,
        textReadyAt: TimeInterval
    ) {
        let finishedAt = ProcessInfo.processInfo.systemUptime
        DebugLogger.shared.info(
            "PIPELINE_SUMMARY id=\(pipelineID) t=\(finishedAt) " +
                "stopToReadyMs=\((textReadyAt - pipelineStartedAt) * 1000) readyToDeliveryMs=\((finishedAt - textReadyAt) * 1000) " +
                "totalMs=\((finishedAt - pipelineStartedAt) * 1000) outcome=\(outcome)",
            source: "AppBenchmark"
        )
    }

    private func recordCompletedDictationPerformance(
        route: DictationOutputRoute,
        pipelineStartedAt: TimeInterval,
        readyAt: TimeInterval = ProcessInfo.processInfo.systemUptime,
        transcriptionDurationMilliseconds: Int?,
        outcome: String
    ) {
        guard route == .normal else { return }
        let readyMilliseconds = Int(((readyAt - pipelineStartedAt) * 1000).rounded())
        DebugLogger.shared.info(
            DictationPerformanceLogSummary.line(
                asrMilliseconds: transcriptionDurationMilliseconds,
                readyMilliseconds: readyMilliseconds,
                outcome: outcome
            ),
            source: "AppBenchmark"
        )
    }

    private func recordEmptyDictationPerformance(startedAt: TimeInterval, asrMs: Int?) {
        self.recordCompletedDictationPerformance(
            route: .normal,
            pipelineStartedAt: startedAt,
            transcriptionDurationMilliseconds: asrMs,
            outcome: self.asr.lastStopOutcome == .failed ? "asr_failed" : "empty"
        )
    }

    private func hideOverlayAfterOutput() {
        self.hideOverlayAsync(reason: "after_output")
    }

    private func updateSpokenSendIndicatorForFinalParse(shouldSend: Bool) {
        if shouldSend, NotchContentState.shared.spokenSendIndicatorState == .sending {
            return
        }
        NotchContentState.shared.setSpokenSendIndicatorState(shouldSend ? .detected : .hidden)
    }

    private func showTextDeliveryFailure(_ failure: TextDeliveryFailure, transcript: String) {
        let failure = failure != .emptyText && !AXIsProcessTrusted() ? TextDeliveryFailure.accessibilityNotTrusted : failure
        DebugLogger.shared.warning("Text delivery failed: \(failure.rawValue)", source: "ContentView")
        NotchContentState.shared.recordTextDeliveryFailure(failure, transcript: transcript)
        guard failure.userFacingMessage != nil else {
            self.hideOverlayAfterOutput()
            return
        }
        self.menuBarManager.finishProcessingKeepingOverlayVisible()
    }

    private func advanceOverlayLifecycle() {
        self.spokenSendAutoStopTask?.cancel()
        self.spokenSendAutoStopTask = nil
        self.stopSpokenSendVoiceActivityMonitoring()
        self.spokenSendAutoStopTriggered = false
        self.spokenSendArming.reset()
        self.spokenSendCountdownStartedAt = nil
        self.spokenSendLastVoiceActivityAt = ProcessInfo.processInfo.systemUptime
        self.overlayLifecycleID &+= 1
        NotchContentState.shared.clearTextDeliveryFailure()
    }

    private func handleSpokenSendPartialTranscription(_ text: String) {
        guard self.settings.spokenSendEnabled else { return }
        let isDictationMode = self.activeRecordingMode == .dictate
        let isEligible = isDictationMode &&
            self.cancelledOutputLifecycleID != self.overlayLifecycleID &&
            self.currentDictationOutputRouteForHotkeyStop() == .normal &&
            self.asr.isRunning &&
            !self.spokenSendAutoStopTriggered
        let isArmed = self.spokenSendArming.update(
            partial: text,
            isEligible: isEligible,
            phrase: self.settings.spokenSendPhrase
        )

        guard self.settings.spokenSendImmediatelyEnabled else {
            if isEligible {
                NotchContentState.shared.setSpokenSendIndicatorState(isArmed ? .detected : .hidden)
            }
            return
        }

        guard isArmed else {
            self.spokenSendAutoStopTask?.cancel()
            self.spokenSendAutoStopTask = nil
            self.stopSpokenSendVoiceActivityMonitoring()
            self.spokenSendCountdownStartedAt = nil
            if !self.spokenSendAutoStopTriggered,
               NotchContentState.shared.spokenSendIndicatorState == .countingDown
            {
                NotchContentState.shared.setSpokenSendIndicatorState(.hidden)
            }
            return
        }

        guard self.spokenSendAutoStopTask == nil else {
            return
        }

        let expectedOverlayLifecycleID = self.overlayLifecycleID
        let countdownStartedAt = ProcessInfo.processInfo.systemUptime
        self.spokenSendCountdownStartedAt = countdownStartedAt
        self.spokenSendLastVoiceActivityAt = countdownStartedAt
        self.startSpokenSendVoiceActivityMonitoring()
        let expectedCountdownID = NotchContentState.shared.beginSpokenSendCountdown()
        self.spokenSendAutoStopTask = Task { @MainActor in
            // Keep one countdown across harmless streaming refinements such as punctuation or casing.
            try? await Task.sleep(nanoseconds: SpokenSendParser.immediateStopSettleNanoseconds)
            let quietDuration = ProcessInfo.processInfo.systemUptime - self.spokenSendLastVoiceActivityAt
            guard !Task.isCancelled,
                  self.overlayLifecycleID == expectedOverlayLifecycleID,
                  NotchContentState.shared.spokenSendCountdownID == expectedCountdownID,
                  self.asr.isRunning,
                  self.activeRecordingMode == .dictate,
                  self.currentDictationOutputRouteForHotkeyStop() == .normal,
                  !self.spokenSendAutoStopTriggered,
                  SpokenSendParser.canCompleteImmediateStop(
                      self.asr.partialTranscription,
                      phrase: self.settings.spokenSendPhrase,
                      spokenSendEnabled: self.settings.spokenSendEnabled,
                      sendImmediatelyEnabled: self.settings.spokenSendImmediatelyEnabled,
                      quietDuration: quietDuration,
                      armedText: self.spokenSendArming.armedText
                  )
            else {
                if self.overlayLifecycleID == expectedOverlayLifecycleID,
                   NotchContentState.shared.spokenSendCountdownID == expectedCountdownID
                {
                    self.spokenSendAutoStopTask = nil
                    self.stopSpokenSendVoiceActivityMonitoring()
                    self.spokenSendCountdownStartedAt = nil
                    if NotchContentState.shared.spokenSendIndicatorState == .countingDown {
                        NotchContentState.shared.setSpokenSendIndicatorState(.hidden)
                    }
                }
                return
            }

            self.spokenSendAutoStopTask = nil
            self.stopSpokenSendVoiceActivityMonitoring()
            self.spokenSendCountdownStartedAt = nil
            self.spokenSendAutoStopTriggered = true
            NotchContentState.shared.setSpokenSendIndicatorState(.sending)
            DebugLogger.shared.info("Spoken Send countdown completed; stopping dictation", source: "ContentView")
            await self.stopAndProcessTranscription(route: .normal)
        }
    }

    private func handleSpokenSendAudioLevel(_ level: CGFloat) {
        guard SpokenSendParser.isMeaningfulVoiceActivity(level) else { return }

        let activityAt = ProcessInfo.processInfo.systemUptime
        self.spokenSendLastVoiceActivityAt = activityAt
        guard let countdownStartedAt = self.spokenSendCountdownStartedAt,
              SpokenSendParser.shouldCancelCountdownForVoiceActivity(
                  countdownStartedAt: countdownStartedAt,
                  voiceActivityAt: activityAt
              ),
              self.spokenSendAutoStopTask != nil
        else {
            return
        }

        self.spokenSendAutoStopTask?.cancel()
        self.spokenSendAutoStopTask = nil
        self.stopSpokenSendVoiceActivityMonitoring()
        self.spokenSendCountdownStartedAt = nil
        if NotchContentState.shared.spokenSendIndicatorState == .countingDown {
            NotchContentState.shared.setSpokenSendIndicatorState(.hidden)
        }
    }

    private func startSpokenSendVoiceActivityMonitoring() {
        guard self.spokenSendVoiceActivityCancellable == nil else { return }
        self.spokenSendVoiceActivityCancellable = self.asr.audioLevelPublisher
            .receive(on: RunLoop.main)
            .sink { level in
                self.handleSpokenSendAudioLevel(level)
            }
    }

    private func stopSpokenSendVoiceActivityMonitoring() {
        self.spokenSendVoiceActivityCancellable?.cancel()
        self.spokenSendVoiceActivityCancellable = nil
    }

    private func hideOverlayAsync(reason: String) {
        let expectedOverlayLifecycleID = self.overlayLifecycleID
        self.appBench("overlay_hide_request reason=\(reason) lifecycle=\(expectedOverlayLifecycleID)")
        Task { @MainActor in
            guard self.overlayLifecycleID == expectedOverlayLifecycleID else {
                self.appBench(
                    "overlay_hide_skipped reason=\(reason) staleLifecycle=\(expectedOverlayLifecycleID) currentLifecycle=\(self.overlayLifecycleID)"
                )
                return
            }

            let overlayHideStartedAt = ProcessInfo.processInfo.systemUptime
            await self.menuBarManager.finishProcessingAndHideOverlay()
            self.appBench(
                "overlay_hidden reason=\(reason) elapsedMs=\(Int(((ProcessInfo.processInfo.systemUptime - overlayHideStartedAt) * 1000).rounded()))"
            )
        }
    }

    private var isOnboardingVoicePlaygroundStepActive: Bool {
        let onboardingPlaygroundStep = OnboardingStep.howToDictate.rawValue
        return !self.settings.onboardingCompleted &&
            self.settings.onboardingCurrentStep == onboardingPlaygroundStep
    }

    private func currentDictationOutputRouteForHotkeyStop() -> DictationOutputRoute {
        let isDictationMode = self.activeRecordingMode == .dictate

        if OnboardingDictationOutputPolicy.usesSandbox(
            onboardingPracticeActive: self.isOnboardingVoicePlaygroundStepActive,
            isDictation: isDictationMode,
            targetProcessID: NotchContentState.shared.recordingTargetPID,
            dictateOnProcessID: ProcessInfo.processInfo.processIdentifier
        ) {
            return .onboardingSandbox
        }
        return .normal
    }

    private func reprocessLastDictation() {
        guard let last = LastTranscriptionStore.shared.latest else {
            DebugLogger.shared.info("Actions: Reprocess requested but no transcription is available", source: "ContentView")
            return
        }

        let rawText = last.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawText.isEmpty else {
            DebugLogger.shared.info("Actions: Reprocess skipped because latest raw text is empty", source: "ContentView")
            return
        }

        DebugLogger.shared.info("Actions: Reprocessing latest dictation", source: "ContentView")
        Task { @MainActor in
            await self.reprocessDictationText(rawText)
        }
    }

    private func copyLastDictation() {
        guard let text = LastTranscriptionStore.shared.latestClipboardText else {
            DebugLogger.shared.info("Actions: Copy requested but no transcription is available", source: "ContentView")
            return
        }

        _ = ClipboardService.copyToClipboard(text)
        DebugLogger.shared.info("Actions: Copied latest transcription to clipboard", source: "ContentView")
    }

    /// Re-inserts the most recent transcription into the focused text field using the same
    /// clipboard-free insertion path as live dictation. Unlike copy, this never touches the
    /// system clipboard, and unlike reprocess, it pastes the existing text verbatim (no
    /// reformatting). Useful when the original auto-insert dropped the tail.
    private func pasteLastDictation() {
        // Prefer the processed text (what was actually delivered),
        // falling back to raw when it is empty.
        guard let text = LastTranscriptionStore.shared.latestClipboardText else {
            DebugLogger.shared.info("Actions: Paste requested but no transcription is available", source: "ContentView")
            return
        }

        Task { @MainActor in
            // Only one paste may be pending at a time. Because the paste waits for the modifier keys
            // to release, a quick double/triple-tap of the chord would otherwise queue several Tasks
            // that all insert at once on release. This collapses them to a single paste while still
            // allowing a deliberate repeat (press, it lands, then press again).
            guard !Self.isPasteLastInProgress else {
                DebugLogger.shared.info("Actions: Paste skipped - a paste is already pending", source: "ContentView")
                return
            }
            Self.isPasteLastInProgress = true
            defer { Self.isPasteLastInProgress = false }

            // The hotkey fires on key-down while its own modifier keys (e.g. ⌘⌃) are still
            // physically held. Synthesizing text in that state makes the target app treat the
            // characters as keyboard shortcuts and drop them, so the paste lands once the keys are
            // released — effectively "paste when you let go". The timeout is generous so a normal
            // hold (or a quick repeated press) still pastes on release; it only aborts if a modifier
            // is genuinely stuck, rather than typing a corrupted/destructive shortcut sequence.
            guard await Self.waitForHotkeyModifiersReleased(timeout: 5) else {
                DebugLogger.shared.info("Actions: Paste aborted - modifier keys still held after timeout", source: "ContentView")
                return
            }

            // Re-check here rather than only at the hotkey trigger: the overlay menu entry point
            // has no pre-check, and the wait above may have elapsed since the trigger fired.
            guard !self.asr.isRunning else {
                DebugLogger.shared.info("Actions: Paste skipped - recording in progress", source: "ContentView")
                return
            }

            // Paste Last is a new insertion at the current cursor, independent of
            // the previous recording's saved target. Never restore that older focus here.
            guard let targetPID = TypingService.currentFocusedPID(), targetPID != ProcessInfo.processInfo.processIdentifier else {
                DebugLogger.shared.info("Actions: Paste skipped - no external target field available", source: "ContentView")
                return
            }
            let appInfo = self.getCurrentAppInfo()
            let outputPlan = ASRService.makeDictationLiteralOutputPlan(
                for: text,
                appName: appInfo.name,
                bundleID: appInfo.bundleId,
                windowTitle: appInfo.windowTitle
            )
            let result = await self.asr.typeOutputPlanToActiveField(
                outputPlan,
                preferredTargetPID: targetPID
            )
            if case let .recoverableFailure(failure) = result {
                self.showTextDeliveryFailure(failure, transcript: text)
            } else {
                DebugLogger.shared.info("Actions: Pasted latest transcription into focused field", source: "ContentView")
            }
        }
    }

    @MainActor
    private func retryTextDelivery(_ transcript: String) async {
        guard !transcript.isEmpty else { return }

        self.menuBarManager.setProcessing(true)
        NotchOverlayManager.shared.updateTranscriptionText("Inserting")
        let typingTarget = self.resolveTypingTargetPID()
        if typingTarget.shouldRestoreOriginalFocus,
           !(await self.prepareRecordingTargetForDelivery(transcript, keepBackup: SettingsStore.shared.copyTranscriptionToClipboard))
        {
            self.showTextDeliveryFailure(.targetRestoreFailed, transcript: transcript)
            return
        }

        let result = await self.asr.typeTextToActiveField(
            transcript,
            preferredTargetPID: typingTarget.pid,
            preserveTranscriptOnClipboard: SettingsStore.shared.copyTranscriptionToClipboard
        )
        if case let .recoverableFailure(failure) = result {
            self.showTextDeliveryFailure(failure, transcript: transcript)
        } else {
            self.hideOverlayAfterOutput()
        }
    }

    /// Guards against overlapping paste insertions: only one "paste last transcription" may be
    /// pending at a time (see pasteLastDictation). A rapid re-tap while one is still
    /// waiting for the modifier keys to release is ignored rather than queuing a duplicate insert.
    /// Only ever touched on the main actor.
    private static var isPasteLastInProgress = false

    /// Polls until the keyboard modifier keys are released, returning `true` once they are, or
    /// `false` if the timeout elapses with keys still held. Used before synthesizing a paste so the
    /// inserted characters aren't swallowed as modifier+key shortcuts.
    private static func waitForHotkeyModifiersReleased(timeout: TimeInterval) async -> Bool {
        let relevant: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn]
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            let flags = CGEventSource.flagsState(.combinedSessionState)
            if flags.isDisjoint(with: relevant) {
                return true
            }
            try? await Task.sleep(nanoseconds: 15_000_000) // 15ms
        }
        return false
    }

    private func reprocessDictationText(_ transcribedText: String) async {
        // If live recording is still active, stop it first so reprocess does not
        // leave ASR running in the background (which causes the next hotkey press
        // to behave like a stop instead of start).
        if self.asr.isRunning {
            DebugLogger.shared.info("Actions: stopping active recording before reprocess", source: "ContentView")
            await self.asr.stopWithoutTranscription()
        }

        self.setActiveRecordingMode(.dictate)
        self.menuBarManager.setProcessing(true)
        NotchOverlayManager.shared.updateTranscriptionText("Reprocessing...")

        let appInfo = self.getCurrentAppInfo()
        let punctuationFormattedText = ASRService.applySpokenPunctuationFormatting(
            transcribedText,
            appName: appInfo.name,
            bundleID: appInfo.bundleId,
            windowTitle: appInfo.windowTitle
        )
        let textNormalizer = await DictationTextNormalizationService.shared.formatter(for: punctuationFormattedText)
        let normalizedTranscribedText = textNormalizer.normalize(punctuationFormattedText, phase: .beforeCleanup)
        var finalText = normalizedTranscribedText
        finalText = textNormalizer.preservingLiteralCommands(in: finalText, from: normalizedTranscribedText)
        finalText = ASRService.applyDictationLiteralFormatting(
            finalText,
            appName: appInfo.name,
            bundleID: appInfo.bundleId,
            windowTitle: appInfo.windowTitle
        )
        finalText = ASRService.applyGAAVFormatting(finalText)
        let precedingText = SettingsStore.shared.needsDictationFormattingContext
            ? TypingService.textBeforeCursorInFocusedField()
            : ""
        finalText = ASRService.applyContinuousDictationFormatting(finalText, precedingText: precedingText)
        finalText = textNormalizer.normalize(finalText, phase: .afterCleanup)
        finalText = ASRService.applyTerminalLiteralAutocompleteSpacing(
            finalText,
            appName: appInfo.name,
            bundleID: appInfo.bundleId,
            windowTitle: appInfo.windowTitle
        )
        self.recordingPrecedingText = ""
        let outputPlan = ASRService.makeDictationLiteralOutputPlan(
            for: finalText,
            appName: appInfo.name,
            bundleID: appInfo.bundleId,
            windowTitle: appInfo.windowTitle
        )

        LastTranscriptionStore.shared.record(
            rawText: transcribedText,
            processedText: finalText
        )

        let targetContext = TypingService.captureRecordingTargetContext()
        NotchContentState.shared.recordingTargetContext = targetContext
        NotchContentState.shared.recordingTargetPID = targetContext?.pid

        let frontmostApp = NSWorkspace.shared.frontmostApplication
        let isFluidFrontmost = frontmostApp?.bundleIdentifier?.contains("fluid") == true
        let shouldTypeExternally = !isFluidFrontmost || self.isTranscriptionFocused == false
        if shouldTypeExternally {
            let typingTarget = self.resolveTypingTargetPID()
            if typingTarget.shouldRestoreOriginalFocus {
                guard await self.prepareRecordingTargetForDelivery(finalText, keepBackup: SettingsStore.shared.copyTranscriptionToClipboard) else {
                    self.showTextDeliveryFailure(.targetRestoreFailed, transcript: finalText)
                    return
                }
            }
            let result = await self.asr.typeOutputPlanToActiveField(
                outputPlan,
                preferredTargetPID: typingTarget.pid,
                preserveTranscriptOnClipboard: SettingsStore.shared.copyTranscriptionToClipboard
            )
            if case let .recoverableFailure(failure) = result {
                self.showTextDeliveryFailure(failure, transcript: finalText)
                return
            }
        } else {
            await PasteDeliveryCoordinator.shared.copyBackup(finalText, enabled: SettingsStore.shared.copyTranscriptionToClipboard)
        }

        NotchOverlayManager.shared.updateTranscriptionText("")
        self.hideOverlayAfterOutput()

        self.clearActiveRecordingMode()
    }

    private func setActiveRecordingMode(_ mode: ActiveRecordingMode) {
        self.activeRecordingMode = mode
    }

    private func clearActiveRecordingMode() {
        self.setActiveRecordingMode(.none)
    }

    /// Capture app context at start to avoid mismatches if the user switches apps mid-session
    private func startRecording() -> Task<Void, Never>? {
        guard self.processingDictationLifecycleID == nil else { return nil }
        guard !self.presentExclusiveActivityBlockIfNeeded() else { return nil }
        let model = SettingsStore.shared.selectedSpeechModel
        DebugLogger.shared.info(
            "ContentView: startRecording() for model=\(model.displayName), supportsStreaming=\(model.supportsStreaming)",
            source: "ContentView"
        )
        guard !self.asr.isRunningOrStarting else {
            DebugLogger.shared.debug("ContentView: start ignored because capture is already active", source: "ContentView")
            return nil
        }
        self.advanceOverlayLifecycle()
        self.setActiveRecordingMode(.dictate)
        let shouldShowDictationOverlay = self.asr.micStatus == .authorized
        let shouldPlayStartSound = self.asr.micStatus == .authorized

        // Ensure normal dictation mode is set
        if shouldShowDictationOverlay {
            self.menuBarManager.setOverlayMode(.dictation)
            self.menuBarManager.showRecordingOverlayImmediately()
            DebugLogger.shared.benchmark(
                "APP_BENCH",
                message: "overlay_phase phase=connecting",
                source: "AppBenchmark"
            )
        }

        let captureOverlayLifecycleID = self.overlayLifecycleID
        let captureTask = Task {
            guard !Task.isCancelled else {
                self.clearCancelledCaptureStart(lifecycleID: captureOverlayLifecycleID, mode: .dictate)
                return
            }
            let startOutcome = await self.asr.start(onCaptureStarted: {
                if shouldPlayStartSound {
                    TranscriptionSoundPlayer.shared.playStartSound()
                }
                self.captureRecordingContext()
                DebugLogger.shared.benchmark(
                    "APP_BENCH",
                    message: "overlay_phase phase=recording trigger=first_pcm",
                    source: "AppBenchmark"
                )
            })
            guard !Task.isCancelled else {
                self.clearCancelledCaptureStart(lifecycleID: captureOverlayLifecycleID, mode: .dictate)
                return
            }
            if startOutcome == .failed {
                self.menuBarManager.hideRecordingOverlayImmediately(reason: "asr_start_failed")
            }
        }

        // Pre-load model in background while recording (avoids 10s freeze on stop)
        Task {
            do {
                DebugLogger.shared.debug("ContentView: pre-load model task started", source: "ContentView")
                try await self.asr.ensureAsrReady()
                DebugLogger.shared.debug("Model pre-loaded during recording", source: "ContentView")
            } catch {
                DebugLogger.shared.error("Failed to pre-load model: \(error)", source: "ContentView")
            }
        }
        return captureTask
    }

    private func awaitCaptureStart(_ captureTask: Task<Void, Never>?) async {
        guard let captureTask else { return }
        await withTaskCancellationHandler {
            await captureTask.value
        } onCancel: {
            captureTask.cancel()
        }
    }

    private func clearCancelledCaptureStart(lifecycleID: UInt64, mode: ActiveRecordingMode) {
        guard self.overlayLifecycleID == lifecycleID,
              !self.asr.isRunningOrStarting,
              self.activeRecordingMode == mode || self.activeRecordingMode == .none
        else { return }
        self.clearActiveRecordingMode()
        self.menuBarManager.hideRecordingOverlayImmediately(reason: "capture_start_cancelled")
    }

    private func presentExclusiveActivityBlockIfNeeded() -> Bool {
        guard let activity = self.asr.activeExclusiveActivity else { return false }
        let message = "Wait for the active \(activity.displayName) to finish."
        self.asr.errorTitle = "Dictation Unavailable"
        self.asr.errorMessage = message
        self.asr.showError = true
        AccessibilityNotification.Announcement("Dictation unavailable. \(message)").post()
        DebugLogger.shared.info(
            "ContentView: dictation start blocked by \(activity.rawValue)",
            source: "ContentView"
        )
        return true
    }

    /// Restores only the window and element captured when recording started.
    private func prepareRecordingTargetForDelivery(_ transcript: String, keepBackup: Bool, needsRestoration: Bool = true, isOutputValid: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        guard isOutputValid() else { return false }
        guard needsRestoration else { return true }
        return await PasteDeliveryCoordinator.shared.prepareForDelivery(transcript, preserveTranscriptOnClipboard: keepBackup, isOutputValid: isOutputValid) {
            await self.restoreFocusToRecordingTarget(isOutputValid: isOutputValid)
        }
    }

    private func restoreFocusToRecordingTarget(isOutputValid: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        guard let context = NotchContentState.shared.recordingTargetContext else { return false }
        let pid = context.pid
        let startedAt = ProcessInfo.processInfo.systemUptime
        self.appBench("focus_restore_start targetPID=\(pid)")
        let result = await TypingService.prepareTargetForDelivery(context, isOutputValid: isOutputValid)
        self.appBench(
            "focus_restore_result result=\(result.rawValue) elapsedMs=\(Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1000).rounded()))"
        )
        DebugLogger.shared.debug(
            "Restore focus result: \(result.rawValue), targetPID: \(pid)",
            source: "ContentView"
        )
        self.appBench("focus_restore_settle_done delayMs=0")
        return result.isReady
    }

    // MARK: - ASR Model Management

    /// Manual download trigger - downloads models when user clicks button
    private func downloadModels() async {
        DebugLogger.shared.debug("User initiated model download", source: "ContentView")

        do {
            try await self.asr.ensureAsrReady()
            DebugLogger.shared.info("Model download completed successfully", source: "ContentView")
        } catch {
            DebugLogger.shared.error("Failed to download models: \(error)", source: "ContentView")
        }
    }

    /// Delete models from disk
    private func deleteModels() async {
        DebugLogger.shared.debug("User initiated model deletion", source: "ContentView")

        do {
            try await self.asr.clearModelCache()
            DebugLogger.shared.info("Models deleted successfully", source: "ContentView")
        } catch {
            DebugLogger.shared.error("Failed to delete models: \(error)", source: "ContentView")
        }
    }

    // MARK: - ASR Model Preloading

    private func preloadASRModel() async {
        // DEPRECATED: No longer auto-loads on startup - models downloaded manually
        DebugLogger.shared.debug("Skipping auto-preload - models downloaded manually via UI", source: "ContentView")
    }

    private func initializeHotkeyManagerIfNeeded() {
        NotchContentState.shared.onReprocessLastRequested = {
            self.reprocessLastDictation()
        }
        NotchContentState.shared.onCopyLastRequested = {
            self.copyLastDictation()
        }
        NotchContentState.shared.onPasteLastRequested = {
            self.pasteLastDictation()
        }
        NotchContentState.shared.onRetryTextDeliveryRequested = { transcript in
            Task { @MainActor in
                await self.retryTextDelivery(transcript)
            }
        }
        NotchContentState.shared.onOpenPreferencesRequested = {
            self.menuBarManager.openPreferencesFromUI()
        }
        NotchContentState.shared.onCancelRequested = {
            _ = self.handleCancelShortcut()
        }

        guard self.hotkeyManager == nil else { return }

        self.hotkeyManager = GlobalHotkeyManager(
            asrService: self.asr,
            primaryShortcuts: self.primaryDictationShortcuts,
            startRecordingCallback: {
                DebugLogger.shared.debug("ContentView: startRecordingCallback invoked by hotkey", source: "ContentView")
                await self.awaitCaptureStart(self.startRecording())
            },
            dictationModeCallback: {
                DebugLogger.shared.info("Dictate mode triggered", source: "ContentView")
                DebugLogger.shared.debug(
                    "ContentView: selected model for dictate hotkey=\(SettingsStore.shared.selectedSpeechModel.displayName)",
                    source: "ContentView"
                )
                await self.awaitCaptureStart(self.beginDictationRecording())
            },
            stopAndProcessCallback: { toggleStopRequestedAt in
                let route = self.currentDictationOutputRouteForHotkeyStop()
                DebugLogger.shared.info("Hotkey stop callback using route: \(route.rawValue)", source: "ContentView")
                await self.stopAndProcessTranscription(
                    route: route,
                    toggleStopRequestedAt: toggleStopRequestedAt
                )
            },
            isDictateRecordingProvider: {
                self.activeRecordingMode == .dictate
            },
            isShortcutCaptureActiveProvider: {
                self.isRecordingAnyShortcutCapture
            },
            shortcutCaptureHandler: {
                self.handleShortcutCaptureEvent($0)
            }
        )
        self.hotkeyManager?.registerDebugToggleTriggerIfEnabled()

        self.hotkeyManagerInitialized = self.hotkeyManager?.validateEventTapHealth() ?? false

        self.hotkeyManager?.setHotkeyMode(self.hotkeyMode)

        // Set cancel callback for Escape key handling (closes transient UI, resets recording state)
        // Distinguishes suggestion dismissal from recording cancellation.
        self.hotkeyManager?.setCancelCallback {
            self.handleCancelShortcutResult()
        }

        // Re-insert the most recent transcription on demand (no clipboard involved).
        self.hotkeyManager?.setPasteLastTranscriptionCallback {
            self.pasteLastDictation()
        }

        // Monitor initialization status
        Task {
            // Give some time for initialization
            try? await Task.sleep(nanoseconds: 3_000_000_000) // 3 seconds

            await MainActor.run {
                self.hotkeyManagerInitialized = self.hotkeyManager?.validateEventTapHealth() ?? false
                DebugLogger.shared.debug("Initial hotkey manager health check: \(self.hotkeyManagerInitialized)", source: "ContentView")

                // If still not initialized and accessibility is enabled, try reinitializing
                if !self.hotkeyManagerInitialized && self.accessibilityEnabled {
                    self.hotkeyManagerInitialized = self.hotkeyManager?.validateEventTapHealth() ?? false
                    DebugLogger.shared.debug("Initial hotkey manager health check: \(self.hotkeyManagerInitialized)", source: "ContentView")

                    // If still not initialized and accessibility is enabled, try reinitializing
                    if !self.hotkeyManagerInitialized && self.accessibilityEnabled {
                        DebugLogger.shared.debug("Hotkey manager not healthy, attempting reinitalization", source: "ContentView")
                        self.hotkeyManager?.reinitialize()
                    }
                }
            }
        }
    }

    @discardableResult
    private func handleCancelShortcut() -> Bool {
        self.handleCancelShortcutResult() != .unhandled
    }

    private func handleCancelShortcutResult() -> GlobalHotkeyManager.CancelHandlingResult {
        var handled = false

        if DictionaryCorrectionOverlayController.shared.isPresented {
            DictionaryCorrectionOverlayController.shared.dismiss()
            return .dismissedOverlay
        }

        if let lifecycleID = self.processingDictationLifecycleID {
            // A stop already owns the audio; suppress its pending output without stopping again.
            self.cancelledOutputLifecycleID = lifecycleID
            handled = true
        } else if self.asr.isRunningOrStarting {
            Task {
                await self.asr.stopWithoutTranscription()
            }
            self.clearActiveRecordingMode()
            handled = true
        } else if self.activeRecordingMode != .none {
            self.clearActiveRecordingMode()
            handled = true
        }

        if handled || NotchOverlayManager.shared.isBottomOverlayVisible || NotchOverlayManager.shared.isOverlayVisible {
            self.menuBarManager.beginProcessingCompletionAndHideOverlay()
            handled = true
        }
        if handled {
            self.spokenSendAutoStopTask?.cancel()
            self.spokenSendAutoStopTask = nil
            self.stopSpokenSendVoiceActivityMonitoring()
            self.spokenSendCountdownStartedAt = nil
            self.hotkeyManager?.resetModifierOnlyShortcutTracking(reason: .cancel)
        }
        return handled ? .cancelled : .unhandled
    }

    // Deprecated: hotkey persistence is handled via SettingsStore
}

// SidebarItem enum moved to top of file

// AudioDevice and AudioHardwareObserver moved to Services/AudioDeviceService.swift

// MARK: - ContentView Playground & Onboarding Helpers

extension ContentView {
    private func canBeginDictationRecording() -> Bool {
        guard self.processingDictationLifecycleID == nil else { return false }
        guard !self.presentExclusiveActivityBlockIfNeeded() else { return false }
        return !self.asr.isRunningOrStarting && !self.asr.isDictionaryTrainingCaptureActive
    }

    private func beginDictationRecording() -> Task<Void, Never>? {
        guard self.canBeginDictationRecording() else { return nil }
        let mode = ActiveRecordingMode.dictate
        DebugLogger.shared.debug("Begin dictation recording", source: "ContentView")
        DebugLogger.shared.debug("CLOSE_DETAIL nextStartRequested uptime=\(ProcessInfo.processInfo.systemUptime)", source: "StopTiming")
        self.appBench("begin_recording mode=\(mode.rawValue)")
        if self.isOnboardingVoicePlaygroundStepActive {
            self.asr.finalText = ""
            self.settings.onboardingPlaygroundValidated = false
            self.settings.onboardingPlaygroundSkipped = false
            self.settings.playgroundUsed = false
            self.playgroundUsed = false
        }
        self.setActiveRecordingMode(mode)

        guard !self.asr.isRunningOrStarting else {
            self.appBench("asr_start_skipped reason=already_running_or_starting")
            return nil
        }
        self.advanceOverlayLifecycle()
        if self.asr.micStatus == .authorized {
            self.appBench("overlay_mode_request mode=Dictation")
            self.menuBarManager.setOverlayMode(.dictation)
            self.menuBarManager.showRecordingOverlayImmediately()
            self.appBench("overlay_mode_requested mode=Dictation")
            self.appBench("overlay_phase phase=connecting")
        }
        let captureOverlayLifecycleID = self.overlayLifecycleID
        return Task {
            guard !Task.isCancelled else {
                self.clearCancelledCaptureStart(lifecycleID: captureOverlayLifecycleID, mode: mode)
                return
            }
            let asrStartStartedAt = ProcessInfo.processInfo.systemUptime
            DebugLogger.shared.benchmark("APP_BENCH", message: "asr_start_call", source: "AppBenchmark")
            let startOutcome = await self.asr.start(onCaptureStarted: {
                if SettingsStore.shared.enableTranscriptionSounds {
                    TranscriptionSoundPlayer.shared.playStartSound()
                }
                self.captureRecordingContext()
                self.appBench("overlay_phase phase=recording trigger=first_pcm")
            })
            guard !Task.isCancelled else {
                self.clearCancelledCaptureStart(lifecycleID: captureOverlayLifecycleID, mode: mode)
                return
            }
            if startOutcome == .failed {
                self.menuBarManager.hideRecordingOverlayImmediately(reason: "asr_start_failed")
            }
            DebugLogger.shared.benchmark(
                "APP_BENCH",
                message: "asr_start_return elapsedMs=\(Int(((ProcessInfo.processInfo.systemUptime - asrStartStartedAt) * 1000).rounded()))",
                source: "AppBenchmark"
            )
        }
    }

    private func benchmarkLoadAverage() -> String {
        var loadAverages = [Double](repeating: 0, count: 3)
        let loadSampleCount = getloadavg(&loadAverages, 3)
        return loadSampleCount > 0 ? String(format: "%.1f", loadAverages[0]) : "nil"
    }

    private func appBench(_ message: @autoclosure () -> String) {
        DebugLogger.shared.benchmark("APP_BENCH", message: message(), source: "AppBenchmark")
    }

    private func getModelStatusText() -> String {
        if self.asr.isLoadingModel {
            return "Loading model into memory... (30-60 sec)"
        } else if self.asr.isDownloadingModel {
            return "Downloading model... Please wait."
        } else if self.asr.isAsrReady {
            return "Model is ready to use!"
        } else if self.asr.modelsExistOnDisk {
            return "Model cached. Will load on first use."
        } else {
            return "Model will download when needed."
        }
    }

    private var onboardingVoiceModelReady: Bool {
        self.asr.isAsrReady
    }

    private var onboardingMicrophoneReady: Bool {
        self.asr.micStatus == .authorized
    }

    private var onboardingAccessibilityReady: Bool {
        self.accessibilityEnabled
    }

    private var onboardingPlaygroundReady: Bool {
        self.settings.onboardingPlaygroundValidated || self.settings.onboardingPlaygroundSkipped
    }

    @MainActor
    private func revealAppInFinder() {
        let appPath = Bundle.main.bundlePath
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: appPath)])
    }

    private func openApplicationsFolder() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications"))
    }
}

// MARK: - ContentView Accessibility & Lifecycle Helpers

extension ContentView {
    func completeOnboardingIfPossible(selecting target: SidebarItem? = nil) {
        let missingRequirements = self.missingOnboardingCompletionRequirements()
        guard missingRequirements.isEmpty else {
            self.presentOnboardingCompletionBlocked(missingRequirements)
            return
        }

        self.completeOnboarding(selecting: target)
    }

    private func completeOnboarding(selecting target: SidebarItem? = nil) {
        self.settings.onboardingCompleted = true
        self.navigateToApp(target ?? .voiceEngine)
    }

    private func missingOnboardingCompletionRequirements() -> [String] {
        var missing: [String] = []

        if !self.onboardingVoiceModelReady {
            missing.append("voice model")
        }
        if !self.onboardingMicrophoneReady {
            missing.append("microphone access")
        }
        if !self.onboardingAccessibilityReady {
            missing.append("Accessibility access")
        }
        if !self.onboardingPlaygroundReady {
            missing.append("test or skip")
        }

        return missing
    }

    private func presentOnboardingCompletionBlocked(_ missingRequirements: [String]) {
        let missingText = missingRequirements.joined(separator: ", ")
        DebugLogger.shared.warning(
            "Onboarding completion blocked; missing=\(missingText)",
            source: "ContentView"
        )
        self.asr.errorTitle = "Setup Isn't Complete"
        self.asr.errorMessage = "Finish \(missingText) to continue."
        self.asr.showError = true
    }

    func labelFor(status: AVAuthorizationStatus) -> String {
        switch status {
        case .authorized: return "Microphone: Authorized"
        case .denied: return "Microphone: Denied"
        case .restricted: return "Microphone: Restricted"
        case .notDetermined: return "Microphone: Not Determined"
        @unknown default: return "Microphone: Unknown"
        }
    }

    func checkAccessibilityPermissions() -> Bool {
        return AXIsProcessTrusted()
    }

    @discardableResult
    private func refreshAccessibilityPermissionState() -> Bool {
        let trusted = self.checkAccessibilityPermissions()
        let newlyGranted = trusted && !self.accessibilityEnabled
        if trusted != self.accessibilityEnabled {
            self.accessibilityEnabled = trusted
        }
        // Accessibility applies to the running process, so the app keeps running: a restart here
        // would interrupt the voice model that onboarding is still downloading or loading.
        if newlyGranted, self.didOpenAccessibilityPane {
            DebugLogger.shared.info("Accessibility granted from the guided flow; returning to the app", source: "ContentView")
            self.bringMainWindowToFront()
        }
        return trusted
    }

    func openAccessibilitySettings() {
        let requestID = UUID()
        self.accessibilityGuideRequestID = requestID

        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        self.didOpenAccessibilityPane = true
        self.startAccessibilityPolling()
        // The app window stays where the user left it: System Settings comes to the front on its
        // own, and the floating guide panel is what sits next to it.
        self.showAccessibilityGuidePanel(requestID: requestID)
        self.activateSystemSettingsSoon(requestID: requestID)
    }

    private func systemSettingsWindowFrame() -> NSRect? {
        guard let windowList = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        for info in windowList {
            guard (info[kCGWindowOwnerName as String] as? String) == "System Settings",
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let x = bounds["X"] as? CGFloat,
                  let y = bounds["Y"] as? CGFloat,
                  let width = bounds["Width"] as? CGFloat,
                  let height = bounds["Height"] as? CGFloat,
                  width > 0,
                  height > 0
            else {
                continue
            }

            for screen in NSScreen.screens {
                let convertedFrame = NSRect(
                    x: x,
                    y: screen.frame.maxY - y - height,
                    width: width,
                    height: height
                )
                if screen.frame.intersects(convertedFrame) {
                    return convertedFrame
                }
            }

            let convertedY = (NSScreen.main?.frame.maxY ?? 0) - y - height
            return NSRect(x: x, y: convertedY, width: width, height: height)
        }

        return nil
    }

    private func showAccessibilityGuidePanel(requestID: UUID) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
            guard self.accessibilityGuideRequestID == requestID else { return }
            guard !self.refreshAccessibilityPermissionState() else {
                self.finishAccessibilityPermissionFlow()
                return
            }

            let settingsFrame = self.systemSettingsWindowFrame()
            let screen = settingsFrame
                .flatMap { frame in NSScreen.screens.first { $0.frame.intersects(frame) } } ?? NSScreen.main
            guard let screen else { return }

            let visibleFrame = screen.visibleFrame
            let panelWidth = min(max((settingsFrame?.width ?? visibleFrame.width * 0.48) * 0.86, 520), 760)
            let panelHeight: CGFloat = 132
            let gap: CGFloat = 14

            let panelX: CGFloat
            let panelY: CGFloat
            if let settingsFrame {
                panelX = min(
                    visibleFrame.maxX - panelWidth - 16,
                    max(visibleFrame.minX + 16, settingsFrame.midX - (panelWidth / 2))
                )
                panelY = max(visibleFrame.minY + 16, settingsFrame.minY - panelHeight - gap)
            } else {
                panelX = visibleFrame.midX - (panelWidth / 2)
                panelY = visibleFrame.minY + 120
            }

            let frame = NSRect(x: panelX, y: panelY, width: panelWidth, height: panelHeight)
            let panel = self.accessibilityGuidePanel ?? NSPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )

            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.hidesOnDeactivate = false
            panel.contentView = NSHostingView(
                rootView: AccessibilitySettingsFloatingGuideView(
                    appURL: self.draggableAccessibilityAppURL,
                    appName: self.accessibilityAppDisplayName,
                    onReturnToApp: {
                        self.cancelAccessibilityPermissionFlow()
                    },
                    onClose: {
                        self.cancelAccessibilityPermissionFlow()
                    }
                )
            )
            panel.setFrame(frame, display: true, animate: self.accessibilityGuidePanel != nil)
            panel.orderFrontRegardless()
            self.accessibilityGuidePanel = panel
            self.startAccessibilityGuidePanelMonitor()
            self.activateSystemSettingsSoon(requestID: requestID)
        }
    }

    private func activateSystemSettingsSoon(requestID: UUID) {
        for delay in [0.25, 0.85, 1.45] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard self.accessibilityGuideRequestID == requestID else { return }
                self.activateSystemSettings()
            }
        }
    }

    private func activateSystemSettings() {
        if let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.SystemSettings" }) ??
            NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.systempreferences" }) ??
            NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == "System Settings" })
        {
            app.activate(options: [])
        }
    }

    private func cancelAccessibilityPermissionFlow() {
        self.finishAccessibilityPermissionFlow()
        self.bringMainWindowToFront()
    }

    private func bringMainWindowToFront() {
        NSApp.activate(ignoringOtherApps: true)
        (NSApp.windows.first { $0.isVisible && $0.title == "DictateOn" } ?? NSApp.keyWindow)?
            .makeKeyAndOrderFront(nil)
    }

    private func finishAccessibilityPermissionFlow() {
        self.accessibilityGuideRequestID = nil
        self.didOpenAccessibilityPane = false
        self.showRestartPrompt = false
        self.closeAccessibilityGuidePanel()
        self.stopAccessibilityPolling()
    }

    private func closeAccessibilityGuidePanel() {
        self.accessibilityGuideMonitorTask?.cancel()
        self.accessibilityGuideMonitorTask = nil
        self.accessibilityGuidePanel?.close()
        self.accessibilityGuidePanel = nil
    }

    private func startAccessibilityGuidePanelMonitor() {
        self.accessibilityGuideMonitorTask?.cancel()
        self.accessibilityGuideMonitorTask = Task {
            var missingSettingsCount = 0

            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 900_000_000)

                let isTrusted = AXIsProcessTrusted()
                let settingsFrame = await MainActor.run {
                    self.systemSettingsWindowFrame()
                }

                if isTrusted {
                    await MainActor.run {
                        self.refreshAccessibilityPermissionState()
                        self.finishAccessibilityPermissionFlow()
                    }
                    return
                }

                if settingsFrame == nil {
                    missingSettingsCount += 1
                } else {
                    missingSettingsCount = 0
                }

                if missingSettingsCount >= 3 {
                    await MainActor.run {
                        self.cancelAccessibilityPermissionFlow()
                    }
                    return
                }
            }
        }
    }

    private var draggableAccessibilityAppURL: URL {
        let runningAppURL = Bundle.main.bundleURL
        if runningAppURL.pathExtension == "app",
           FileManager.default.fileExists(atPath: runningAppURL.path)
        {
            return runningAppURL
        }

        let installedURL = URL(fileURLWithPath: "/Applications/DictateOn.app")
        if FileManager.default.fileExists(atPath: installedURL.path) {
            return installedURL
        }
        return Bundle.main.bundleURL
    }

    private var accessibilityAppDisplayName: String {
        Bundle.main.fluidAppDisplayName
    }

    func restartApp() {
        // Hide the prompt before restarting
        self.showRestartPrompt = false
        AppDelegate.restartAfterSaving()
    }

    func startAccessibilityPolling() {
        // Keep polling until macOS reports the current process is trusted. The restart guard
        // only prevents restart loops; it must not prevent the UI from noticing permission changes.
        guard !self.accessibilityEnabled else { return }

        // Cancel any existing polling task
        self.accessibilityPollingTask?.cancel()

        // Start background polling
        self.accessibilityPollingTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000) // Poll every 2 seconds

                // Check if permission was granted
                let nowTrusted = AXIsProcessTrusted()
                if nowTrusted && !self.accessibilityEnabled {
                    await MainActor.run {
                        DebugLogger.shared.info("Accessibility permission granted", source: "ContentView")
                        self.refreshAccessibilityPermissionState()
                        self.finishAccessibilityPermissionFlow()
                    }
                    break // Stop polling after triggering restart
                }
            }
        }
    }

    private func stopAccessibilityPolling() {
        self.accessibilityPollingTask?.cancel()
        self.accessibilityPollingTask = nil
    }
}

// swiftlint:enable type_body_length

@MainActor
private enum SidebarSymbolCache {
    private static let symbolNames = [
        "waveform",
        "brain",
        "cpu",
        "wand.and.stars",
        "text.book.closed.fill",
        "terminal.fill",
        "doc.text.fill",
        "person.2.fill",
        "clock.arrow.circlepath",
        "chart.bar.fill",
        "house.fill",
        "doc.text.magnifyingglass",
        "envelope.fill",
    ]

    private static let images: [String: NSImage] = {
        let configuration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
            .applying(.preferringHierarchical())
        var images: [String: NSImage] = [:]

        for name in symbolNames {
            guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration)
            else { continue }

            image.isTemplate = true
            image.cacheMode = .always
            images[name] = image
        }

        return images
    }()

    static func image(named name: String) -> NSImage {
        self.images[name] ?? NSImage(systemSymbolName: "questionmark", accessibilityDescription: nil) ?? NSImage()
    }
}

private struct SidebarChromeButtonStyle: ButtonStyle {
    let isHovered: Bool
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        let scale = self.reduceMotion || !configuration.isPressed ? 1 : 0.985

        configuration.label
            .foregroundStyle(.primary)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(self.backgroundOpacity(isPressed: configuration.isPressed)))
            )
            .scaleEffect(scale)
            .animation(.easeOut(duration: self.reduceMotion ? 0.08 : 0.1), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.1), value: self.isHovered)
    }

    private func backgroundOpacity(isPressed: Bool) -> Double {
        if isPressed {
            return 0.12
        }
        return self.isHovered ? 0.08 : 0
    }
}

extension View {
    func sidebarOptionHover(isSelected: Bool, reduceMotion: Bool) -> some View {
        modifier(SidebarOptionHoverModifier(isSelected: isSelected, reduceMotion: reduceMotion))
    }
}

private struct SidebarOptionHoverModifier: ViewModifier {
    let isSelected: Bool
    let reduceMotion: Bool

    @Environment(\.theme) private var theme
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(self.backgroundColor)
            )
            .padding(.horizontal, -5)
            .padding(.vertical, -3)
            .contentShape(Rectangle())
            .onHover { self.isHovered = $0 }
            .animation(.easeOut(duration: self.reduceMotion ? 0.08 : 0.12), value: self.isHovered)
    }

    private var backgroundColor: Color {
        if self.isSelected {
            return self.theme.palette.accent
        }
        return Color.primary.opacity(self.isHovered ? 0.08 : 0)
    }
}

private struct AccessibilitySettingsFloatingGuideView: View {
    let appURL: URL
    let appName: String
    let onReturnToApp: () -> Void
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isArrowRaised = false
    @State private var isTokenHovered = false

    private var appIcon: NSImage {
        NSWorkspace.shared.icon(forFile: self.appURL.path)
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Text("Drag \(self.appName) into the Accessibility apps list as shown")
                    .font(.fluidSystem(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.78))
                    .lineLimit(1)

                Image(systemName: "arrow.up")
                    .font(.fluidSystem(size: 30, weight: .bold))
                    .foregroundStyle(FluidOnboardingLandingColors.blue)
                    .offset(y: self.reduceMotion ? 0 : (self.isArrowRaised ? -8 : 4))
                    .animation(
                        self.reduceMotion ? nil : .easeInOut(duration: 0.85).repeatForever(autoreverses: true),
                        value: self.isArrowRaised
                    )

                Spacer()

                Button {
                    self.onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.fluidSystem(size: 11, weight: .bold))
                        .foregroundStyle(.white.opacity(0.58))
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color.white.opacity(0.075)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help("Close guide")
            }

            HStack(spacing: 12) {
                Button {
                    self.onReturnToApp()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.fluidSystem(size: 15, weight: .bold))
                        .foregroundStyle(.white.opacity(0.72))
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(Color.white.opacity(0.075)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help("Return to \(self.appName)")

                Image(nsImage: self.appIcon)
                    .resizable()
                    .frame(width: 34, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                Text(self.appName)
                    .font(.fluidSystem(size: 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))

                Spacer()

                Image(systemName: "line.3.horizontal")
                    .font(.fluidSystem(size: 14, weight: .bold))
                    .foregroundStyle(.white.opacity(0.38))
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity)
            .frame(height: 56)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.white.opacity(self.isTokenHovered ? 0.095 : 0.055))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Color.white.opacity(self.isTokenHovered ? 0.16 : 0.08), lineWidth: 1)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .onHover { isHovered in
                if self.reduceMotion {
                    self.isTokenHovered = isHovered
                } else {
                    withAnimation(.easeOut(duration: 0.14)) {
                        self.isTokenHovered = isHovered
                    }
                }
            }
            .onDrag {
                NSItemProvider(object: self.appURL as NSURL)
            }
            .accessibilityLabel("Drag \(self.appName) to the Accessibility list")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(red: 0.11, green: 0.11, blue: 0.13).opacity(0.96))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(Color.white.opacity(0.14), lineWidth: 1)
                )
        )
        .onAppear {
            guard !self.reduceMotion else { return }
            self.isArrowRaised = true
        }
    }
}

private extension ContentView {
    func reloadSettingsStateAfterBackupRestore() {
        self.primaryDictationShortcuts = SettingsStore.shared.primaryDictationShortcuts
        self.cancelRecordingHotkeyShortcut = SettingsStore.shared.cancelRecordingHotkeyShortcut
        self.playgroundUsed = SettingsStore.shared.playgroundUsed
        self.visualizerNoiseThreshold = SettingsStore.shared.visualizerNoiseThreshold
        self.selectedOutputUID = SettingsStore.shared.preferredOutputDeviceUID ?? ""
        self.enableDebugLogs = SettingsStore.shared.enableDebugLogs
        self.hotkeyMode = SettingsStore.shared.hotkeyMode
        self.enableStreamingPreview = SettingsStore.shared.enableStreamingPreview
        self.copyToClipboard = SettingsStore.shared.copyTranscriptionToClipboard
        self.launchAtStartup = SettingsStore.shared.launchAtStartup
        self.showInDock = SettingsStore.shared.showInDock

        self.hotkeyManager?.updatePrimaryShortcuts(self.primaryDictationShortcuts)

        self.refreshDevices()
    }
}

private struct UpdateAvailableToolbarButton: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var updater = SimpleUpdater.shared

    var body: some View {
        if let version = self.updater.availableUpdateVersion {
            Button {
                self.updater.showAvailableUpdate()
            } label: {
                Image(systemName: "arrow.down.circle.fill")
                    .fluidToolbarIcon()
                    .foregroundStyle(self.theme.palette.accent)
            }
            .buttonStyle(.automatic)
            .disabled(self.updater.isCheckingForUpdates || self.updater.isUpdateInProgress)
            .help("Update available: \(version). View update.")
            .accessibilityLabel("Update available: \(version)")
            .accessibilityHint("View update details")
        }
    }
}

// MARK: - Card Animation Modifier

struct CardAppearAnimation: ViewModifier {
    let delay: Double
    @Binding var appear: Bool

    func body(content: Content) -> some View {
        content
            .scaleEffect(self.appear ? 1.0 : 0.96)
            .opacity(self.appear ? 1.0 : 0)
            .animation(.spring(response: 0.8, dampingFraction: 0.75, blendDuration: 0.2).delay(self.delay), value: self.appear)
    }
}
