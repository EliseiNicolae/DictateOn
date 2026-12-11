//
//  NotchOverlayManager.swift
//  Fluid
//
//  Created by Assistant
//

import AppKit
import Combine
import DynamicNotchKit
import SwiftUI

// MARK: - Overlay Mode

enum OverlayMode: String {
    case dictation = "Dictation"
}

@MainActor
final class NotchOverlayManager {
    static let shared = NotchOverlayManager()

    private typealias RecordingNotch = DynamicNotch<
        NotchExpandedView,
        NotchCompactLeadingView,
        NotchCompactTrailingView,
        NotchCompactBottomView
    >

    struct NotchPresentationPolicy: Equatable {
        let usesCompactPresentation: Bool
        let showsStreamingPreview: Bool
        let showsModeLabel: Bool
    }

    private var notch: RecordingNotch?
    private var currentMode: OverlayMode = .dictation
    /// Store last audio publisher for re-showing during processing
    private var lastAudioPublisher: AnyPublisher<CGFloat, Never>?

    /// Current audio publisher
    @Published private(set) var currentAudioPublisher: AnyPublisher<CGFloat, Never>?

    /// State machine to prevent race conditions
    private enum State {
        case idle
        case showing
        case visible
        case hiding
    }

    private var state: State = .idle

    /// Track if bottom overlay is visible
    private(set) var isBottomOverlayVisible: Bool = false
    var isOverlayVisible: Bool { self.state == .visible }

    // Generation counter to track show/hide cycles and prevent race conditions
    // Uses UInt64 to avoid overflow concerns in long-running sessions
    private var generation: UInt64 = 0
    private var isHideInProgress = false
    private var activeHideGeneration: UInt64?
    private var hideWaiters: [CheckedContinuation<RecordingOverlayHideOutcome, Never>] = []
    private var notchAnimationTask: Task<Void, Never>?
    private var notchPresentationTask: Task<Void, Never>?

    // Cancel shortcut monitors for dismissing notch / overlay
    private var globalEscapeMonitor: Any?
    private var localEscapeMonitor: Any?

    private(set) var currentNotchPresentationMode: SettingsStore.NotchPresentationMode = .standard
    private(set) var currentNotchPresentationPolicy = NotchPresentationPolicy.standard
    private(set) var currentScreenSupportsCompactPresentation = false
    private var presentationPolicyScreen: NSScreen?
    private static let transientOverlayStatusTexts: Set<String> = [
        "Transcribing",
        "Transcribing...",
        "Reprocessing...",
    ]

    private init() {
        self.refreshNotchPresentationPolicy()
        self.setupEscapeKeyMonitors()
    }

    deinit {
        if let monitor = globalEscapeMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = localEscapeMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    /// Setup cancel shortcut monitors - both global (other apps) and local (our app)
    private func setupEscapeKeyMonitors() {
        let escapeHandler: (NSEvent) -> NSEvent? = { [weak self] event in
            guard SettingsStore.shared.cancelRecordingHotkeyShortcut?.matches(
                keyCode: event.keyCode,
                modifiers: event.modifierFlags
            ) == true else { return event }

            Task { @MainActor in
                guard self != nil else { return }
                NotchContentState.shared.onCancelRequested?()
            }
            return nil // Consume the event
        }

        // Global monitor - catches the cancel shortcut when OTHER apps have focus
        self.globalEscapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            _ = escapeHandler(event)
        }
    }

    func show(audioLevelPublisher: AnyPublisher<CGFloat, Never>, mode: OverlayMode) {
        self.refreshNotchPresentationPolicy()
        Self.overlayBench("show_called mode=\(mode.rawValue) state=\(self.state)")
        self.cancelInFlightHideForNewPresentation()

        // A rapid restart should never wait for the previous notch animation.
        // Remove the old panel from the screen synchronously, then let its
        // internal cleanup finish without blocking the new presentation.
        if self.notch != nil || self.state != .idle {
            Self.overlayBench("show_replace_existing state=\(self.state) notchExists=\(self.notch != nil)")
            self.generation &+= 1
            self.retireCurrentNotchImmediately(reason: "rapid_restart")
        }

        self.showInternal(audioLevelPublisher: audioLevelPublisher, mode: mode)
    }

    private func showInternal(audioLevelPublisher: AnyPublisher<CGFloat, Never>, mode: OverlayMode) {
        Self.overlayBench("show_internal_enter mode=\(mode.rawValue) state=\(self.state)")
        guard self.state == .idle else { return }

        // Store for potential re-show during processing
        self.lastAudioPublisher = audioLevelPublisher

        // Start monitoring active app changes (updates icon in real-time)
        ActiveAppMonitor.shared.startMonitoring()
        let targetScreen = OverlayScreenResolver.screenForCurrentPointer()

        // Route to bottom overlay if user preference is set
        if SettingsStore.shared.overlayPosition == .bottom {
            Self.overlayBench("show_internal_route target=bottom")
            self.showBottomOverlay(audioLevelPublisher: audioLevelPublisher, mode: mode)
            return
        }

        // Otherwise show notch overlay (original behavior)
        Self.overlayBench("show_internal_route target=notch")
        self.showNotchOverlay(audioLevelPublisher: audioLevelPublisher, mode: mode, screen: targetScreen)
    }

    /// Show bottom overlay (alternative to notch)
    private func showBottomOverlay(audioLevelPublisher: AnyPublisher<CGFloat, Never>, mode: OverlayMode) {
        let startedAt = ProcessInfo.processInfo.systemUptime
        Self.overlayBench("bottom_route_start mode=\(mode.rawValue)")
        self.generation &+= 1

        self.lastAudioPublisher = audioLevelPublisher
        self.currentMode = mode

        BottomOverlayWindowController.shared.show(audioPublisher: audioLevelPublisher, mode: self.currentMode)
        self.isBottomOverlayVisible = true
        Self.overlayBench("bottom_route_return elapsedMs=\(Self.elapsedMs(since: startedAt))")
    }

    /// Show notch overlay (original behavior)
    private func showNotchOverlay(audioLevelPublisher: AnyPublisher<CGFloat, Never>, mode: OverlayMode, screen: NSScreen?) {
        let startedAt = ProcessInfo.processInfo.systemUptime
        let targetScreen = screen ?? self.preferredPresentationScreen()
        self.presentationPolicyScreen = targetScreen
        self.refreshNotchPresentationPolicy(for: targetScreen)
        self.currentAudioPublisher = audioLevelPublisher
        // Hide bottom overlay if it was visible
        if self.isBottomOverlayVisible {
            BottomOverlayWindowController.shared.hide()
            self.isBottomOverlayVisible = false
        }

        // Increment generation for this operation
        self.generation &+= 1
        let currentGeneration = self.generation

        self.state = .showing
        self.currentMode = mode

        // Update shared content state immediately
        NotchContentState.shared.mode = self.currentMode
        NotchContentState.shared.updateTranscription("")

        // Create notch with SwiftUI views
        let newNotch = DynamicNotch(
            hoverBehavior: [], // Recording overlays should dismiss even if hover state gets stale.
            style: .auto
        ) {
            NotchExpandedView(audioPublisher: audioLevelPublisher)
        } compactLeading: {
            NotchCompactLeadingView()
        } compactTrailing: {
            NotchCompactTrailingView(audioPublisher: audioLevelPublisher)
        } compactBottom: {
            NotchCompactBottomView()
        }
        newNotch.transitionConfiguration = .init(
            openingAnimation: .snappy(duration: 0.1),
            closingAnimation: .linear(duration: 0.02),
            conversionAnimation: .snappy(duration: 0.1),
            skipIntermediateHides: true
        )

        self.notch = newNotch
        let shouldUseCompactPresentation = self.currentNotchPresentationPolicy.usesCompactPresentation
        let presentation = shouldUseCompactPresentation ? "compact" : "expanded"
        Self.overlayBench("notch_task_scheduled mode=\(self.currentMode.rawValue) presentation=\(presentation) screen=\(targetScreen.localizedName)")

        // Resolve presentation from policy so future notch modes don't require call-site changes.
        let animationTask = Task { @MainActor in
            guard !Task.isCancelled else { return }
            if shouldUseCompactPresentation {
                await newNotch.compact(on: targetScreen)
            } else {
                await newNotch.expand(on: targetScreen)
            }
        }
        self.notchAnimationTask = animationTask

        self.notchPresentationTask = Task { [weak self] in
            Self.overlayBench("notch_animation_start presentation=\(presentation)")

            // DynamicNotchKit applies a fixed 150 ms window fade. The content
            // animation is already running before the panel is ordered front,
            // so make that panel opaque on its first run-loop opportunity.
            let windowDeadline = ProcessInfo.processInfo.systemUptime + 0.05
            while newNotch.windowController?.window == nil,
                  !Task.isCancelled,
                  !animationTask.isCancelled,
                  ProcessInfo.processInfo.systemUptime < windowDeadline
            {
                await Task.yield()
            }
            guard !Task.isCancelled, !animationTask.isCancelled else { return }
            if newNotch.windowController?.window == nil {
                await animationTask.value
            }
            guard let window = newNotch.windowController?.window else {
                Self.overlayBench("notch_visible_drop reason=no_window")
                return
            }
            window.alphaValue = 1
            Self.overlayBench("notch_window_visible elapsedMs=\(Self.elapsedMs(since: startedAt))")

            await animationTask.value
            guard !Task.isCancelled else { return }
            Self.overlayBench("notch_animation_complete presentation=\(presentation) elapsedMs=\(Self.elapsedMs(since: startedAt))")
            // Only update state if we're still the active generation
            guard let self = self, self.generation == currentGeneration else {
                Self.overlayBench("notch_visible_drop reason=stale_generation")
                return
            }
            self.state = .visible
            Self.overlayBench("state_visible target=notch presentation=\(presentation)")
        }
    }

    func hide() {
        guard SettingsStore.shared.overlayClosingAnimationEnabled else {
            self.hideImmediately()
            return
        }
        guard !self.isHideInProgress else { return }
        self.isHideInProgress = true
        self.generation &+= 1
        let currentGeneration = self.generation
        self.activeHideGeneration = currentGeneration
        if self.isBottomOverlayVisible {
            BottomOverlayWindowController.shared.hide()
        }
        Task { [weak self] in
            guard let self else { return }
            let outcome = await self.performHideAndWait(generation: currentGeneration)
            self.completeHideOperation(generation: currentGeneration, outcome: outcome)
        }
    }

    /// Freezes overlay animation for the latency-critical stop path.
    func freezeForStop() {
        guard self.isBottomOverlayVisible else { return }
        BottomOverlayWindowController.shared.freezeForStop()
    }

    /// Removes a successfully completed recording overlay synchronously so it
    /// cannot outlive the text insertion that follows.
    func hideImmediately() {
        var trace = OverlayCloseTrace("manager.hide")
        defer { trace.finish() }
        let startedAt = ProcessInfo.processInfo.systemUptime
        self.generation &+= 1
        let currentGeneration = self.generation

        self.activeHideGeneration = nil
        self.isHideInProgress = false
        let waiters = self.hideWaiters
        self.hideWaiters.removeAll(keepingCapacity: true)

        if self.isBottomOverlayVisible {
            BottomOverlayWindowController.shared.hideImmediately()
            self.isBottomOverlayVisible = false
        }

        if self.notch != nil || self.state != .idle {
            self.retireCurrentNotchImmediately(reason: "completed_output")
        }
        trace.mark("bottomAndNotchRemoved")

        waiters.forEach { $0.resume(returning: .hidden) }
        Self.overlayBench("hide_immediate_complete elapsedMs=\(Self.elapsedMs(since: startedAt))")

        // Runs after the hide transaction is committed so state churn cannot
        // delay the panel leaving the screen.
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                var cleanupTrace = OverlayCloseTrace("manager.postCommitCleanup")
                cleanupTrace.mark("commitDelay", since: startedAt)
                defer { cleanupTrace.finish() }
                guard let self, self.generation == currentGeneration else { return }
                ActiveAppMonitor.shared.stopMonitoring()
                cleanupTrace.mark("stopMonitoring")
                if NotchContentState.shared.isProcessing {
                    NotchContentState.shared.setProcessing(false)
                }
                cleanupTrace.mark("processingFalse")
                NotchContentState.shared.updateTranscription("")
                cleanupTrace.mark("clearTranscription")
                NotchContentState.shared.setSpokenSendIndicatorState(.hidden)
                cleanupTrace.mark("clearIndicator")
                Self.overlayBench("hide_immediate_cleanup_complete")
            }
        }
    }

    /// Reports whether the active overlay finished hiding or a newer
    /// presentation superseded this request.
    func hideAndWait() async -> RecordingOverlayHideOutcome {
        guard SettingsStore.shared.overlayClosingAnimationEnabled else {
            self.hideImmediately()
            return .hidden
        }
        if self.isHideInProgress {
            return await withCheckedContinuation { continuation in
                self.hideWaiters.append(continuation)
            }
        }

        self.isHideInProgress = true
        self.generation &+= 1
        let currentGeneration = self.generation
        self.activeHideGeneration = currentGeneration
        let outcome = await self.performHideAndWait(generation: currentGeneration)
        self.completeHideOperation(generation: currentGeneration, outcome: outcome)
        return outcome
    }

    private func performHideAndWait(generation currentGeneration: UInt64) async -> RecordingOverlayHideOutcome {
        let startedAt = ProcessInfo.processInfo.systemUptime
        Self.overlayBench("hide_called state=\(self.state) bottomVisible=\(self.isBottomOverlayVisible)")
        guard self.generation == currentGeneration else {
            Self.overlayBench("hide_return reason=stale_generation")
            return .superseded
        }

        // Stop monitoring active app changes
        ActiveAppMonitor.shared.stopMonitoring()
        DebugLogger.shared.debug("HIDE_TRACE phase=monitor_stopped elapsedUs=\(Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000_000))", source: "StopTiming")

        // Hide bottom overlay if visible
        if self.isBottomOverlayVisible {
            let bottomOutcome = await BottomOverlayWindowController.shared.hideAndWait()
            DebugLogger.shared.debug("HIDE_TRACE phase=bottom_returned elapsedUs=\(Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000_000))", source: "StopTiming")
            guard bottomOutcome == .hidden else {
                Self.overlayBench("hide_return reason=bottom_superseded")
                return .superseded
            }
            guard self.generation == currentGeneration else {
                Self.overlayBench("hide_return reason=stale_generation")
                return .superseded
            }
            self.isBottomOverlayVisible = false
        }

        // Safety: reset processing state when hiding
        NotchContentState.shared.setProcessing(false)
        NotchContentState.shared.setSpokenSendIndicatorState(.hidden)

        // Handle visible or showing states (can hide while still expanding)
        guard self.state == .visible || self.state == .showing, self.notch != nil else {
            // A bottom overlay has already completed its dismissal. Clean up
            // any inconsistent notch state without scheduling another task.
            Self.overlayBench("hide_return reason=not_visible state=\(self.state) notchExists=\(self.notch != nil)")
            self.retireCurrentNotchImmediately(reason: "inconsistent_state")
            Self.overlayBench("hide_complete target=none elapsedMs=\(Self.elapsedMs(since: startedAt))")
            return .hidden
        }

        self.state = .hiding
        Self.overlayBench("hide_visual_start")
        self.retireCurrentNotchImmediately(reason: "hide")
        Self.overlayBench("hide_visual_complete elapsedMs=\(Self.elapsedMs(since: startedAt))")
        return .hidden
    }

    private func completeHideOperation(generation: UInt64, outcome: RecordingOverlayHideOutcome) {
        guard self.activeHideGeneration == generation else { return }
        self.activeHideGeneration = nil
        self.isHideInProgress = false
        let waiters = self.hideWaiters
        self.hideWaiters.removeAll(keepingCapacity: true)
        waiters.forEach { $0.resume(returning: outcome) }
    }

    private func cancelInFlightHideForNewPresentation() {
        guard self.isHideInProgress else { return }
        self.activeHideGeneration = nil
        self.isHideInProgress = false
        let waiters = self.hideWaiters
        self.hideWaiters.removeAll(keepingCapacity: true)
        waiters.forEach { $0.resume(returning: .superseded) }
        Self.overlayBench("hide_cancelled_for_new_presentation")
    }

    private func retireCurrentNotchImmediately(reason: String) {
        guard let existingNotch = self.notch else {
            self.state = .idle
            return
        }

        existingNotch.windowController?.window?.orderOut(nil)
        self.notchAnimationTask?.cancel()
        self.notchAnimationTask = nil
        self.notchPresentationTask?.cancel()
        self.notchPresentationTask = nil
        self.notch = nil
        self.state = .idle
        Self.overlayBench("notch_retired reason=\(reason)")

        Task {
            await existingNotch.hide()
            Self.overlayBench("notch_retire_cleanup_complete reason=\(reason)")
        }
    }

    func setMode(_ mode: OverlayMode) {
        self.refreshNotchPresentationPolicy()
        Self.overlayBench("set_mode mode=\(mode.rawValue)")

        // Always update NotchContentState to ensure UI stays in sync
        // (can get out of sync during show/hide transitions)
        self.currentMode = mode
        NotchContentState.shared.mode = mode
    }

    func updateTranscriptionText(_ text: String) {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedText.isEmpty || Self.transientOverlayStatusTexts.contains(trimmedText) {
            Self.overlayBench("text_update status=\(trimmedText.isEmpty ? "empty" : trimmedText)")
        }

        guard self.shouldShowOrTrackLivePreviewText else {
            if trimmedText.isEmpty || Self.transientOverlayStatusTexts.contains(trimmedText) {
                NotchContentState.shared.updateTranscription(text)
            } else if !NotchContentState.shared.transcriptionText.isEmpty {
                NotchContentState.shared.updateTranscription("")
            }
            return
        }
        NotchContentState.shared.updateTranscription(text)
    }

    func setProcessing(_ processing: Bool) {
        Self.overlayBench("set_processing processing=\(processing) state=\(self.state) bottomVisible=\(self.isBottomOverlayVisible)")
        NotchContentState.shared.setProcessing(processing)

        // If bottom overlay is visible, update its processing state
        if self.isBottomOverlayVisible {
            BottomOverlayWindowController.shared.setProcessing(processing)
            Self.overlayBench("set_processing_forwarded target=bottom")
            return
        }

        if processing {
            // If notch isn't visible, re-show it for processing state
            if self.state == .idle || self.state == .hiding {
                Self.overlayBench("set_processing_reshow state=\(self.state)")
                // Use stored publisher or create empty one
                let publisher = self.lastAudioPublisher ?? Empty<CGFloat, Never>().eraseToAnyPublisher()
                self.show(audioLevelPublisher: publisher, mode: self.currentMode)
            }
        }
    }

    private static func overlayBench(_ message: @autoclosure () -> String) {
        DebugLogger.shared.benchmark("OVERLAY_BENCH", message: "notch \(message())", source: "OverlayBenchmark")
    }

    private static func elapsedMs(since start: TimeInterval) -> Int {
        Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded())
    }

    var shouldShowOrTrackLivePreviewText: Bool {
        guard SettingsStore.shared.enableStreamingPreview else { return false }
        if SettingsStore.shared.overlayPosition == .bottom {
            return true
        }

        self.refreshNotchPresentationPolicy()
        return self.currentNotchPresentationPolicy.showsStreamingPreview
    }

    /// Check if the notch is visible
    var isAnyNotchVisible: Bool {
        return self.state == .visible || self.state == .showing
    }

    private func preferredPresentationScreen() -> NSScreen {
        let mouseLocation = NSEvent.mouseLocation
        if let screenUnderMouse = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) {
            return screenUnderMouse
        }
        return NSScreen.main ?? NSScreen.screens[0]
    }

    private func supportsCompactPresentation(on screen: NSScreen) -> Bool {
        screen.auxiliaryTopLeftArea?.width != nil && screen.auxiliaryTopRightArea?.width != nil
    }

    private func refreshNotchPresentationPolicy(for screen: NSScreen? = nil) {
        let mode = SettingsStore.shared.notchPresentationMode
        self.currentNotchPresentationMode = mode
        let resolvedScreen = screen ?? self.presentationPolicyScreen ?? self.preferredPresentationScreen()
        self.currentScreenSupportsCompactPresentation = self.supportsCompactPresentation(on: resolvedScreen)
        self.currentNotchPresentationPolicy = .forMode(
            mode,
            supportsCompactPresentation: self.currentScreenSupportsCompactPresentation
        )
    }
}

private extension NotchOverlayManager.NotchPresentationPolicy {
    static let standard = Self(
        usesCompactPresentation: false,
        showsStreamingPreview: true,
        showsModeLabel: true
    )

    static let minimal = Self(
        usesCompactPresentation: true,
        showsStreamingPreview: true,
        showsModeLabel: true
    )

    static func forMode(_ mode: SettingsStore.NotchPresentationMode, supportsCompactPresentation: Bool) -> Self {
        switch mode {
        case .standard:
            return .standard
        case .minimal:
            return supportsCompactPresentation ? .minimal : .standard
        }
    }
}
