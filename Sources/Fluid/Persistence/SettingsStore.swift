import AppKit
import ApplicationServices
import Combine
import Foundation
import ServiceManagement
import SwiftUI
#if canImport(FluidAudio)
import FluidAudio
#endif

// swiftlint:disable type_body_length
final class SettingsStore: ObservableObject {
    enum UpdateKeys {
        static let autoUpdateCheckEnabled = "AutoUpdateCheckEnabled"
        static let showUpdatePopups = "ShowUpdatePopups"
        /// Pop-ups are opt-in: an automatic check only marks the update in the top bar and Settings.
        static let showUpdatePopupsDefault = false
        static let popupPreferenceRevision = "UpdatePopupPreferenceRevision"
        static let lastUpdateCheckDate = "LastUpdateCheckDate"
        static let updatePromptSnoozedUntil = "UpdatePromptSnoozedUntil"
        static let snoozedUpdateVersion = "SnoozedUpdateVersion"
    }

    static let microphonePriorityMigrationVersion = 4

    static let shared = SettingsStore()
    private static let automaticWhisperLanguageCode = "auto"
    static let transcriptionPreviewCharLimitRange: ClosedRange<Int> = 50...800
    static let transcriptionPreviewCharLimitStep = 50
    static let defaultTranscriptionPreviewCharLimit = 150
    private static let forcedOnboardingResetIntroducedAt = Date(timeIntervalSince1970: 1_782_091_732)
    private let defaults = UserDefaults.standard
    private(set) var launchAtStartupEnabled = false
    private(set) var launchAtStartupErrorMessage: String?
    private(set) var launchAtStartupStatusMessage =
        "DictateOn reflects the actual macOS login item state. Unsigned or development builds may fail to enable this."

    private init() {
        self.migrateTranscriptionStartSoundIfNeeded()
        self.ensureDebugLoggingDefaults()
        self.adoptCommandSectionDictationDefaultIfNewInstall()
        Self.migrateModifierOnlyCancelShortcutIfNeeded(defaults: self.defaults)
        self.repairForcedOnboardingResetIfNeeded()
        self.migrateOverlayBottomOffsetTo50IfNeeded()
        Self.migrateTextInsertionModeToReliablePasteIfNeeded(defaults: self.defaults)
        self.refreshLaunchAtStartupStatus(clearError: true, logMismatch: false)
    }

    enum MicrophoneSelectionMode: String, Codable, CaseIterable, Identifiable {
        case system
        case manual

        var id: String {
            self.rawValue
        }

        var displayName: String {
            switch self {
            case .system:
                return "Use macOS Default"
            case .manual:
                return "Use Preferred Microphone"
            }
        }
    }

    struct MicrophonePriorityEntry: Codable, Hashable, Identifiable {
        let uid: String
        var name: String

        var id: String {
            self.uid
        }
    }

    /// Show the main window when macOS launches DictateOn at login (default: ON, matching
    /// current behavior). When off, login launches boot silently in the menu bar. Manual
    /// launches always show the window. Default-true semantics so existing installs keep
    /// their current behavior.
    var showMainWindowAtLoginLaunch: Bool {
        get {
            let value = self.defaults.object(forKey: Keys.showMainWindowAtLoginLaunch)
            if value == nil { return true }
            return self.defaults.bool(forKey: Keys.showMainWindowAtLoginLaunch)
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.showMainWindowAtLoginLaunch)
        }
    }

    /// Label speakers ("Speaker 1", "Speaker 2") in file transcriptions (default: OFF).
    var fileTranscriptionSpeakerLabelsEnabled: Bool {
        get { self.defaults.bool(forKey: Keys.fileTranscriptionSpeakerLabelsEnabled) }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.fileTranscriptionSpeakerLabelsEnabled)
        }
    }

    /// Expected speaker count hint for file transcription diarization. 0 = auto-detect.
    var fileTranscriptionExpectedSpeakerCount: Int {
        get { self.defaults.integer(forKey: Keys.fileTranscriptionExpectedSpeakerCount) }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.fileTranscriptionExpectedSpeakerCount)
        }
    }

    var enableDebugLogs: Bool {
        get {
            let value = self.defaults.object(forKey: Keys.enableDebugLogs)
            if value == nil { return true }
            return self.defaults.bool(forKey: Keys.enableDebugLogs)
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.enableDebugLogs)
        }
    }

    private func ensureDebugLoggingDefaults() {
        if self.defaults.object(forKey: Keys.enableDebugLogs) == nil {
            self.defaults.set(true, forKey: Keys.enableDebugLogs)
        }
    }

    var hotkeyShortcut: HotkeyShortcut {
        get {
            self.primaryDictationShortcuts.first ?? self.defaultPrimaryDictationShortcut
        }
        set {
            objectWillChange.send()
            let shortcuts = Self.normalizedPrimaryDictationShortcuts([newValue])
            self.storePrimaryDictationShortcuts(shortcuts)
            if let first = shortcuts.first { self.storeLegacyHotkeyShortcut(first) }
        }
    }

    var primaryDictationShortcutDisplayString: String {
        let displays = self.primaryDictationShortcuts
            .map(\.displayString)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return displays.isEmpty ? "Off" : displays.joined(separator: " / ")
    }

    var primaryDictationShortcuts: [HotkeyShortcut] {
        get {
            let fallback = self.legacyHotkeyShortcut
            if let data = defaults.data(forKey: Keys.primaryDictationShortcutsKey),
               let shortcuts = try? JSONDecoder().decode([HotkeyShortcut].self, from: data)
            {
                return Self.normalizedPrimaryDictationShortcuts(shortcuts)
            }
            return Self.normalizedPrimaryDictationShortcuts([fallback])
        }
        set {
            objectWillChange.send()
            let shortcuts = Self.normalizedPrimaryDictationShortcuts(newValue)
            self.storePrimaryDictationShortcuts(shortcuts)
            if let first = shortcuts.first { self.storeLegacyHotkeyShortcut(first) }
        }
    }

    /// Right ⌥ was the default and was never saved, so an install from before ⌘§ still resolves to it.
    /// Only an install marked at its first launch starts on ⌘§.
    private var defaultPrimaryDictationShortcut: HotkeyShortcut {
        self.defaults.bool(forKey: Keys.dictationShortcutDefaultsToCommandSection)
            ? HotkeyShortcut(keyCode: 10, modifierFlags: [.command])
            : HotkeyShortcut(keyCode: 61, modifierFlags: [])
    }

    /// Marks a new install to start on ⌘§ where the keyboard has that key.
    /// Runs in init, before anything reads the shortcut, so every reader starts on the same one.
    /// The mark is a separate key because a saved shortcut counts as earlier use and would skip onboarding.
    func adoptCommandSectionDictationDefaultIfNewInstall(
        keyboardHasSectionKey: Bool = HotkeyShortcut.keyboardHasSectionKey
    ) {
        guard keyboardHasSectionKey,
              self.defaults.object(forKey: Keys.onboardingCompleted) == nil,
              FirstOpenStore.firstOpenAt == nil,
              !self.hasLegacyUsageSignals()
        else { return }
        self.defaults.set(true, forKey: Keys.dictationShortcutDefaultsToCommandSection)
    }

    private var legacyHotkeyShortcut: HotkeyShortcut {
        if let data = defaults.data(forKey: Keys.hotkeyShortcutKey),
           let shortcut = try? JSONDecoder().decode(HotkeyShortcut.self, from: data)
        {
            return shortcut
        }
        return self.defaultPrimaryDictationShortcut
    }

    private static func normalizedPrimaryDictationShortcuts(
        _ shortcuts: [HotkeyShortcut]
    ) -> [HotkeyShortcut] {
        var unique: [HotkeyShortcut] = []
        for shortcut in shortcuts where !shortcut.requiresModifierForRecording && !unique.contains(shortcut) {
            unique.append(shortcut)
        }
        return unique
    }

    private func storePrimaryDictationShortcuts(_ shortcuts: [HotkeyShortcut]) {
        if let data = try? JSONEncoder().encode(shortcuts) {
            self.defaults.set(data, forKey: Keys.primaryDictationShortcutsKey)
        }
    }

    private func storeLegacyHotkeyShortcut(_ shortcut: HotkeyShortcut) {
        if let data = try? JSONEncoder().encode(shortcut) {
            self.defaults.set(data, forKey: Keys.hotkeyShortcutKey)
        }
    }

    var pressAndHoldMode: Bool {
        get { self.defaults.object(forKey: Keys.hotkeyMode) != nil ? self.hotkeyMode == .hold : self.defaults.bool(forKey: Keys.pressAndHoldMode) } set { self.hotkeyMode = newValue ? .hold : .toggle }
    }

    var hotkeyMode: HotkeyActivationMode {
        get { self.defaults.string(forKey: Keys.hotkeyMode).flatMap(HotkeyActivationMode.init(rawValue:)) ?? (self.defaults.bool(forKey: Keys.pressAndHoldMode) ? .hold : .toggle) }
        set { objectWillChange.send(); self.defaults.set(newValue.rawValue, forKey: Keys.hotkeyMode); self.defaults.set(newValue == .hold, forKey: Keys.pressAndHoldMode) }
    }

    var holdSpaceToMute: Bool {
        get { self.defaults.bool(forKey: Keys.holdSpaceToMute) }
        set {
            self.objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.holdSpaceToMute)
            NotificationCenter.default.post(name: .init("HoldSpaceToMuteChanged"), object: nil)
        }
    }

    var enableStreamingPreview: Bool {
        get {
            let value = self.defaults.object(forKey: Keys.enableStreamingPreview)
            return value as? Bool ?? true // Default to true (enabled)
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.enableStreamingPreview)
        }
    }

    /// Reuses finalized Parakeet windows so long recordings only process their remaining tail at stop.
    /// Experimental and enabled by default; users can fall back to full-buffer finalization.
    var experimentalParakeetUnifiedFinalEnabled: Bool {
        get { self.defaults.object(forKey: Keys.experimentalParakeetUnifiedFinalEnabled) as? Bool ?? true }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.experimentalParakeetUnifiedFinalEnabled)
        }
    }

    /// Opt in to restoring the field captured at recording start.
    var returnDictationToStartingField: Bool {
        get { self.defaults.bool(forKey: Keys.returnDictationToStartingField) }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.returnDictationToStartingField)
        }
    }

    /// Skips clearly silent recordings up to four seconds before invoking ASR.
    /// Opt-in so quiet speech keeps the existing transcription behavior by default.
    var skipSilentRecordingsEnabled: Bool {
        get { self.defaults.object(forKey: Keys.skipSilentRecordingsEnabled) as? Bool ?? false }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.skipSilentRecordingsEnabled)
        }
    }

    /// Direct Core Audio is the required capture backend. Legacy persisted
    /// preferences are intentionally ignored because AVAudioEngine can block or
    /// crash while audio devices are changing.
    var experimentalDirectAudioCaptureEnabled: Bool {
        true
    }

    var copyTranscriptionToClipboard: Bool {
        get { self.defaults.bool(forKey: Keys.copyTranscriptionToClipboard) }
        set { self.defaults.set(newValue, forKey: Keys.copyTranscriptionToClipboard) }
    }

    var preferredInputDeviceUID: String? {
        get { self.defaults.string(forKey: Keys.preferredInputDeviceUID) }
        set { self.defaults.set(newValue, forKey: Keys.preferredInputDeviceUID) }
    }

    var microphonePriority: [MicrophonePriorityEntry] {
        get {
            guard let data = self.defaults.data(forKey: Keys.microphonePriority),
                  let entries = try? JSONDecoder().decode([MicrophonePriorityEntry].self, from: data)
            else { return [] }
            return Self.normalizedMicrophonePriority(entries)
        }
        set {
            let entries = Self.normalizedMicrophonePriority(newValue)
            guard entries != self.microphonePriority else { return }
            objectWillChange.send()
            if let data = try? JSONEncoder().encode(entries) {
                self.defaults.set(data, forKey: Keys.microphonePriority)
            } else {
                self.defaults.removeObject(forKey: Keys.microphonePriority)
            }
            if let firstUID = entries.first?.uid {
                self.preferredInputDeviceUID = firstUID
            }
        }
    }

    var suppressedMicrophoneUIDs: Set<String> {
        get { Set(self.defaults.stringArray(forKey: Keys.suppressedMicrophoneUIDs) ?? []) }
        set {
            if newValue.isEmpty {
                self.defaults.removeObject(forKey: Keys.suppressedMicrophoneUIDs)
            } else {
                self.defaults.set(newValue.sorted(), forKey: Keys.suppressedMicrophoneUIDs)
            }
        }
    }

    var preferredOutputDeviceUID: String? {
        get { self.defaults.string(forKey: Keys.preferredOutputDeviceUID) }
        set { self.defaults.set(newValue, forKey: Keys.preferredOutputDeviceUID) }
    }

    var storedMicSelectionModeForMigration: MicrophoneSelectionMode {
        guard let rawValue = self.defaults.string(forKey: Keys.microphoneSelectionMode),
              let mode = MicrophoneSelectionMode(rawValue: rawValue)
        else { return .system }
        return mode
    }

    var hasStoredMicSelectionModeForMigration: Bool {
        self.defaults.object(forKey: Keys.microphoneSelectionMode) != nil
    }

    var microphoneSelectionMode: MicrophoneSelectionMode {
        get {
            guard let rawValue = self.defaults.string(forKey: Keys.microphoneSelectionMode),
                  let mode = MicrophoneSelectionMode(rawValue: rawValue)
            else { return .manual }
            return mode
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue.rawValue, forKey: Keys.microphoneSelectionMode)
        }
    }

    func recordInputDeviceSelection(_ uid: String, name: String? = nil) {
        guard uid.isEmpty == false else { return }

        var suppressedUIDs = self.suppressedMicrophoneUIDs
        suppressedUIDs.remove(uid)
        self.suppressedMicrophoneUIDs = suppressedUIDs

        var entries = self.microphonePriority.filter { $0.uid != uid }
        let existingName = self.microphonePriority.first { $0.uid == uid }?.name
        entries.insert(
            MicrophonePriorityEntry(uid: uid, name: name ?? existingName ?? "Microphone"),
            at: 0
        )
        self.microphonePriority = entries
        self.microphoneSelectionMode = .manual
    }

    func reconcileMicrophonePriority(with devices: [AudioDevice.Device]) {
        var entries = self.microphonePriority
        let preferredUID = self.preferredInputDeviceUID
        let suppressedUIDs = self.suppressedMicrophoneUIDs

        if entries.isEmpty,
           let preferredUID,
           preferredUID.isEmpty == false
        {
            let name = devices.first { $0.uid == preferredUID }?.name ?? "Previously selected microphone"
            entries.append(MicrophonePriorityEntry(uid: preferredUID, name: name))
        }

        var knownUIDs = Set(entries.map(\.uid))
        let newEntries = devices.compactMap { device -> MicrophonePriorityEntry? in
            guard suppressedUIDs.contains(device.uid) == false,
                  knownUIDs.insert(device.uid).inserted
            else { return nil }
            return MicrophonePriorityEntry(uid: device.uid, name: device.name)
        }
        if newEntries.isEmpty == false {
            // Keep the user's first choice stable while making a newly connected
            // microphone the immediate fallback. Its position remains persisted
            // when the device later disconnects.
            entries.insert(contentsOf: newEntries, at: min(1, entries.count))
        }

        let namesByUID = Dictionary(
            devices.map { ($0.uid, $0.name) },
            uniquingKeysWith: { current, _ in current }
        )
        entries = entries.map { entry in
            MicrophonePriorityEntry(uid: entry.uid, name: namesByUID[entry.uid] ?? entry.name)
        }
        self.microphonePriority = entries
    }

    func removeMicrophoneFromPriority(uid: String, isConnected: Bool) {
        guard uid.isEmpty == false else { return }

        var suppressedUIDs = self.suppressedMicrophoneUIDs
        if isConnected {
            suppressedUIDs.insert(uid)
        } else {
            suppressedUIDs.remove(uid)
        }
        self.suppressedMicrophoneUIDs = suppressedUIDs

        let entries = self.microphonePriority.filter { $0.uid != uid }
        self.microphonePriority = entries
        if entries.isEmpty {
            self.preferredInputDeviceUID = nil
        }
    }

    func restoreRemovedMicrophones(with devices: [AudioDevice.Device]) {
        self.suppressedMicrophoneUIDs = []
        self.reconcileMicrophonePriority(with: devices)
    }

    func reorderMicrophonePriority(fromOffsets: IndexSet, toOffset: Int) {
        var entries = self.microphonePriority
        entries.move(fromOffsets: fromOffsets, toOffset: toOffset)
        self.microphonePriority = entries
    }

    func moveMicrophonePriority(uid: String, before targetUID: String) {
        guard uid != targetUID else { return }
        var entries = self.microphonePriority
        guard let sourceIndex = entries.firstIndex(where: { $0.uid == uid }),
              let targetIndex = entries.firstIndex(where: { $0.uid == targetUID })
        else { return }

        let entry = entries.remove(at: sourceIndex)
        let adjustedTargetIndex = sourceIndex < targetIndex ? targetIndex - 1 : targetIndex
        entries.insert(entry, at: adjustedTargetIndex)
        self.microphonePriority = entries
    }

    func moveMicrophonePriority(uid: String, by offset: Int) {
        var entries = self.microphonePriority
        guard let sourceIndex = entries.firstIndex(where: { $0.uid == uid }) else { return }
        let destination = min(max(sourceIndex + offset, 0), entries.count - 1)
        guard destination != sourceIndex else { return }
        entries.swapAt(sourceIndex, destination)
        self.microphonePriority = entries
    }

    private static func normalizedMicrophonePriority(
        _ entries: [MicrophonePriorityEntry]
    ) -> [MicrophonePriorityEntry] {
        var seen = Set<String>()
        return entries.filter { entry in
            entry.uid.isEmpty == false && seen.insert(entry.uid).inserted
        }
    }

    var microphoneSelectionMigrationVersion: Int {
        get { self.defaults.integer(forKey: Keys.microphoneSelectionMigrationVersion) }
        set { self.defaults.set(newValue, forKey: Keys.microphoneSelectionMigrationVersion) }
    }

    var visualizerNoiseThreshold: Double {
        get {
            let value = self.defaults.double(forKey: Keys.visualizerNoiseThreshold)
            return value == 0.0 ? 0.4 : value // Default to 0.4 if not set
        }
        set {
            // Clamp between 0.0 and 0.95 to avoid division by zero issues in visualizers
            let clamped = max(min(newValue, 0.95), 0.0)
            self.defaults.set(clamped, forKey: Keys.visualizerNoiseThreshold)
        }
    }

    // MARK: - Overlay Position

    /// Size options for the recording overlay
    enum OverlaySize: String, CaseIterable, Codable {
        case pill
        case small
        case medium
        case large

        var displayName: String {
            switch self {
            case .pill: return "Pill"
            case .small: return "Small"
            case .medium: return "Medium"
            case .large: return "Large"
            }
        }
    }

    enum OverlayMaterial: String, CaseIterable, Codable {
        case original
        case smokedGlass
        case clearGlass
        case velvet
        case aurora

        var displayName: String {
            switch self {
            case .original: return "Original"
            case .smokedGlass: return "Smoked Glass"
            case .clearGlass: return "Clear Glass"
            case .velvet: return "Velvet"
            case .aurora: return "Aurora"
            }
        }
    }

    static let defaultOverlayMaterial = OverlayMaterial.original
    static let overlayGlassOpacityRange = 0.25...1.0
    static let defaultOverlayGlassOpacity = 0.8

    /// Keep cosmetic dismissal out of the stop path unless explicitly enabled.
    var overlayClosingAnimationEnabled: Bool {
        get { self.defaults.bool(forKey: "OverlayClosingAnimationEnabled") }
        set {
            guard newValue != self.overlayClosingAnimationEnabled else { return }
            objectWillChange.send()
            self.defaults.set(newValue, forKey: "OverlayClosingAnimationEnabled")
        }
    }

    enum OverlayTint: String, CaseIterable, Codable {
        case ocean, violet, rose, mint, amber
    }

    var overlayTint: OverlayTint {
        get { OverlayTint(rawValue: self.defaults.string(forKey: "OverlayTint") ?? "") ?? .ocean }
        set {
            guard newValue != self.overlayTint else { return }
            objectWillChange.send()
            self.defaults.set(newValue.rawValue, forKey: "OverlayTint")
        }
    }

    /// Off removes the pill's circling edge light entirely.
    var overlayEdgeLightEnabled: Bool {
        get { (self.defaults.object(forKey: "OverlayEdgeLightEnabled") as? Bool) ?? true }
        set {
            guard newValue != self.overlayEdgeLightEnabled else { return }
            objectWillChange.send()
            self.defaults.set(newValue, forKey: "OverlayEdgeLightEnabled")
        }
    }

    var overlayHighlight: Double {
        get {
            let value = (self.defaults.object(forKey: "OverlayHighlight") as? NSNumber)?.doubleValue ?? 0.5
            return value.isFinite ? min(max(value, 0), 1) : 0.5
        }
        set {
            let value = newValue.isFinite ? min(max(newValue, 0), 1) : 0.5
            guard value != self.overlayHighlight else { return }
            objectWillChange.send()
            self.defaults.set(value, forKey: "OverlayHighlight")
        }
    }

    /// Position options for the recording overlay
    enum OverlayPosition: String, CaseIterable, Codable {
        case top // Top of screen (notch area or floating)
        case bottom // Bottom of screen

        var displayName: String {
            switch self {
            case .top: return "Top of Screen"
            case .bottom: return "Bottom of Screen"
            }
        }
    }

    /// Internal presentation modes for the top notch overlay.
    /// This is intentionally separate from bottom overlay sizing.
    enum NotchPresentationMode: String, CaseIterable, Codable {
        case standard
        case minimal

        var displayName: String {
            switch self {
            case .standard:
                return "Standard Notch"
            case .minimal:
                return "Compact"
            }
        }
    }

    /// Where the recording overlay appears (default: bottom)
    var overlayPosition: OverlayPosition {
        get {
            guard let raw = self.defaults.string(forKey: Keys.overlayPosition),
                  let position = OverlayPosition(rawValue: raw)
            else {
                return .bottom // Default to bottom (menu overlay)
            }
            return position
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue.rawValue, forKey: Keys.overlayPosition)
            NotificationCenter.default.post(name: NSNotification.Name("OverlayPositionChanged"), object: nil)
        }
    }

    /// Internal-only top notch presentation mode. No public settings UI yet.
    var notchPresentationMode: NotchPresentationMode {
        get {
            guard let raw = self.defaults.string(forKey: Keys.notchPresentationMode),
                  let mode = NotchPresentationMode(rawValue: raw)
            else {
                return .standard
            }
            return mode
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue.rawValue, forKey: Keys.notchPresentationMode)
        }
    }

    /// Vertical offset for the bottom overlay (distance from bottom of screen/dock)
    var overlayBottomOffset: Double {
        get {
            let value = self.defaults.double(forKey: Keys.overlayBottomOffset)
            return value == 0.0 ? 50.0 : value // Default to 50.0
        }
        set {
            objectWillChange.send()
            // Clamp between a safe range (20px to 1000px)
            // Even though slider is 20-500, we clamp for safety
            let clamped = max(min(newValue, 1000.0), 10.0)
            self.defaults.set(clamped, forKey: Keys.overlayBottomOffset)

            // Post notification for live update if overlay is visible
            NotificationCenter.default.post(name: NSNotification.Name("OverlayOffsetChanged"), object: nil)
        }
    }

    /// The size of the recording overlay (default: pill)
    var overlaySize: OverlaySize {
        get {
            guard let raw = self.defaults.string(forKey: Keys.overlaySize),
                  let size = OverlaySize(rawValue: raw)
            else {
                return .pill
            }
            return size
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue.rawValue, forKey: Keys.overlaySize)

            // Post notification for live update if overlay is visible
            NotificationCenter.default.post(name: NSNotification.Name("OverlaySizeChanged"), object: nil)
        }
    }

    var overlayMaterial: OverlayMaterial {
        get {
            guard let raw = self.defaults.string(forKey: Keys.overlayMaterial),
                  let material = OverlayMaterial(rawValue: raw)
            else {
                return Self.defaultOverlayMaterial
            }
            return material
        }
        set {
            guard newValue != self.overlayMaterial else { return }
            objectWillChange.send()
            self.defaults.set(newValue.rawValue, forKey: Keys.overlayMaterial)
        }
    }

    var overlayGlassOpacity: Double {
        get {
            guard self.defaults.object(forKey: Keys.overlayGlassOpacity) != nil else {
                return Self.defaultOverlayGlassOpacity
            }
            return Self.normalizedOverlayGlassOpacity(self.defaults.double(forKey: Keys.overlayGlassOpacity))
        }
        set {
            let normalized = Self.normalizedOverlayGlassOpacity(newValue)
            guard normalized != self.overlayGlassOpacity else { return }
            objectWillChange.send()
            self.defaults.set(normalized, forKey: Keys.overlayGlassOpacity)
        }
    }

    private static func normalizedOverlayGlassOpacity(_ value: Double) -> Double {
        guard value.isFinite else { return self.defaultOverlayGlassOpacity }
        return min(max(value, self.overlayGlassOpacityRange.lowerBound), self.overlayGlassOpacityRange.upperBound)
    }

    /// How many recent transcription characters show in overlays (default: 150)
    var transcriptionPreviewCharLimit: Int {
        get {
            let stored = self.defaults.object(forKey: Keys.transcriptionPreviewCharLimit) as? NSNumber
            let value = stored?.intValue ?? Self.defaultTranscriptionPreviewCharLimit
            return Self.normalizedTranscriptionPreviewCharLimit(value)
        }
        set {
            let clamped = Self.normalizedTranscriptionPreviewCharLimit(newValue)
            guard clamped != self.transcriptionPreviewCharLimit else { return }

            objectWillChange.send()
            self.defaults.set(clamped, forKey: Keys.transcriptionPreviewCharLimit)
            NotificationCenter.default.post(
                name: NSNotification.Name("TranscriptionPreviewCharLimitChanged"),
                object: nil
            )
        }
    }

    private static func normalizedTranscriptionPreviewCharLimit(_ value: Int) -> Int {
        let range = Self.transcriptionPreviewCharLimitRange
        let clamped = max(range.lowerBound, min(range.upperBound, value))
        let offset = clamped - range.lowerBound
        let snappedOffset = Int((Double(offset) / Double(Self.transcriptionPreviewCharLimitStep)).rounded())
            * Self.transcriptionPreviewCharLimitStep
        return max(range.lowerBound, min(range.upperBound, range.lowerBound + snappedOffset))
    }

    // MARK: - Preferences Settings

    enum AccentColorOption: String, CaseIterable, Identifiable, Codable {
        case cyan = "Cyan"
        case green = "Green"
        case blue = "Blue"
        case purple = "Purple"
        case orange = "Orange"

        var id: String {
            self.rawValue
        }

        var hex: String {
            switch self {
            case .cyan: return "#3AC8C6"
            case .green: return "#22C55E"
            case .blue: return "#3B82F6"
            case .purple: return "#A855F7"
            case .orange: return "#F59E0B"
            }
        }
    }

    enum ThemePreference: String, CaseIterable, Identifiable, Codable {
        case system
        case light
        case dark

        var id: String {
            self.rawValue
        }

        var displayName: String {
            switch self {
            case .system: return "System"
            case .light: return "Light"
            case .dark: return "Dark"
            }
        }

        var systemImageName: String {
            switch self {
            case .system: return "circle.lefthalf.filled"
            case .light: return "sun.max"
            case .dark: return "moon"
            }
        }

        var preferredColorScheme: ColorScheme? {
            switch self {
            case .system: return nil
            case .light: return .light
            case .dark: return .dark
            }
        }
    }

    enum TranscriptionStartSound: String, CaseIterable, Identifiable, Codable {
        case none
        case fluidSfx0 = "fluid_sfx_0"
        case fluidSfx1 = "fluid_sfx_1"
        case fluidSfx2 = "fluid_sfx_2"
        case fluidSfx3 = "fluid_sfx_3"
        case fluidSfx4 = "fluid_sfx_4"
        case cream, thock, petal

        var id: String {
            self.rawValue
        }

        var displayName: String {
            switch self {
            case .none: return "None"
            case .fluidSfx0: return "Original · SFX 0"
            case .fluidSfx1: return "Ember · SFX 1"
            case .fluidSfx2: return "Rise · SFX 2"
            case .fluidSfx3: return "Drift · SFX 3"
            case .fluidSfx4: return "Echo · SFX 4"
            case .cream: return "Cream"
            case .thock: return "Thock"
            case .petal: return "Petal"
            }
        }

        var startSoundFileName: String? {
            switch self {
            case .none: return nil
            case .fluidSfx0: return "FV_start_0"
            case .fluidSfx1: return "FV_start"
            case .fluidSfx2: return "FV_start_2"
            case .fluidSfx3: return "sfx_3"
            case .fluidSfx4: return "sfx_4"
            case .cream: return "cue_cream_start"
            case .thock: return "cue_thock_start"
            case .petal: return "cue_petal_start"
            }
        }

        var stopSoundFileName: String? {
            switch self {
            case .fluidSfx0: return "FV_end_0"
            case .cream: return "cue_cream_stop"
            case .thock: return "cue_thock_stop"
            case .petal: return "cue_petal_stop"
            case .fluidSfx1: return "FV_stop_1"
            case .fluidSfx2: return "FV_stop_2"
            case .fluidSfx3: return "FV_stop_3"
            case .fluidSfx4: return "FV_stop_4"
            case .none: return nil
            }
        }
    }

    var accentColorOption: AccentColorOption {
        get {
            guard let raw = self.defaults.string(forKey: Keys.accentColorOption),
                  let option = AccentColorOption(rawValue: raw)
            else {
                return .blue
            }
            return option
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue.rawValue, forKey: Keys.accentColorOption)
            self.defaults.removeObject(forKey: Keys.customAccentColorHex)
        }
    }

    /// Overrides the preset when set. Kept separate from `AccentColorOption` so backups stay readable by older builds.
    var customAccentColorHex: String? {
        get { self.defaults.string(forKey: Keys.customAccentColorHex) }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.customAccentColorHex)
        }
    }

    var accentColor: Color {
        self.customAccentColorHex.flatMap { Color(hex: $0) }
            ?? Color(hex: self.accentColorOption.hex)
            ?? Color(red: 0.231, green: 0.510, blue: 0.965)
    }

    var themePreference: ThemePreference {
        get {
            guard let raw = self.defaults.string(forKey: Keys.themePreference),
                  let preference = ThemePreference(rawValue: raw)
            else {
                return .system
            }
            return preference
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue.rawValue, forKey: Keys.themePreference)
        }
    }

    var enableTranscriptionSounds: Bool {
        get {
            let value = self.defaults.object(forKey: Keys.enableTranscriptionSounds)
            return value as? Bool ?? true
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.enableTranscriptionSounds)
        }
    }

    var transcriptionSoundVolume: Float {
        get {
            let value = self.defaults.object(forKey: Keys.transcriptionSoundVolume)
            return (value as? Float) ?? 1.0
        }
        set {
            objectWillChange.send()
            let clamped = max(0.0, min(1.0, newValue))
            self.defaults.set(clamped, forKey: Keys.transcriptionSoundVolume)
        }
    }

    var transcriptionStartSound: TranscriptionStartSound {
        get {
            self.migrateTranscriptionStartSoundIfNeeded()
            guard let raw = self.defaults.string(forKey: Keys.transcriptionStartSound),
                  let option = TranscriptionStartSound(rawValue: raw)
            else {
                return .none
            }
            return option
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue.rawValue, forKey: Keys.transcriptionStartSound)
        }
    }

    var launchAtStartup: Bool {
        get { self.launchAtStartupEnabled }
        set {
            self.setLaunchAtStartup(newValue)
        }
    }

    func applyLaunchAtStartupStatus(enabled: Bool, statusMessage: String, errorMessage: String?) {
        objectWillChange.send()
        self.launchAtStartupEnabled = enabled
        self.launchAtStartupStatusMessage = statusMessage
        self.launchAtStartupErrorMessage = errorMessage
    }

    func applyLaunchAtStartupErrorMessage(_ message: String?) {
        objectWillChange.send()
        self.launchAtStartupErrorMessage = message
    }

    // MARK: - Initialization Methods

    func initializeAppSettings() {
        #if os(macOS)
        self.refreshLaunchAtStartupStatus(clearError: true)

        // Apply dock visibility setting on app launch
        let dockVisible = self.showInDock
        DebugLogger.shared.info("Initializing app with dock visibility: \(dockVisible)", source: "SettingsStore")

        // Set activation policy based on saved preference
        DispatchQueue.main.async {
            NSApp.setActivationPolicy(dockVisible ? .regular : .accessory)
        }
        #endif
    }

    var showInDock: Bool {
        get {
            let value = self.defaults.object(forKey: Keys.showInDock)
            return value as? Bool ?? true // Default to true if not set
        }
        set {
            self.defaults.set(newValue, forKey: Keys.showInDock)
            // Update dock visibility
            self.updateDockVisibility(newValue)
        }
    }

    /// Issue #162 wording: hide app from Dock and Cmd+Tab when enabled.
    /// Backed by existing `showInDock` storage to keep this change minimal.
    var hideFromDockAndAppSwitcher: Bool {
        get { !self.showInDock }
        set { self.showInDock = !newValue }
    }

    var autoUpdateCheckEnabled: Bool {
        get {
            let value = self.defaults.object(forKey: Keys.autoUpdateCheckEnabled)
            return value as? Bool ?? true // Default to enabled
        }
        set {
            guard newValue != self.autoUpdateCheckEnabled else { return }
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.autoUpdateCheckEnabled)
        }
    }

    var showUpdatePopups: Bool {
        get { self.defaults.object(forKey: Keys.showUpdatePopups) as? Bool ?? UpdateKeys.showUpdatePopupsDefault }
        set {
            guard newValue != self.showUpdatePopups else { return }
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.showUpdatePopups)
            let revision = self.defaults.integer(forKey: UpdateKeys.popupPreferenceRevision)
            self.defaults.set(revision &+ 1, forKey: UpdateKeys.popupPreferenceRevision)
            Task { @MainActor in
                SimpleUpdater.shared.automaticUpdatePopupPreferenceDidChange(isEnabled: newValue)
            }
        }
    }

    var lastUpdateCheckDate: Date? {
        get {
            return self.defaults.object(forKey: Keys.lastUpdateCheckDate) as? Date
        }
        set {
            guard newValue != self.lastUpdateCheckDate else { return }
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.lastUpdateCheckDate)
        }
    }

    // MARK: - Update Check Helper

    func shouldCheckForUpdates() -> Bool {
        guard self.autoUpdateCheckEnabled else { return false }

        guard let lastCheck = lastUpdateCheckDate else {
            // Never checked before, should check
            return true
        }

        // Check if more than 1 hour has passed
        let hourInSeconds: TimeInterval = 60 * 60
        return Date().timeIntervalSince(lastCheck) >= hourInSeconds
    }

    func updateLastCheckDate() {
        self.lastUpdateCheckDate = Date()
    }

    // MARK: - Update Prompt Snooze

    /// Date until which update prompts are snoozed (user clicked "Later")
    var updatePromptSnoozedUntil: Date? {
        get { self.defaults.object(forKey: Keys.updatePromptSnoozedUntil) as? Date }
        set { self.defaults.set(newValue, forKey: Keys.updatePromptSnoozedUntil) }
    }

    /// The version that was snoozed (to allow prompting for newer versions)
    var snoozedUpdateVersion: String? {
        get { self.defaults.string(forKey: Keys.snoozedUpdateVersion) }
        set { self.defaults.set(newValue, forKey: Keys.snoozedUpdateVersion) }
    }

    /// Check if we should show the update prompt for a given version
    /// Returns false if user snoozed this version within the last 24 hours
    func shouldShowUpdatePrompt(forVersion version: String) -> Bool {
        // If a different (newer) version is available, always show
        if let snoozedVersion = snoozedUpdateVersion, snoozedVersion != version {
            return true
        }

        // Check if snooze period has expired
        guard let snoozedUntil = updatePromptSnoozedUntil else {
            return true // Never snoozed, show prompt
        }

        return Date() >= snoozedUntil
    }

    /// Snooze update prompts for 24 hours for the given version
    func snoozeUpdatePrompt(forVersion version: String) {
        let snoozeUntil = Date().addingTimeInterval(24 * 60 * 60) // 24 hours
        self.updatePromptSnoozedUntil = snoozeUntil
        self.snoozedUpdateVersion = version
        DebugLogger.shared.info("Update prompt snoozed for version \(version) until \(snoozeUntil)", source: "SettingsStore")
    }

    /// Clear the snooze (e.g., when update is installed)
    func clearUpdateSnooze() {
        self.updatePromptSnoozedUntil = nil
        self.snoozedUpdateVersion = nil
    }

    var playgroundUsed: Bool {
        get { self.defaults.bool(forKey: Keys.playgroundUsed) }
        set { self.defaults.set(newValue, forKey: Keys.playgroundUsed) }
    }

    var onboardingCompleted: Bool {
        get {
            if self.defaults.object(forKey: Keys.onboardingCompleted) == nil {
                return true
            }
            return self.defaults.bool(forKey: Keys.onboardingCompleted)
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.onboardingCompleted)
            if newValue {
                self.defaults.set(false, forKey: Keys.manualOnboardingResetRequested)
                self.defaults.removeObject(forKey: Keys.manualOnboardingResetRequestedAt)
            }
        }
    }

    /// The `OnboardingStep` page to show. Installs that stopped partway through the earlier
    /// six-page flow only have the legacy key; they resume at the page that replaced theirs.
    var onboardingCurrentStep: Int {
        get {
            if self.defaults.object(forKey: Keys.onboardingCurrentStep) != nil {
                return OnboardingStep(storedValue: self.defaults.integer(forKey: Keys.onboardingCurrentStep)).rawValue
            }
            guard self.defaults.object(forKey: Keys.legacyOnboardingCurrentStep) != nil else {
                return OnboardingStep.welcome.rawValue
            }
            return OnboardingStep(legacyStep: self.defaults.integer(forKey: Keys.legacyOnboardingCurrentStep)).rawValue
        }
        set {
            objectWillChange.send()
            self.defaults.set(OnboardingStep(storedValue: newValue).rawValue, forKey: Keys.onboardingCurrentStep)
        }
    }

    var onboardingPlaygroundValidated: Bool {
        get { self.defaults.bool(forKey: Keys.onboardingPlaygroundValidated) }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.onboardingPlaygroundValidated)
        }
    }

    var onboardingPlaygroundSkipped: Bool {
        get { self.defaults.bool(forKey: Keys.onboardingPlaygroundSkipped) }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.onboardingPlaygroundSkipped)
        }
    }

    var onboardingSelectedLanguageID: String {
        get {
            let stored = self.defaults.string(forKey: Keys.onboardingSelectedLanguageID)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let stored, !stored.isEmpty {
                return stored
            }
            return "en"
        }
        set {
            objectWillChange.send()
            let normalized = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            self.defaults.set(normalized.isEmpty ? "en" : normalized, forKey: Keys.onboardingSelectedLanguageID)
        }
    }

    var selectedAppleSpeechLocaleIdentifier: String {
        get {
            let stored = self.defaults.string(forKey: Keys.selectedAppleSpeechLocaleIdentifier)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let stored, !stored.isEmpty {
                return stored
            }
            return Locale.current.identifier.replacingOccurrences(of: "_", with: "-")
        }
        set {
            objectWillChange.send()
            let normalized = newValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "_", with: "-")
            self.defaults.set(normalized.isEmpty ? "en-US" : normalized, forKey: Keys.selectedAppleSpeechLocaleIdentifier)
        }
    }

    var selectedAppleSpeechLocale: Locale {
        Locale(identifier: self.selectedAppleSpeechLocaleIdentifier)
    }

    var shouldShowOnboarding: Bool {
        !self.onboardingCompleted
    }

    var shouldPromptAccessibilityOnLaunch: Bool {
        !self.shouldShowOnboarding
    }

    func bootstrapOnboardingState(isTrueFirstOpen: Bool) {
        guard self.defaults.object(forKey: Keys.onboardingCompleted) == nil else { return }

        objectWillChange.send()

        let hasLegacyUsageSignals = self.hasLegacyUsageSignals()
        let shouldShowForThisInstall = isTrueFirstOpen && !hasLegacyUsageSignals

        if shouldShowForThisInstall {
            self.defaults.set(false, forKey: Keys.onboardingCompleted)
            self.defaults.set(0, forKey: Keys.onboardingCurrentStep)
            self.defaults.set(false, forKey: Keys.onboardingPlaygroundValidated)
            self.defaults.set(false, forKey: Keys.onboardingPlaygroundSkipped)
            self.defaults.set("en", forKey: Keys.onboardingSelectedLanguageID)
        } else {
            self.defaults.set(true, forKey: Keys.onboardingCompleted)
            self.defaults.set(0, forKey: Keys.onboardingCurrentStep)
            self.defaults.set(false, forKey: Keys.onboardingPlaygroundValidated)
            self.defaults.set(false, forKey: Keys.onboardingPlaygroundSkipped)
            self.defaults.set("en", forKey: Keys.onboardingSelectedLanguageID)
        }
    }

    func resetOnboardingProgress() {
        objectWillChange.send()
        self.defaults.set(false, forKey: Keys.onboardingCompleted)
        self.defaults.set(true, forKey: Keys.manualOnboardingResetRequested)
        self.defaults.set(Date(), forKey: Keys.manualOnboardingResetRequestedAt)
        self.defaults.set(0, forKey: Keys.onboardingCurrentStep)
        self.defaults.set(false, forKey: Keys.onboardingPlaygroundValidated)
        self.defaults.set(false, forKey: Keys.onboardingPlaygroundSkipped)
        self.defaults.set("en", forKey: Keys.onboardingSelectedLanguageID)
        self.defaults.set(false, forKey: Keys.playgroundUsed)
    }

    private func repairForcedOnboardingResetIfNeeded() {
        // 1.6.2 briefly used OnboardingGeneration to force every install through onboarding.
        // Restore existing users who were reset by that migration while keeping fresh installs intact.
        let hadOpenedBeforeForcedReset = FirstOpenStore.firstOpenAt.map {
            $0 < Self.forcedOnboardingResetIntroducedAt
        } ?? false
        let hasExistingInstallSignal = self.hasLegacyUsageSignals() || hadOpenedBeforeForcedReset
        let hasCurrentManualReset = self.defaults.bool(forKey: Keys.manualOnboardingResetRequested)
            && self.defaults.object(forKey: Keys.manualOnboardingResetRequestedAt) != nil
        guard self.defaults.object(forKey: Keys.onboardingGeneration) != nil,
              self.defaults.bool(forKey: Keys.onboardingCompleted) == false,
              !hasCurrentManualReset,
              hasExistingInstallSignal
        else { return }

        objectWillChange.send()
        self.defaults.set(true, forKey: Keys.onboardingCompleted)
        self.defaults.set(false, forKey: Keys.manualOnboardingResetRequested)
        self.defaults.removeObject(forKey: Keys.manualOnboardingResetRequestedAt)
        self.defaults.set(0, forKey: Keys.onboardingCurrentStep)
        self.defaults.set(false, forKey: Keys.onboardingPlaygroundValidated)
        self.defaults.set(false, forKey: Keys.onboardingPlaygroundSkipped)
    }

    private func hasLegacyUsageSignals() -> Bool {
        if self.defaults.object(forKey: Keys.playgroundUsed) != nil { return true }
        if self.defaults.object(forKey: Keys.hotkeyShortcutKey) != nil { return true }
        if self.defaults.object(forKey: Keys.primaryDictationShortcutsKey) != nil { return true }
        // Neither default counts as a choice: the earlier one was saved automatically before Cohere became the default.
        let earlierDefault = SpeechModel.defaultModel(cohereV2NanoRuns: false, isAppleSilicon: CPUArchitecture.isAppleSilicon)
        if let rawSpeechModel = self.defaults.string(forKey: Keys.selectedSpeechModel),
           rawSpeechModel != SpeechModel.defaultModel.rawValue,
           rawSpeechModel != earlierDefault.rawValue
        {
            return true
        }
        if self.defaults.object(forKey: Keys.customDictionaryEntries) != nil { return true }
        return false
    }

    var cancelRecordingHotkeyShortcut: HotkeyShortcut? {
        get {
            if let data = defaults.data(forKey: Keys.cancelRecordingHotkeyShortcut) {
                do { return try JSONDecoder().decode(HotkeyShortcut?.self, from: data) } catch {}
            }
            return HotkeyShortcut(keyCode: 53, modifierFlags: [])
        }
        set {
            objectWillChange.send()
            // Old backups can still contain a modifier-only Cancel binding.
            let shortcut = newValue?.isModifierOnlyShortcut == true ? HotkeyShortcut(keyCode: 53, modifierFlags: []) : newValue
            if let data = try? JSONEncoder().encode(shortcut) {
                self.defaults.set(data, forKey: Keys.cancelRecordingHotkeyShortcut)
            }
        }
    }

    static func migrateModifierOnlyCancelShortcutIfNeeded(defaults: UserDefaults) {
        guard let data = defaults.data(forKey: Keys.cancelRecordingHotkeyShortcut),
              let shortcut = try? JSONDecoder().decode(HotkeyShortcut.self, from: data),
              shortcut.isModifierOnlyShortcut,
              let replacement = try? JSONEncoder().encode(HotkeyShortcut(keyCode: 53, modifierFlags: []))
        else { return }
        defaults.set(replacement, forKey: Keys.cancelRecordingHotkeyShortcut)
    }

    // MARK: - Paste Last Transcription Settings

    /// Whether the "Paste Last Transcription" global hotkey is active. Opt-in and off by default.
    var pasteLastTranscriptionShortcutEnabled: Bool {
        get {
            let value = self.defaults.object(forKey: Keys.pasteLastTranscriptionShortcutEnabled)
            return value as? Bool ?? false
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.pasteLastTranscriptionShortcutEnabled)
        }
    }

    /// The shortcut that re-inserts the most recent transcription into the focused field.
    /// Unbound (nil) by default so it never collides with an existing shortcut until the user assigns one.
    var pasteLastTranscriptionHotkeyShortcut: HotkeyShortcut? {
        get {
            if let data = defaults.data(forKey: Keys.pasteLastTranscriptionHotkeyShortcut),
               let shortcut = try? JSONDecoder().decode(HotkeyShortcut.self, from: data)
            {
                return shortcut
            }
            return nil
        }
        set {
            objectWillChange.send()
            guard let newValue else {
                self.defaults.removeObject(forKey: Keys.pasteLastTranscriptionHotkeyShortcut)
                return
            }
            if let data = try? JSONEncoder().encode(newValue) {
                self.defaults.set(data, forKey: Keys.pasteLastTranscriptionHotkeyShortcut)
            }
        }
    }

    /// Whether transient microphone selection and availability alerts are shown.
    var showMicrophoneChangeAlerts: Bool {
        get {
            let value = self.defaults.object(forKey: Keys.showMicrophoneChangeAlerts)
            return value as? Bool ?? true
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.showMicrophoneChangeAlerts)
        }
    }

    /// Whether a card is shown when a paste could not be confirmed in the target field.
    /// Enabled by default for strong unchanged-field results; explicit user choices persist.
    var showPasteCheckAlerts: Bool {
        get {
            let value = self.defaults.object(forKey: Keys.showPasteCheckAlerts)
            return value as? Bool ?? true
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.showPasteCheckAlerts)
        }
    }

    func makeBackupPayload() -> SettingsBackupPayload {
        SettingsBackupPayload(
            selectedSpeechModel: self.selectedSpeechModel,
            selectedWhisperLanguageCode: Self.whisperLanguageBackupValue(for: self.selectedWhisperLanguageCode),
            selectedCohereLanguage: self.selectedCohereLanguage,
            selectedNemotronLanguage: self.selectedNemotronLanguage,
            selectedAppleSpeechLocaleIdentifier: self.selectedAppleSpeechLocaleIdentifier,
            hotkeyShortcut: self.hotkeyShortcut,
            primaryDictationShortcuts: self.primaryDictationShortcuts,
            cancelRecordingHotkeyShortcut: self.cancelRecordingHotkeyShortcut,
            pasteLastTranscriptionHotkeyShortcut: self.pasteLastTranscriptionHotkeyShortcut,
            pasteLastTranscriptionShortcutEnabled: self.pasteLastTranscriptionShortcutEnabled,
            hideFromDockAndAppSwitcher: self.hideFromDockAndAppSwitcher,
            showMainWindowAtLoginLaunch: self.showMainWindowAtLoginLaunch,
            accentColorOption: self.accentColorOption,
            customAccentColorHex: self.customAccentColorHex,
            transcriptionStartSound: self.transcriptionStartSound,
            transcriptionSoundVolume: self.transcriptionSoundVolume,
            transcriptionSoundIndependentVolume: false,
            autoUpdateCheckEnabled: self.autoUpdateCheckEnabled,
            showUpdatePopups: self.showUpdatePopups,
            enableDebugLogs: self.enableDebugLogs,
            shareAnonymousAnalytics: false,
            pressAndHoldMode: self.pressAndHoldMode,
            hotkeyMode: self.hotkeyMode,
            holdSpaceToMute: self.holdSpaceToMute,
            enableStreamingPreview: self.enableStreamingPreview,
            experimentalParakeetUnifiedFinalEnabled: self.experimentalParakeetUnifiedFinalEnabled,
            returnDictationToStartingField: self.returnDictationToStartingField,
            skipSilentRecordingsEnabled: self.skipSilentRecordingsEnabled,
            copyTranscriptionToClipboard: self.copyTranscriptionToClipboard,
            textInsertionMode: self.textInsertionMode,
            spokenSendEnabled: self.spokenSendEnabled,
            spokenSendImmediatelyEnabled: self.spokenSendImmediatelyEnabled,
            spokenSendPhrase: self.spokenSendPhrase,
            spokenSendKey: self.spokenSendKey,
            preferredInputDeviceUID: self.preferredInputDeviceUID,
            microphonePriority: self.microphonePriority,
            suppressedMicrophoneUIDs: self.suppressedMicrophoneUIDs.sorted(),
            preferredOutputDeviceUID: self.preferredOutputDeviceUID,
            // Kept in the backup schema for compatibility with older builds.
            // Current builds always resolve microphones from the priority list.
            microphoneSelectionMode: .manual,
            visualizerNoiseThreshold: self.visualizerNoiseThreshold,
            overlayPosition: self.overlayPosition,
            overlayBottomOffset: self.overlayBottomOffset,
            overlaySize: self.overlaySize,
            overlayMaterial: self.overlayMaterial,
            overlayGlassOpacity: self.overlayGlassOpacity,
            overlayTint: self.overlayTint,
            overlayHighlight: self.overlayHighlight,
            overlayClosingAnimationEnabled: self.overlayClosingAnimationEnabled,
            transcriptionPreviewCharLimit: self.transcriptionPreviewCharLimit,
            showMicrophoneChangeAlerts: self.showMicrophoneChangeAlerts,
            showPasteCheckAlerts: self.showPasteCheckAlerts,
            fillerWords: self.fillerWords,
            removeFillerWordsEnabled: self.removeFillerWordsEnabled,
            autoConvertPunctuationEnabled: self.autoConvertPunctuationEnabled,
            literalDictationFormattingEnabled: self.literalDictationFormattingEnabled,
            punctuationDictionaryPrefix: self.punctuationDictionaryPrefix,
            punctuationDictionaryRules: self.punctuationDictionaryRules,
            spokenFormattingActionRules: self.spokenFormattingActionRules,
            gaavModeEnabled: self.gaavModeEnabled,
            gaavLowercaseFirstLetterEnabled: self.gaavLowercaseFirstLetterEnabled,
            gaavRemoveTrailingPeriodEnabled: self.gaavRemoveTrailingPeriodEnabled,
            continuousDictationModeEnabled: self.continuousDictationModeEnabled,
            continuousDictationSpacingEnabled: self.continuousDictationSpacingEnabled,
            contextAwareCapitalizationEnabled: self.contextAwareCapitalizationEnabled,
            pauseMediaDuringTranscription: self.pauseMediaDuringTranscription,
            automaticDictionaryLearningEnabled: self.automaticDictionaryLearningEnabled,
            automaticDictionarySuggestionFrequency: self.automaticDictionarySuggestionFrequency,
            pronunciationMatchingEnabled: self.pronunciationMatchingEnabled,
            vocabularyBoostingEnabled: self.vocabularyBoostingEnabled,
            customDictionaryEntries: self.customDictionaryEntries,
            fileTranscriptionSpeakerLabelsEnabled: self.fileTranscriptionSpeakerLabelsEnabled,
            fileTranscriptionExpectedSpeakerCount: self.fileTranscriptionExpectedSpeakerCount,
            automaticDictionaryPromptDelay: self.automaticDictionaryPromptDelay
        )
    }

    func restore(from payload: SettingsBackupPayload) {
        self.selectedSpeechModel = payload.selectedSpeechModel
        if let selectedWhisperLanguageCode = payload.selectedWhisperLanguageCode {
            self.selectedWhisperLanguageCode = Self.whisperLanguageCode(fromBackupValue: selectedWhisperLanguageCode)
        }
        self.selectedCohereLanguage = payload.selectedCohereLanguage
        if let selectedNemotronLanguage = payload.selectedNemotronLanguage {
            self.selectedNemotronLanguage = selectedNemotronLanguage
        }
        if let selectedAppleSpeechLocaleIdentifier = payload.selectedAppleSpeechLocaleIdentifier {
            self.selectedAppleSpeechLocaleIdentifier = selectedAppleSpeechLocaleIdentifier
        }
        self.primaryDictationShortcuts = payload.primaryDictationShortcuts ?? [payload.hotkeyShortcut]
        self.cancelRecordingHotkeyShortcut = payload.cancelRecordingHotkeyShortcut
        // Both guarded so restoring an older backup (which predates these fields) doesn't wipe a
        // currently-configured shortcut or leave the feature enabled with no shortcut bound.
        if let pasteLastTranscriptionHotkeyShortcut = payload.pasteLastTranscriptionHotkeyShortcut {
            self.pasteLastTranscriptionHotkeyShortcut = pasteLastTranscriptionHotkeyShortcut
        }
        if let pasteLastTranscriptionShortcutEnabled = payload.pasteLastTranscriptionShortcutEnabled {
            self.pasteLastTranscriptionShortcutEnabled = pasteLastTranscriptionShortcutEnabled
        }
        self.hideFromDockAndAppSwitcher = payload.hideFromDockAndAppSwitcher
        self.showMainWindowAtLoginLaunch = payload.showMainWindowAtLoginLaunch ?? true
        self.accentColorOption = payload.accentColorOption
        self.customAccentColorHex = payload.customAccentColorHex
        self.transcriptionStartSound = payload.transcriptionStartSound
        self.transcriptionSoundVolume = payload.transcriptionSoundVolume
        self.autoUpdateCheckEnabled = payload.autoUpdateCheckEnabled
        if let showUpdatePopups = payload.showUpdatePopups {
            self.showUpdatePopups = showUpdatePopups
        }
        self.enableDebugLogs = payload.enableDebugLogs
        self.hotkeyMode = payload.hotkeyMode ?? (payload.pressAndHoldMode ? .hold : .toggle)
        self.holdSpaceToMute = payload.holdSpaceToMute ?? false
        self.enableStreamingPreview = payload.enableStreamingPreview
        if let experimentalParakeetUnifiedFinalEnabled = payload.experimentalParakeetUnifiedFinalEnabled {
            self.experimentalParakeetUnifiedFinalEnabled = experimentalParakeetUnifiedFinalEnabled
        }
        if let returnDictationToStartingField = payload.returnDictationToStartingField {
            self.returnDictationToStartingField = returnDictationToStartingField
        }
        if let skipSilentRecordingsEnabled = payload.skipSilentRecordingsEnabled {
            self.skipSilentRecordingsEnabled = skipSilentRecordingsEnabled
        }
        self.copyTranscriptionToClipboard = payload.copyTranscriptionToClipboard
        self.textInsertionMode = payload.textInsertionMode
        if let spokenSendEnabled = payload.spokenSendEnabled {
            self.spokenSendEnabled = spokenSendEnabled
        }
        if let spokenSendImmediatelyEnabled = payload.spokenSendImmediatelyEnabled {
            self.spokenSendImmediatelyEnabled = spokenSendImmediatelyEnabled
        }
        if let spokenSendPhrase = payload.spokenSendPhrase {
            self.spokenSendPhrase = spokenSendPhrase
        }
        if let spokenSendKey = payload.spokenSendKey {
            self.spokenSendKey = spokenSendKey
        }
        self.preferredInputDeviceUID = payload.preferredInputDeviceUID
        self.suppressedMicrophoneUIDs = Set(payload.suppressedMicrophoneUIDs ?? [])
        if let microphonePriority = payload.microphonePriority {
            self.microphonePriority = microphonePriority
        } else {
            self.microphonePriority = []
        }
        self.preferredOutputDeviceUID = payload.preferredOutputDeviceUID
        if payload.microphonePriority != nil {
            self.microphoneSelectionMode = .manual
            self.microphoneSelectionMigrationVersion = Self.microphonePriorityMigrationVersion
        } else if payload.microphoneSelectionMode == .system {
            self.microphoneSelectionMode = .system
            self.microphoneSelectionMigrationVersion = 0
        } else {
            self.microphoneSelectionMode = .manual
        }
        self.visualizerNoiseThreshold = payload.visualizerNoiseThreshold
        self.overlayPosition = payload.overlayPosition
        self.overlayBottomOffset = payload.overlayBottomOffset
        self.overlaySize = payload.overlaySize
        if let overlayMaterial = payload.overlayMaterial {
            self.overlayMaterial = overlayMaterial
        }
        if let overlayGlassOpacity = payload.overlayGlassOpacity {
            self.overlayGlassOpacity = overlayGlassOpacity
        }
        if let overlayTint = payload.overlayTint {
            self.overlayTint = overlayTint
        }
        if let overlayHighlight = payload.overlayHighlight {
            self.overlayHighlight = overlayHighlight
        }
        if let enabled = payload.overlayClosingAnimationEnabled {
            self.overlayClosingAnimationEnabled = enabled
        }
        self.transcriptionPreviewCharLimit = payload.transcriptionPreviewCharLimit
        if let showMicrophoneChangeAlerts = payload.showMicrophoneChangeAlerts {
            self.showMicrophoneChangeAlerts = showMicrophoneChangeAlerts
        }
        if let showPasteCheckAlerts = payload.showPasteCheckAlerts {
            self.showPasteCheckAlerts = showPasteCheckAlerts
        }
        self.fillerWords = payload.fillerWords
        self.removeFillerWordsEnabled = payload.removeFillerWordsEnabled
        if let autoConvertPunctuationEnabled = payload.autoConvertPunctuationEnabled {
            self.autoConvertPunctuationEnabled = autoConvertPunctuationEnabled
        }
        if let literalDictationFormattingEnabled = payload.literalDictationFormattingEnabled {
            self.literalDictationFormattingEnabled = literalDictationFormattingEnabled
        }
        if let punctuationDictionaryPrefix = payload.punctuationDictionaryPrefix {
            self.punctuationDictionaryPrefix = punctuationDictionaryPrefix
        }
        if let punctuationDictionaryRules = payload.punctuationDictionaryRules {
            self.punctuationDictionaryRules = punctuationDictionaryRules
        }
        if let spokenFormattingActionRules = payload.spokenFormattingActionRules {
            self.spokenFormattingActionRules = spokenFormattingActionRules
        }
        let restoredGaavModeEnabled = payload.gaavModeEnabled
        let restoredContinuousDictationModeEnabled = payload.continuousDictationModeEnabled ?? false
        self.gaavModeEnabled = restoredGaavModeEnabled
        self.gaavLowercaseFirstLetterEnabled = payload.gaavLowercaseFirstLetterEnabled ?? restoredGaavModeEnabled
        self.gaavRemoveTrailingPeriodEnabled = payload.gaavRemoveTrailingPeriodEnabled ?? restoredGaavModeEnabled
        self.continuousDictationModeEnabled = restoredContinuousDictationModeEnabled
        self.continuousDictationSpacingEnabled = payload.continuousDictationSpacingEnabled ?? restoredContinuousDictationModeEnabled
        self.contextAwareCapitalizationEnabled = payload.contextAwareCapitalizationEnabled ?? restoredContinuousDictationModeEnabled
        self.pauseMediaDuringTranscription = payload.pauseMediaDuringTranscription
        if let automaticDictionaryPromptDelay = payload.automaticDictionaryPromptDelay {
            self.automaticDictionaryPromptDelay = automaticDictionaryPromptDelay
        }
        if let automaticDictionaryLearningEnabled = payload.automaticDictionaryLearningEnabled {
            self.automaticDictionaryLearningEnabled = automaticDictionaryLearningEnabled
        }
        if let automaticDictionarySuggestionFrequency = payload.automaticDictionarySuggestionFrequency {
            self.automaticDictionarySuggestionFrequency = automaticDictionarySuggestionFrequency
        }
        if let pronunciationMatchingEnabled = payload.pronunciationMatchingEnabled {
            self.pronunciationMatchingEnabled = pronunciationMatchingEnabled
        }
        self.vocabularyBoostingEnabled = payload.vocabularyBoostingEnabled
        self.customDictionaryEntries = payload.customDictionaryEntries
        if let fileTranscriptionSpeakerLabelsEnabled = payload.fileTranscriptionSpeakerLabelsEnabled {
            self.fileTranscriptionSpeakerLabelsEnabled = fileTranscriptionSpeakerLabelsEnabled
        }
        if let fileTranscriptionExpectedSpeakerCount = payload.fileTranscriptionExpectedSpeakerCount {
            self.fileTranscriptionExpectedSpeakerCount = fileTranscriptionExpectedSpeakerCount
        }
    }

    // MARK: - Private Methods

    private func migrateTranscriptionStartSoundIfNeeded() {
        guard let legacyEnabled = self.defaults.object(forKey: Keys.enableTranscriptionSounds) as? Bool else { return }
        if legacyEnabled == false {
            self.defaults.set(TranscriptionStartSound.none.rawValue, forKey: Keys.transcriptionStartSound)
        } else if self.defaults.string(forKey: Keys.transcriptionStartSound) == nil {
            // Sounds are off by default now, so keep the cue for someone who had explicitly turned them on.
            self.defaults.set(TranscriptionStartSound.fluidSfx0.rawValue, forKey: Keys.transcriptionStartSound)
        }
        self.defaults.removeObject(forKey: Keys.enableTranscriptionSounds)
    }

    private func migrateOverlayBottomOffsetTo50IfNeeded() {
        if self.defaults.bool(forKey: Keys.overlayBottomOffsetMigratedTo50) {
            return
        }

        self.defaults.set(50.0, forKey: Keys.overlayBottomOffset)
        self.defaults.set(true, forKey: Keys.overlayBottomOffsetMigratedTo50)
        NotificationCenter.default.post(name: NSNotification.Name("OverlayOffsetChanged"), object: nil)
    }

    private func updateDockVisibility(_ visible: Bool) {
        #if os(macOS)
        // IMPORTANT: This is a simplified implementation for development
        // In production, consider these approaches:
        // 1. Use LSUIElement in Info.plist to control default dock visibility
        // 2. Implement a proper helper app or service for dock management
        // 3. Use NSApplication.shared.setActivationPolicy() for better control

        // For now, we'll try multiple approaches with fallbacks

        DebugLogger.shared.debug(
            "Attempting to update dock visibility to: \(visible ? "visible" : "hidden")",
            source: "SettingsStore"
        )

        // Method 1: Try the deprecated TransformProcessType (may not work on all systems)
        let transformState = visible ? ProcessApplicationTransformState(kProcessTransformToForegroundApplication)
            : ProcessApplicationTransformState(kProcessTransformToUIElementApplication)

        var psn = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: UInt32(kCurrentProcess))
        let result = TransformProcessType(&psn, transformState)

        if result == 0 {
            DebugLogger.shared.info("✓ Dock visibility updated using TransformProcessType", source: "SettingsStore")
        } else {
            DebugLogger.shared
                .warning(
                    "⚠️ TransformProcessType failed (error: \(result)). This is expected on some macOS versions.",
                    source: "SettingsStore"
                )
            DebugLogger.shared.debug(
                "   The setting is saved and will be applied when possible.",
                source: "SettingsStore"
            )
        }

        // Method 2: Try to notify the system of the change
        // This may help with some system caches
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            NSApp.setActivationPolicy(visible ? .regular : .accessory)
            DebugLogger.shared.info(
                "✓ Activation policy updated to: \(visible ? "regular" : "accessory")",
                source: "SettingsStore"
            )
        }

        // Store the intended state for reference
        UserDefaults.standard.set(visible, forKey: "IntendedDockVisibility")
        DebugLogger.shared.info("✓ Dock visibility preference saved: \(visible)", source: "SettingsStore")
        #endif
    }

    // MARK: - Filler Words

    static let defaultFillerWords = [
        "um",
        "uh",
        "er",
        "ah",
        "eh",
        "umm",
        "uhh",
        "err",
        "ahh",
        "ehh",
        "hmm",
        "hm",
        "mm",
        "mmm",
        "erm",
        "urm",
        "ugh",
    ]

    var fillerWords: [String] {
        get {
            if let stored = defaults.array(forKey: Keys.fillerWords) as? [String] {
                return stored
            }
            return Self.defaultFillerWords
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.fillerWords)
        }
    }

    var removeFillerWordsEnabled: Bool {
        get { self.defaults.object(forKey: Keys.removeFillerWordsEnabled) as? Bool ?? true }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.removeFillerWordsEnabled)
        }
    }

    var autoConvertPunctuationEnabled: Bool {
        get { self.defaults.object(forKey: Keys.autoConvertPunctuationEnabled) as? Bool ?? true }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.autoConvertPunctuationEnabled)
        }
    }

    var literalDictationFormattingEnabled: Bool {
        get { self.defaults.object(forKey: Keys.literalDictationFormattingEnabled) as? Bool ?? false }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.literalDictationFormattingEnabled)
        }
    }

    static let defaultPunctuationDictionaryPrefix = "literal"

    enum SpokenFormattingAction: String, Codable, CaseIterable, Identifiable {
        case newLine
        case newParagraph
        case tab
        case space

        var id: Self {
            self
        }

        var title: String {
            switch self {
            case .newLine: return "New Line"
            case .newParagraph: return "New Paragraph"
            case .tab: return "Tab"
            case .space: return "Space"
            }
        }

        var displaySymbol: String {
            switch self {
            case .newLine: return "⏎"
            case .newParagraph: return "¶"
            case .tab: return "⇥"
            case .space: return "␣"
            }
        }

        var output: String {
            switch self {
            case .newLine: return "\n"
            case .newParagraph: return "\n\n"
            case .tab: return "\t"
            case .space: return " "
            }
        }
    }

    struct SpokenFormattingActionRule: Codable, Identifiable, Hashable {
        var action: SpokenFormattingAction
        var aliases: [String]
        var isEnabled: Bool

        var id: SpokenFormattingAction {
            self.action
        }

        init(action: SpokenFormattingAction, aliases: [String], isEnabled: Bool = true) {
            self.action = action
            self.aliases = PunctuationDictionaryRule.normalizedAliases(aliases)
            self.isEnabled = isEnabled && !self.aliases.isEmpty
        }
    }

    static let defaultSpokenFormattingActionRules: [SpokenFormattingActionRule] = [
        SpokenFormattingActionRule(action: .newLine, aliases: ["new line", "next line"]),
        SpokenFormattingActionRule(action: .newParagraph, aliases: ["new paragraph", "next paragraph"]),
        SpokenFormattingActionRule(action: .tab, aliases: ["tab"]),
        SpokenFormattingActionRule(action: .space, aliases: ["space"]),
    ]

    static let defaultPunctuationDictionaryRules: [PunctuationDictionaryRule] = [
        PunctuationDictionaryRule(aliases: ["comma"], symbol: ","),
        PunctuationDictionaryRule(aliases: ["period", "full stop"], symbol: "."),
        PunctuationDictionaryRule(aliases: ["dot"], symbol: "."),
        PunctuationDictionaryRule(aliases: ["question mark", "questionmark"], symbol: "?"),
        PunctuationDictionaryRule(aliases: ["exclamation mark", "exclamation point", "bang"], symbol: "!"),
        PunctuationDictionaryRule(aliases: ["colon"], symbol: ":"),
        PunctuationDictionaryRule(aliases: ["semicolon", "semi colon"], symbol: ";"),
        PunctuationDictionaryRule(aliases: ["ellipsis", "dot dot dot", "three dots"], symbol: "..."),
        PunctuationDictionaryRule(aliases: ["slash", "forward slash", "forwardslash"], symbol: "/"),
        PunctuationDictionaryRule(aliases: ["backslash", "back slash"], symbol: "\\"),
        PunctuationDictionaryRule(aliases: ["hyphen"], symbol: "-"),
        PunctuationDictionaryRule(aliases: ["dash", "minus sign"], symbol: "-"),
        PunctuationDictionaryRule(aliases: ["em dash", "long dash"], symbol: "—"),
        PunctuationDictionaryRule(aliases: ["en dash"], symbol: "–"),
        PunctuationDictionaryRule(
            aliases: ["open parenthesis", "open parentheses", "left parenthesis", "left parentheses", "open paren", "left paren"],
            symbol: "("
        ),
        PunctuationDictionaryRule(
            aliases: ["close parenthesis", "close parentheses", "right parenthesis", "right parentheses", "close paren", "right paren"],
            symbol: ")"
        ),
        PunctuationDictionaryRule(aliases: ["open bracket", "left bracket", "open square bracket", "left square bracket"], symbol: "["),
        PunctuationDictionaryRule(aliases: ["close bracket", "right bracket", "close square bracket", "right square bracket"], symbol: "]"),
        PunctuationDictionaryRule(
            aliases: ["open brace", "left brace", "open curly brace", "left curly brace", "open curly bracket", "left curly bracket"],
            symbol: "{"
        ),
        PunctuationDictionaryRule(
            aliases: ["close brace", "right brace", "close curly brace", "right curly brace", "close curly bracket", "right curly bracket"],
            symbol: "}"
        ),
        PunctuationDictionaryRule(aliases: ["open angle bracket", "left angle bracket", "less than sign"], symbol: "<"),
        PunctuationDictionaryRule(aliases: ["close angle bracket", "right angle bracket", "greater than sign"], symbol: ">"),
        PunctuationDictionaryRule(aliases: ["quote", "quotes", "quotation mark", "double quote"], symbol: "\""),
        PunctuationDictionaryRule(aliases: ["open quote", "opening quote", "open double quote", "opening double quote"], symbol: "\""),
        PunctuationDictionaryRule(aliases: ["close quote", "closing quote", "close double quote", "closing double quote"], symbol: "\""),
        PunctuationDictionaryRule(aliases: ["single quote"], symbol: "'"),
        PunctuationDictionaryRule(aliases: ["apostrophe"], symbol: "'"),
        PunctuationDictionaryRule(aliases: ["at the rate", "at sign", "commercial at"], symbol: "@"),
        PunctuationDictionaryRule(aliases: ["ampersand", "and sign"], symbol: "&"),
        PunctuationDictionaryRule(aliases: ["plus sign", "plus"], symbol: "+"),
        PunctuationDictionaryRule(aliases: ["equals sign", "equal sign", "equal", "equals"], symbol: "="),
        PunctuationDictionaryRule(aliases: ["percent sign", "percentage sign", "percent"], symbol: "%"),
        PunctuationDictionaryRule(aliases: ["dollar sign", "dollar"], symbol: "$"),
        PunctuationDictionaryRule(aliases: ["hash", "hash sign", "hashtag", "pound sign", "number sign"], symbol: "#"),
        PunctuationDictionaryRule(aliases: ["asterisk", "star symbol"], symbol: "*"),
        PunctuationDictionaryRule(aliases: ["underscore"], symbol: "_"),
        PunctuationDictionaryRule(aliases: ["pipe", "vertical bar"], symbol: "|"),
        PunctuationDictionaryRule(aliases: ["tilde"], symbol: "~"),
        PunctuationDictionaryRule(aliases: ["caret"], symbol: "^"),
        PunctuationDictionaryRule(aliases: ["backtick", "back tick"], symbol: "`"),
    ]

    struct PunctuationDictionaryRule: Codable, Identifiable, Hashable {
        let id: UUID
        var aliases: [String]
        var symbol: String

        init(aliases: [String], symbol: String) {
            self.id = UUID()
            self.aliases = Self.normalizedAliases(aliases)
            self.symbol = Self.normalizedSymbol(symbol) ?? symbol
        }

        init(id: UUID, aliases: [String], symbol: String) {
            self.id = id
            self.aliases = Self.normalizedAliases(aliases)
            self.symbol = Self.normalizedSymbol(symbol) ?? symbol
        }

        static func normalizedAlias(_ value: String) -> String? {
            let alias = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return alias.isEmpty ? nil : alias
        }

        static func normalizedAliases(_ values: [String]) -> [String] {
            var seen: Set<String> = []
            var aliases: [String] = []
            aliases.reserveCapacity(values.count)

            for value in values {
                guard let alias = self.normalizedAlias(value), !seen.contains(alias) else { continue }
                seen.insert(alias)
                aliases.append(alias)
            }

            return aliases
        }

        static func normalizedSymbol(_ value: String) -> String? {
            let symbol = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return symbol.isEmpty ? nil : symbol
        }
    }

    static func normalizedPunctuationDictionaryPrefix(_ value: String) -> String? {
        let prefix = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return prefix.isEmpty ? nil : prefix
    }

    var punctuationDictionaryPrefix: String {
        get {
            guard let stored = self.defaults.string(forKey: Keys.punctuationDictionaryPrefix),
                  let normalized = Self.normalizedPunctuationDictionaryPrefix(stored)
            else {
                return Self.defaultPunctuationDictionaryPrefix
            }
            return normalized
        }
        set {
            objectWillChange.send()
            self.defaults.set(
                Self.normalizedPunctuationDictionaryPrefix(newValue) ?? Self.defaultPunctuationDictionaryPrefix,
                forKey: Keys.punctuationDictionaryPrefix
            )
        }
    }

    var punctuationDictionaryRules: [PunctuationDictionaryRule] {
        get {
            guard let data = defaults.data(forKey: Keys.punctuationDictionaryRules),
                  let decoded = try? JSONDecoder().decode([PunctuationDictionaryRule].self, from: data)
            else {
                return Self.defaultPunctuationDictionaryRules
            }
            return decoded.compactMap { rule in
                let aliases = PunctuationDictionaryRule.normalizedAliases(rule.aliases)
                guard !aliases.isEmpty,
                      let symbol = PunctuationDictionaryRule.normalizedSymbol(rule.symbol)
                else {
                    return nil
                }
                return PunctuationDictionaryRule(id: rule.id, aliases: aliases, symbol: symbol)
            }
        }
        set {
            objectWillChange.send()
            let normalizedRules = newValue.compactMap { rule -> PunctuationDictionaryRule? in
                let aliases = PunctuationDictionaryRule.normalizedAliases(rule.aliases)
                guard !aliases.isEmpty,
                      let symbol = PunctuationDictionaryRule.normalizedSymbol(rule.symbol)
                else {
                    return nil
                }
                return PunctuationDictionaryRule(id: rule.id, aliases: aliases, symbol: symbol)
            }
            if let encoded = try? JSONEncoder().encode(normalizedRules) {
                self.defaults.set(encoded, forKey: Keys.punctuationDictionaryRules)
            }
        }
    }

    var spokenFormattingActionRules: [SpokenFormattingActionRule] {
        get {
            guard let data = defaults.data(forKey: Keys.spokenFormattingActionRules),
                  let decoded = try? JSONDecoder().decode([SpokenFormattingActionRule].self, from: data)
            else {
                return Self.defaultSpokenFormattingActionRules
            }

            var rulesByAction: [SpokenFormattingAction: SpokenFormattingActionRule] = [:]
            for rule in decoded where rulesByAction[rule.action] == nil {
                rulesByAction[rule.action] = rule
            }
            let orderedRules = SpokenFormattingAction.allCases.map { action in
                guard let rule = rulesByAction[action] else {
                    return Self.defaultSpokenFormattingActionRules.first { $0.action == action }
                        ?? SpokenFormattingActionRule(action: action, aliases: [], isEnabled: false)
                }
                return SpokenFormattingActionRule(
                    action: action,
                    aliases: rule.aliases,
                    isEnabled: rule.isEnabled
                )
            }
            return self.removingDuplicateSpokenFormattingAliases(from: orderedRules)
        }
        set {
            objectWillChange.send()
            var rulesByAction: [SpokenFormattingAction: SpokenFormattingActionRule] = [:]
            for rule in newValue where rulesByAction[rule.action] == nil {
                rulesByAction[rule.action] = rule
            }
            let orderedRules = SpokenFormattingAction.allCases.map { action in
                guard let rule = rulesByAction[action] else {
                    return SpokenFormattingActionRule(action: action, aliases: [], isEnabled: false)
                }
                return SpokenFormattingActionRule(
                    action: action,
                    aliases: rule.aliases,
                    isEnabled: rule.isEnabled
                )
            }
            let normalizedRules = self.removingDuplicateSpokenFormattingAliases(from: orderedRules)
            if let encoded = try? JSONEncoder().encode(normalizedRules) {
                self.defaults.set(encoded, forKey: Keys.spokenFormattingActionRules)
            }
        }
    }

    private func removingDuplicateSpokenFormattingAliases(
        from rules: [SpokenFormattingActionRule]
    ) -> [SpokenFormattingActionRule] {
        var claimedAliases = Set(self.punctuationDictionaryRules.flatMap(\.aliases))
        return rules.map { rule in
            let uniqueAliases = rule.aliases.filter { claimedAliases.insert($0).inserted }
            return SpokenFormattingActionRule(
                action: rule.action,
                aliases: uniqueAliases,
                isEnabled: rule.isEnabled
            )
        }
    }

    // MARK: - GAAV Mode

    /// Legacy combined GAAV setting. New behavior uses the split formatting toggles below.
    var gaavModeEnabled: Bool {
        get { self.defaults.object(forKey: Keys.gaavModeEnabled) as? Bool ?? false }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.gaavModeEnabled)
        }
    }

    var gaavLowercaseFirstLetterEnabled: Bool {
        get {
            self.defaults.object(forKey: Keys.gaavLowercaseFirstLetterEnabled) as? Bool ?? self.gaavModeEnabled
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.gaavLowercaseFirstLetterEnabled)
        }
    }

    var gaavRemoveTrailingPeriodEnabled: Bool {
        get {
            self.defaults.object(forKey: Keys.gaavRemoveTrailingPeriodEnabled) as? Bool ?? self.gaavModeEnabled
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.gaavRemoveTrailingPeriodEnabled)
        }
    }

    // MARK: - Continuous Dictation Mode

    /// Legacy combined continuous-dictation setting. New behavior uses the split toggles below.
    var continuousDictationModeEnabled: Bool {
        get { self.defaults.object(forKey: Keys.continuousDictationModeEnabled) as? Bool ?? false }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.continuousDictationModeEnabled)
        }
    }

    var continuousDictationSpacingEnabled: Bool {
        get {
            self.defaults.object(forKey: Keys.continuousDictationSpacingEnabled) as? Bool ?? self.continuousDictationModeEnabled
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.continuousDictationSpacingEnabled)
        }
    }

    var contextAwareCapitalizationEnabled: Bool {
        get {
            self.defaults.object(forKey: Keys.contextAwareCapitalizationEnabled) as? Bool ?? self.continuousDictationModeEnabled
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.contextAwareCapitalizationEnabled)
        }
    }

    var needsDictationFormattingContext: Bool {
        self.continuousDictationSpacingEnabled || self.contextAwareCapitalizationEnabled
    }

    // MARK: - Media Playback Control

    /// When enabled, automatically pauses system media playback when transcription starts.
    /// Only resumes if DictateOn was the one that paused it. On by default so
    /// playing audio does not distract the user while they dictate.
    var pauseMediaDuringTranscription: Bool {
        get { self.defaults.object(forKey: Keys.pauseMediaDuringTranscription) as? Bool ?? true }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.pauseMediaDuringTranscription)
        }
    }

    // MARK: - Custom Dictionary

    /// A custom dictionary entry that maps multiple misheard/alternate spellings to a correct replacement.
    /// For example: ["chat gpt", "chat g p t"] -> "ChatGPT"
    nonisolated struct CustomDictionaryEntry: Codable, Identifiable, Hashable, Sendable {
        let id: UUID
        /// Words/phrases to look for (case-insensitive matching)
        var triggers: [String]
        /// The correct replacement text
        var replacement: String

        init(triggers: [String], replacement: String) {
            self.id = UUID()
            self.triggers = triggers.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            self.replacement = replacement
        }

        init(id: UUID, triggers: [String], replacement: String) {
            self.id = id
            self.triggers = triggers.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            self.replacement = replacement
        }

        /// Trims padding around visible replacement text while preserving an intentional
        /// all-whitespace payload such as a newline, space, or tab.
        static func sanitizedReplacement(_ text: String) -> String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? text : trimmed
        }
    }

    var vocabularyBoostingEnabled: Bool {
        get {
            let value = self.defaults.object(forKey: Keys.vocabularyBoostingEnabled)
            return value as? Bool ?? false
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.vocabularyBoostingEnabled)
            NotificationCenter.default.post(name: .parakeetVocabularyDidChange, object: nil)
        }
    }

    enum AutomaticDictionarySuggestionFrequency: Int, Codable, CaseIterable, Identifiable {
        case first = 1
        case second = 2
        case third = 3

        var id: Int { self.rawValue }

        var displayName: String {
            switch self {
            case .first: "1 correction"
            case .second: "2 corrections"
            case .third: "3 corrections"
            }
        }
    }

    enum AutomaticDictionaryPromptDelay: Int, Codable, CaseIterable, Identifiable {
        case threeQuarters = 750
        case one = 1000
        case two = 2000
        case three = 3000

        var id: Int { self.rawValue }
        var displayName: String {
            switch self {
            case .threeQuarters: "0.75 seconds"
            case .one: "1 second"
            case .two: "2 seconds"
            case .three: "3 seconds"
            }
        }

        var inactivityNanoseconds: UInt64 { UInt64(self.rawValue) * 1_000_000 }
        // Leaving the corrected word should never wait longer than inactivity.
        var completionNanoseconds: UInt64 { min(self.inactivityNanoseconds, 1_000_000_000) }
    }

    var automaticDictionaryPromptDelay: AutomaticDictionaryPromptDelay {
        get {
            AutomaticDictionaryPromptDelay(rawValue: self.defaults.integer(forKey: Keys.automaticDictionaryPromptDelay)) ?? .three
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue.rawValue, forKey: Keys.automaticDictionaryPromptDelay)
        }
    }

    var automaticDictionaryLearningEnabled: Bool {
        get { self.defaults.object(forKey: Keys.automaticDictionaryLearningEnabled) as? Bool ?? true }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.automaticDictionaryLearningEnabled)
        }
    }

    var automaticDictionarySuggestionFrequency: AutomaticDictionarySuggestionFrequency {
        get {
            let stored = self.defaults.integer(forKey: Keys.automaticDictionarySuggestionFrequency)
            return AutomaticDictionarySuggestionFrequency(rawValue: stored) ?? .first
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue.rawValue, forKey: Keys.automaticDictionarySuggestionFrequency)
        }
    }

    var pronunciationMatchingEnabled: Bool {
        get { self.defaults.object(forKey: Keys.pronunciationMatchingEnabled) as? Bool ?? false }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.pronunciationMatchingEnabled)
        }
    }

    /// Custom dictionary entries for word replacement
    var customDictionaryEntries: [CustomDictionaryEntry] {
        get {
            guard let data = defaults.data(forKey: Keys.customDictionaryEntries),
                  let decoded = try? JSONDecoder().decode([CustomDictionaryEntry].self, from: data)
            else {
                return []
            }
            return decoded
        }
        set {
            objectWillChange.send()
            if let encoded = try? JSONEncoder().encode(newValue) {
                self.defaults.set(encoded, forKey: Keys.customDictionaryEntries)
            }
        }
    }

    // MARK: - Speech Model (Unified ASR Model Selection)

    /// Unified speech recognition model selection.
    /// Replaces the old TranscriptionProviderOption + WhisperModelSize dual-setting.
    enum SpeechModel: String, CaseIterable, Identifiable, Codable {
        /// Temporarily disabled in UI/runtime while Parakeet word boosting work is prioritized.
        /// Flip to `true` in a future round to re-enable Qwen without deleting implementation.
        static let qwenPreviewEnabled = false

        // MARK: - FluidAudio Models (Apple Silicon Only)

        case parakeetTDT = "parakeet-tdt"
        case parakeetTDTv2 = "parakeet-tdt-v2"
        case fluidParakeetMini = "fluid-parakeet-mini"
        case fluidParakeetPico = "fluid-parakeet-pico"
        case fluidParakeetPro = "fluid-parakeet-pro"
        case parakeetRealtime = "parakeet-realtime"
        case qwen3Asr = "qwen3-asr"
        case cohereTranscribeSixBit = "cohere-transcribe-6bit"
        case cohereV2Nano = "cohere-v2-nano"
        case nemotronOffline = "nemotron-3.5-offline"
        case nemotronStreaming = "nemotron-3.5-streaming"
        case nemotronStreaming320 = "nemotron-3.5-streaming-320"

        // MARK: - Apple Native

        case appleSpeech = "apple-speech"
        case appleSpeechAnalyzer = "apple-speech-analyzer"

        // MARK: - Whisper Models (Universal)

        case whisperTiny = "whisper-tiny"
        case whisperBase = "whisper-base"
        case whisperSmall = "whisper-small"
        case whisperMedium = "whisper-medium"
        case whisperLargeTurbo = "whisper-large-turbo"
        case whisperLarge = "whisper-large"

        // MARK: - Other transcribe.cpp Models

        case qwen3Asr17B = "qwen3-asr-1.7b"

        var parakeetDescriptor: ParakeetSpeechModelCatalog.Descriptor? {
            ParakeetSpeechModelCatalog.descriptor(forModelID: self.rawValue)
        }

        var cohereV2Descriptor: CohereV2SpeechModelCatalog.Descriptor? {
            CohereV2SpeechModelCatalog.descriptor(forModelID: self.rawValue)
        }

        var isCohereV2Model: Bool {
            self.cohereV2Descriptor != nil
        }

        /// Relative product ratings for display and sorting, not benchmark accuracy.
        var hasPerformanceRatings: Bool {
            guard let descriptor = self.parakeetDescriptor else { return true }
            return descriptor.performanceRatings != nil
        }

        var id: String {
            rawValue
        }

        // MARK: - Display Properties

        var displayName: String {
            switch self {
            case .parakeetTDT, .parakeetTDTv2, .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro: return self.parakeetDescriptor?.displayName ?? self.rawValue
            case .parakeetRealtime: return "Parakeet Flash (Beta)"
            case .qwen3Asr: return "Qwen3 ASR (Beta)"
            case .cohereTranscribeSixBit: return "Cohere Transcribe"
            case .cohereV2Nano: return self.cohereV2Descriptor?.displayName ?? self.rawValue
            case .nemotronOffline: return "Nemotron 3.5 Multilingual"
            case .nemotronStreaming: return "Nemotron Speech 3.5 - Ultra Fast Low Latency"
            case .nemotronStreaming320: return "Nemotron Speech 3.5 - Ultra Fast Low Latency"
            case .appleSpeech: return "Apple ASR Legacy"
            case .appleSpeechAnalyzer: return "Apple Speech - macOS 26+"
            case .whisperTiny: return "Whisper Tiny"
            case .whisperBase: return "Whisper Base"
            case .whisperSmall: return "Whisper Small"
            case .whisperMedium: return "Whisper Medium"
            case .whisperLargeTurbo: return "Whisper Large Turbo"
            case .whisperLarge: return "Whisper Large"
            case .qwen3Asr17B: return "Qwen3 ASR 1.7B"
            }
        }

        var languageSupport: String {
            switch self {
            case .parakeetTDT, .parakeetTDTv2, .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro: return self.parakeetDescriptor?.languageSupport ?? "English Only"
            case .parakeetRealtime: return "English Only (Live Streaming)"
            case .qwen3Asr, .qwen3Asr17B: return "30 Languages"
            case .cohereTranscribeSixBit: return "14 Languages (Select Manually)"
            case .cohereV2Nano: return self.cohereV2Descriptor?.languageSupport ?? "14 Languages"
            case .nemotronOffline, .nemotronStreaming, .nemotronStreaming320: return "Around 40 Languages"
            case .appleSpeech: return "System Languages"
            case .appleSpeechAnalyzer: return "EN, ES, FR, DE, IT, JA, KO, PT, ZH"
            case .whisperTiny, .whisperBase, .whisperSmall, .whisperMedium, .whisperLargeTurbo, .whisperLarge:
                return "99 Languages"
            }
        }

        var downloadSize: String {
            switch self {
            case .parakeetTDT, .parakeetTDTv2, .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro: return self.parakeetDescriptor?.downloadSize ?? ""
            case .parakeetRealtime: return "~449 MB"
            case .qwen3Asr: return "~2.1 GB"
            case .cohereTranscribeSixBit: return "~1.65 GB"
            case .cohereV2Nano: return self.cohereV2Descriptor?.downloadSize ?? ""
            case .nemotronOffline: return "~557 MB"
            case .nemotronStreaming: return "~701 MB"
            case .nemotronStreaming320: return "~701 MB"
            case .appleSpeech: return "Built-in"
            case .appleSpeechAnalyzer: return "Built-in"
            case .whisperTiny: return "~46 MB"
            case .whisperBase: return "~85 MB"
            case .whisperSmall: return "~270 MB"
            case .whisperMedium: return "~832 MB"
            case .whisperLargeTurbo: return "~886 MB"
            case .whisperLarge: return "~1.67 GB"
            case .qwen3Asr17B: return "~2.19 GB"
            }
        }

        var expectedDownloadBytes: Int64 {
            switch self {
            case .parakeetTDT, .parakeetTDTv2, .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro: return self.parakeetDescriptor?.expectedDownloadBytes ?? 0
            case .parakeetRealtime: return 449_190_189
            case .qwen3Asr: return 2000 * 1024 * 1024
            case .cohereTranscribeSixBit: return 1_650_748_785
            case .cohereV2Nano: return self.cohereV2Descriptor?.expectedDownloadBytes ?? 0
            case .nemotronOffline: return 556_552_620
            case .nemotronStreaming, .nemotronStreaming320: return 700_685_415
            case .whisperTiny: return 45_981_088
            case .whisperBase: return 84_962_880
            case .whisperSmall: return 269_751_136
            case .whisperMedium: return 831_538_144
            case .whisperLargeTurbo: return 886_381_728
            case .whisperLarge: return 1_668_741_440
            case .qwen3Asr17B: return 2_185_030_624
            case .appleSpeech, .appleSpeechAnalyzer: return 0
            }
        }

        var requiresAppleSilicon: Bool {
            switch self {
            case .parakeetTDT, .parakeetTDTv2, .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro, .parakeetRealtime, .qwen3Asr, .qwen3Asr17B, .cohereTranscribeSixBit,
                 .cohereV2Nano, .nemotronOffline, .nemotronStreaming, .nemotronStreaming320: return true
            default: return false
            }
        }

        var isWhisperModel: Bool {
            switch self {
            case .parakeetTDT, .parakeetTDTv2, .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro, .parakeetRealtime, .qwen3Asr, .qwen3Asr17B, .cohereTranscribeSixBit,
                 .cohereV2Nano, .nemotronOffline, .nemotronStreaming, .nemotronStreaming320, .appleSpeech,
                 .appleSpeechAnalyzer: return false
            default: return true
            }
        }

        /// The GGUF filename for transcribe.cpp Whisper models.
        var whisperModelFile: String? {
            switch self {
            case .whisperTiny: return "whisper-tiny-Q8_0.gguf"
            case .whisperBase: return "whisper-base-Q8_0.gguf"
            case .whisperSmall: return "whisper-small-Q8_0.gguf"
            case .whisperMedium: return "whisper-medium-Q8_0.gguf"
            case .whisperLargeTurbo: return "whisper-large-v3-turbo-Q8_0.gguf"
            case .whisperLarge: return "whisper-large-v3-Q8_0.gguf"
            case .qwen3Asr17B: return "Qwen3-ASR-1.7B-Q8_0.gguf"
            default: return nil
            }
        }

        var legacyWhisperModelFile: String? {
            switch self {
            case .whisperTiny: return "ggml-tiny.bin"
            case .whisperBase: return "ggml-base.bin"
            case .whisperSmall: return "ggml-small.bin"
            case .whisperMedium: return "ggml-medium.bin"
            case .whisperLargeTurbo: return "ggml-large-v3-turbo.bin"
            case .whisperLarge: return "ggml-large-v3.bin"
            default: return nil
            }
        }

        static let legacyWhisperModelFiles: Set<String> = [
            "ggml-tiny.bin",
            "ggml-base.bin",
            "ggml-small.bin",
            "ggml-medium.bin",
            "ggml-large-v3-turbo.bin",
            "ggml-large-v3.bin",
        ]

        /// The short model name for whisper.cpp internal usage
        var whisperModelName: String? {
            switch self {
            case .whisperTiny: return "tiny"
            case .whisperBase: return "base"
            case .whisperSmall: return "small"
            case .whisperMedium: return "medium"
            case .whisperLargeTurbo: return "large-v3-turbo"
            case .whisperLarge: return "large-v3"
            default: return nil
            }
        }

        // MARK: - Architecture Filtering

        /// Requires macOS 26 (Tahoe) or later
        var requiresMacOS26: Bool {
            switch self {
            case .appleSpeechAnalyzer: return true
            default: return false
            }
        }

        /// Requires macOS 15 or later.
        var requiresMacOS15: Bool {
            switch self {
            case .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro, .qwen3Asr, .cohereTranscribeSixBit, .cohereV2Nano: return true
            default: return false
            }
        }

        /// The only speech models this build lists. The others stay in the code and still run
        /// when something selects them directly, such as a saved choice or a test.
        static let offeredModels: Set<SpeechModel> = [.cohereV2Nano, .parakeetTDTv2, .parakeetTDT]

        /// Returns models available for the current Mac's architecture and OS
        static var availableModels: [SpeechModel] {
            allCases.filter { model in
                guard Self.offeredModels.contains(model) else {
                    return false
                }
                if model == .whisperLargeTurbo, !CPUArchitecture.isAppleSilicon {
                    return false
                }
                if model == .whisperLarge, !CPUArchitecture.isAppleSilicon {
                    return false
                }
                if model == .qwen3Asr, !Self.qwenPreviewEnabled {
                    return false
                }
                if model == .nemotronStreaming320 {
                    return false
                }
                // Filter by Apple Silicon requirement
                if model.requiresAppleSilicon, !CPUArchitecture.isAppleSilicon {
                    return false
                }
                // Filter by macOS 15 requirement
                if model.requiresMacOS15, #unavailable(macOS 15.0) {
                    return false
                }
                // Filter by macOS 26 requirement
                if model.requiresMacOS26 {
                    if #available(macOS 26.0, *) {
                        return true
                    } else {
                        return false
                    }
                }
                return true
            }
        }

        /// Default model for installs that have not saved a choice yet: Cohere Transcribe 2 Nano
        /// wherever it runs, otherwise the earlier default for the architecture.
        static var defaultModel: SpeechModel {
            self.defaultModel(
                cohereV2NanoRuns: self.availableModels.contains(.cohereV2Nano),
                isAppleSilicon: CPUArchitecture.isAppleSilicon
            )
        }

        static func defaultModel(cohereV2NanoRuns: Bool, isAppleSilicon: Bool) -> SpeechModel {
            if cohereV2NanoRuns {
                return .cohereV2Nano
            }
            return isAppleSilicon ? .parakeetTDT : .whisperBase
        }

        // MARK: - UI Card Metadata

        /// Human-readable marketing name for the card UI
        var humanReadableName: String {
            switch self {
            case .parakeetTDT, .parakeetTDTv2, .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro: return self.parakeetDescriptor?.humanReadableName ?? self.rawValue
            case .parakeetRealtime: return "Flash Dictation"
            case .qwen3Asr: return "Qwen3 - Multilingual"
            case .cohereTranscribeSixBit: return "Cohere - High Accuracy"
            case .cohereV2Nano: return self.cohereV2Descriptor?.humanReadableName ?? self.rawValue
            case .nemotronOffline: return "Nemotron 3.5 Multilingual"
            case .nemotronStreaming: return "Nemotron Speech 3.5 - Ultra Fast Low Latency"
            case .nemotronStreaming320: return "Nemotron Speech 3.5 - Ultra Fast Low Latency"
            case .appleSpeech: return "Apple ASR Legacy"
            case .appleSpeechAnalyzer: return "Apple Speech - macOS 26+"
            case .whisperTiny: return "Fast & Light"
            case .whisperBase: return "Standard Choice"
            case .whisperSmall: return "Balanced Speed & Accuracy"
            case .whisperMedium: return "Medium Quality"
            case .whisperLargeTurbo: return "Higher Quality but Faster"
            case .whisperLarge: return "Maximum Accuracy"
            case .qwen3Asr17B: return "Qwen3 - Multilingual 1.7B"
            }
        }

        /// One-line description for the card UI
        var cardDescription: String {
            switch self {
            case .parakeetTDT, .parakeetTDTv2, .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro:
                return self.parakeetDescriptor?.cardDescription ?? ""
            case .parakeetRealtime:
                return "English-only streaming local dictation with low-latency partial text and end-of-utterance detection."
            case .qwen3Asr:
                return "Qwen3 multilingual ASR via FluidAudio. Higher quality, heavier memory footprint."
            case .cohereTranscribeSixBit:
                return "High-accuracy multilingual transcription. Select the language manually before dictation for best results."
            case .cohereV2Nano:
                return self.cohereV2Descriptor?.cardDescription ?? ""
            case .nemotronOffline:
                return "Slower but more accurate NVIDIA Nemotron 3.5 transcription. Supports 40 language-locales with auto or manual language selection."
            case .nemotronStreaming:
                return "NVIDIA Nemotron 3.5 streaming-capable transcription. Supports 40 language-locales with auto or manual language selection."
            case .nemotronStreaming320:
                return "NVIDIA Nemotron 3.5 streaming-capable transcription. Supports 40 language-locales with auto or manual language selection."
            case .appleSpeech:
                return "Built-in macOS speech recognition. No model download required."
            case .appleSpeechAnalyzer:
                return "Advanced and modern on-device recognition for newer macOS devices."
            case .whisperTiny:
                return "Minimal resource usage. Best for older Macs or battery life."
            case .whisperBase:
                return "Good balance of speed and accuracy. Works on any Mac."
            case .whisperSmall:
                return "Better accuracy than Base. Moderate resource usage."
            case .whisperMedium:
                return "High accuracy for demanding tasks. Requires more memory."
            case .whisperLargeTurbo:
                return "Near-maximum accuracy with optimized speed."
            case .whisperLarge:
                return "Best possible accuracy. Large download and memory usage."
            case .qwen3Asr17B:
                return "Automatically detects 30 languages. Transcribes on your Mac after you stop recording."
            }
        }

        /// Minimum recommended RAM in GB for this model to run safely
        var requiredMemoryGB: Double {
            switch self {
            case .parakeetTDT, .parakeetTDTv2, .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro, .parakeetRealtime:
                return 4.0
            case .qwen3Asr:
                return 8.0
            case .cohereTranscribeSixBit:
                return 8.0
            case .cohereV2Nano:
                return self.cohereV2Descriptor?.requiredMemoryGB ?? 4.0
            case .nemotronOffline, .nemotronStreaming, .nemotronStreaming320:
                return 8.0
            case .appleSpeech, .appleSpeechAnalyzer:
                return 2.0 // Built-in, minimal overhead
            case .whisperTiny:
                return 2.0
            case .whisperBase:
                return 3.0
            case .whisperSmall:
                return 4.0
            case .whisperMedium:
                return 5.0
            case .whisperLargeTurbo:
                return 6.0
            case .whisperLarge:
                return 8.0
            case .qwen3Asr17B:
                return 6.0
            }
        }

        /// Warning text for models with high memory requirements, nil if no warning needed
        var memoryWarning: String? {
            switch self {
            case .qwen3Asr:
                return "⚠️ Requires 8GB+ RAM. Best on newer Apple Silicon Macs."
            case .whisperLarge:
                return "⚠️ Requires 10GB+ RAM. May crash on systems with limited memory."
            case .whisperLargeTurbo:
                return "⚠️ Requires 8GB+ RAM. May be unstable on some systems."
            case .whisperMedium:
                return "Requires 6GB+ RAM for stable operation."
            default:
                return nil
            }
        }

        /// Speed rating (1-5, higher is faster)
        var speedRating: Int {
            switch self {
            case .parakeetTDT, .parakeetTDTv2, .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro: return self.parakeetDescriptor?.performanceRatings?.speedRating ?? 0
            case .parakeetRealtime: return 5
            case .qwen3Asr: return 3
            case .cohereTranscribeSixBit: return 3
            case .cohereV2Nano: return self.cohereV2Descriptor?.speedRating ?? 5
            case .nemotronOffline: return 3
            case .nemotronStreaming, .nemotronStreaming320: return 4
            case .appleSpeech: return 4
            case .appleSpeechAnalyzer: return 4
            case .whisperTiny: return 4
            case .whisperBase: return 4
            case .whisperSmall: return 3
            case .whisperMedium: return 2
            case .whisperLargeTurbo: return 3
            case .whisperLarge: return 1
            case .qwen3Asr17B: return 3
            }
        }

        /// Accuracy rating (1-5, higher is more accurate)
        var accuracyRating: Int {
            switch self {
            case .parakeetTDT, .parakeetTDTv2, .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro: return self.parakeetDescriptor?.performanceRatings?.accuracyRating ?? 0
            case .parakeetRealtime: return 4
            case .qwen3Asr: return 4
            case .cohereTranscribeSixBit: return 5
            case .cohereV2Nano: return self.cohereV2Descriptor?.accuracyRating ?? 5
            case .nemotronOffline: return 5
            case .nemotronStreaming, .nemotronStreaming320: return 4
            case .appleSpeech: return 4
            case .appleSpeechAnalyzer: return 4
            case .whisperTiny: return 2
            case .whisperBase: return 3
            case .whisperSmall: return 4
            case .whisperMedium: return 4
            case .whisperLargeTurbo: return 5
            case .whisperLarge: return 5
            case .qwen3Asr17B: return 5
            }
        }

        /// Exact speed percentage (0.0 - 1.0) for the liquid bars
        var speedPercent: Double {
            switch self {
            case .parakeetTDT, .parakeetTDTv2, .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro: return self.parakeetDescriptor?.performanceRatings?.speedPercent ?? 0
            case .parakeetRealtime: return 1.0
            case .qwen3Asr: return 0.45
            case .cohereTranscribeSixBit: return 0.85
            case .cohereV2Nano: return self.cohereV2Descriptor?.speedPercent ?? 0.96
            case .nemotronOffline: return 0.85
            case .nemotronStreaming, .nemotronStreaming320: return 1.0
            case .appleSpeech: return 0.60
            case .appleSpeechAnalyzer: return 0.85
            case .whisperTiny: return 0.90
            case .whisperBase: return 0.80
            case .whisperSmall: return 0.60
            case .whisperMedium: return 0.40
            case .whisperLargeTurbo: return 0.65
            case .whisperLarge: return 0.20
            case .qwen3Asr17B: return 0.50
            }
        }

        /// Exact accuracy percentage (0.0 - 1.0) for the liquid bars
        var accuracyPercent: Double {
            switch self {
            case .parakeetTDT, .parakeetTDTv2, .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro: return self.parakeetDescriptor?.performanceRatings?.accuracyPercent ?? 0
            case .parakeetRealtime: return 0.75
            case .qwen3Asr: return 0.90
            case .cohereTranscribeSixBit: return 0.98
            case .cohereV2Nano: return self.cohereV2Descriptor?.accuracyPercent ?? 0.95
            case .nemotronOffline: return 0.90
            case .nemotronStreaming, .nemotronStreaming320: return 0.85
            case .appleSpeech: return 0.60
            case .appleSpeechAnalyzer: return 0.80
            case .whisperTiny: return 0.40
            case .whisperBase: return 0.60
            case .whisperSmall: return 0.70
            case .whisperMedium: return 0.80
            case .whisperLargeTurbo: return 0.95
            case .whisperLarge: return 1.00
            case .qwen3Asr17B: return 1.00
            }
        }

        /// Optional badge text for the card (e.g., "DictateOn Pick")
        var badgeText: String? {
            switch self {
            case .parakeetTDT: return "DictateOn Pick"
            case .parakeetTDTv2: return "DictateOn Pick"
            case .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro: return "New"
            case .parakeetRealtime: return "Beta"
            case .qwen3Asr: return "Beta"
            case .qwen3Asr17B: return nil
            case .cohereTranscribeSixBit, .cohereV2Nano: return "New"
            case .nemotronOffline, .nemotronStreaming, .nemotronStreaming320: return "New + Beta"
            case .appleSpeechAnalyzer: return "New"
            default: return nil
            }
        }

        /// Optimization level for Apple Silicon (for display)
        var appleSiliconOptimized: Bool {
            switch self {
            case .parakeetTDT, .parakeetTDTv2, .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro, .parakeetRealtime, .qwen3Asr, .cohereTranscribeSixBit,
                 .cohereV2Nano, .nemotronOffline, .nemotronStreaming, .nemotronStreaming320, .appleSpeechAnalyzer:
                return true
            default:
                return false
            }
        }

        /// Whether this model supports real-time streaming/chunk processing.
        /// Large Whisper models are too slow for streaming, so they only do final transcription on stop.
        var supportsStreaming: Bool {
            switch self {
            case .qwen3Asr, .qwen3Asr17B, .whisperMedium, .whisperLargeTurbo, .whisperLarge:
                return false // Too slow for real-time chunk processing
            default:
                return true // All other models support streaming
            }
        }

        var supportsPronunciationMatching: Bool {
            #if arch(arm64)
            switch self {
            case .parakeetTDT, .parakeetTDTv2, .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro:
                return true
            default:
                return false
            }
            #else
            return false
            #endif
        }

        /// Preview update cadence for real-time transcription.
        /// Models without native incremental decoding should use a slower interval.
        var streamingPreviewIntervalSeconds: Double {
            switch self {
            case .parakeetRealtime:
                return 0.2
            case .nemotronStreaming, .nemotronStreaming320:
                return 0.32
            case .cohereTranscribeSixBit:
                return 1.0
            case .cohereV2Nano:
                return self.cohereV2Descriptor?.streamingPreviewIntervalSeconds ?? 0.8
            default:
                return 0.6
            }
        }

        /// Minimum audio required before attempting a preview decode.
        /// Cohere performs better with a slightly larger prefix than the default 1 second.
        var minimumStreamingPreviewSeconds: Double {
            switch self {
            case .parakeetRealtime:
                return 0.2
            case .nemotronStreaming, .nemotronStreaming320:
                return 0.64
            case .cohereTranscribeSixBit:
                return 1.5
            case .cohereV2Nano:
                return self.cohereV2Descriptor?.minimumStreamingPreviewSeconds ?? 0.8
            default:
                return 1.0
            }
        }

        /// Provider category for tab grouping
        enum Provider: String, CaseIterable {
            case nvidia = "NVIDIA"
            case apple = "Apple"
            case openai = "OpenAI"
            case qwen = "Qwen"
            case cohere = "Cohere"
        }

        /// Which provider this model belongs to
        var provider: Provider {
            switch self {
            case .parakeetTDT, .parakeetTDTv2, .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro, .parakeetRealtime, .nemotronOffline, .nemotronStreaming, .nemotronStreaming320:
                return .nvidia
            case .appleSpeech, .appleSpeechAnalyzer:
                return .apple
            case .qwen3Asr, .qwen3Asr17B:
                return .qwen
            case .cohereTranscribeSixBit, .cohereV2Nano:
                return .cohere
            case .whisperTiny, .whisperBase, .whisperSmall, .whisperMedium, .whisperLargeTurbo, .whisperLarge:
                return .openai
            }
        }

        /// Get models filtered by provider
        static func models(for provider: Provider) -> [SpeechModel] {
            self.availableModels.filter { $0.provider == provider }
        }

        /// Whether this model is built-in or already downloaded on disk
        var isInstalled: Bool {
            switch self {
            case .appleSpeech, .appleSpeechAnalyzer:
                return true
            case .parakeetTDT, .parakeetTDTv2, .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro:
                #if canImport(FluidAudio)
                guard let descriptor = self.parakeetDescriptor else { return false }
                return Self.parakeetModelsExist(descriptor: descriptor)
                #else
                return false
                #endif
            case .parakeetRealtime:
                #if canImport(FluidAudio)
                return Self.parakeetRealtimeModelsExist()
                #else
                return false
                #endif
            case .qwen3Asr:
                #if canImport(FluidAudio) && ENABLE_QWEN
                if #available(macOS 15.0, *) {
                    return Qwen3AsrModels.modelsExist(at: Qwen3AsrModels.defaultCacheDirectory())
                }
                return false
                #else
                return false
                #endif
            case .cohereTranscribeSixBit:
                guard
                    let spec = self.externalCoreMLSpec,
                    let directory = SettingsStore.shared.externalCoreMLArtifactsDirectory(for: self)
                else {
                    return false
                }
                return spec.validatesInstalledArtifacts(at: directory)
            case .cohereV2Nano:
                guard let descriptor = self.cohereV2Descriptor,
                      let directory = CohereV2SpeechModelCatalog.defaultCacheDirectory(for: descriptor)
                else {
                    return false
                }
                return descriptor.artifactsAreComplete(at: directory)
            case .nemotronOffline, .nemotronStreaming, .nemotronStreaming320:
                let hint: String
                switch self {
                case .nemotronOffline:
                    hint = "nemotron-3.5-asr-offline-6bit-CoreML"
                default:
                    hint = "nemotron-3.5-asr-streaming320-int8-CoreML"
                }
                let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
                    .appendingPathComponent(hint, isDirectory: true)
                #if arch(arm64)
                return directory.map { NemotronProvider.artifactsAreComplete(at: $0) } ?? false
                #else
                return false
                #endif
            default:
                // Whisper models
                guard let whisperFile = self.whisperModelFile else { return false }
                let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
                    .appendingPathComponent("WhisperModels")
                let modelURL = directory?.appendingPathComponent(whisperFile)
                guard
                    let modelURL,
                    let attributes = try? FileManager.default.attributesOfItem(atPath: modelURL.path),
                    let size = attributes[.size] as? NSNumber,
                    size.int64Value > 0
                else {
                    return false
                }
                return size.int64Value == self.expectedDownloadBytes
            }
        }

        #if canImport(FluidAudio)
        private static func parakeetModelsExist(descriptor: ParakeetSpeechModelCatalog.Descriptor) -> Bool {
            let modelsDirectory = AsrModels.defaultCacheDirectory().deletingLastPathComponent()
            let directory = descriptor.cacheDirectory(in: modelsDirectory)
            return descriptor.artifactsAreComplete(at: directory)
        }

        private static func parakeetRealtimeModelsExist() -> Bool {
            let modelsDirectory = AsrModels.defaultCacheDirectory().deletingLastPathComponent()
            let modelDirectory = modelsDirectory
                .appendingPathComponent("parakeet-eou-streaming", isDirectory: true)
                .appendingPathComponent(Repo.parakeetEou160.folderName, isDirectory: true)

            return ModelNames.ParakeetEOU.requiredModels.allSatisfy { modelName in
                let artifact = modelDirectory.appendingPathComponent(modelName)
                return HuggingFaceModelDownloader.artifactIsComplete(
                    at: artifact,
                    isDirectory: modelName.hasSuffix(".mlmodelc")
                )
            }
        }
        #endif

        /// Brand/provider name for the model (NVIDIA, Apple, OpenAI)
        var brandName: String {
            switch self {
            case .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro:
                return "FluidVoice"
            case .parakeetTDT, .parakeetTDTv2, .parakeetRealtime, .nemotronOffline, .nemotronStreaming, .nemotronStreaming320:
                return "NVIDIA"
            case .qwen3Asr, .qwen3Asr17B:
                return "Qwen"
            case .cohereTranscribeSixBit, .cohereV2Nano:
                return "Cohere"
            case .appleSpeech, .appleSpeechAnalyzer:
                return "Apple"
            case .whisperTiny, .whisperBase, .whisperSmall, .whisperMedium, .whisperLargeTurbo, .whisperLarge:
                return "OpenAI"
            }
        }

        /// Whether this model uses Apple's SF Symbol for branding (apple.logo)
        var usesAppleLogo: Bool {
            switch self {
            case .appleSpeech, .appleSpeechAnalyzer: return true
            default: return false
            }
        }

        /// Brand color for the provider badge
        var brandColorHex: String {
            switch self {
            case .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro:
                return "#1A75FF" // FluidBrandColors.blue
            case .parakeetTDT, .parakeetTDTv2, .parakeetRealtime, .nemotronOffline, .nemotronStreaming, .nemotronStreaming320:
                return "#76B900"
            case .qwen3Asr, .qwen3Asr17B:
                return "#E67E22"
            case .cohereTranscribeSixBit, .cohereV2Nano:
                return "#FA6B3C"
            case .appleSpeech, .appleSpeechAnalyzer:
                return "#A2AAAD" // Apple Gray
            case .whisperTiny, .whisperBase, .whisperSmall, .whisperMedium, .whisperLargeTurbo, .whisperLarge:
                return "#10A37F" // OpenAI Teal
            }
        }
    }

    // MARK: - Transcription Provider (ASR)

    /// Available transcription providers
    enum TranscriptionProviderOption: String, CaseIterable, Identifiable {
        case auto
        case fluidAudio
        case whisper

        var id: String {
            rawValue
        }

        var displayName: String {
            switch self {
            case .auto: return "Automatic (Recommended)"
            case .fluidAudio: return "FluidAudio (Apple Silicon)"
            case .whisper: return "Whisper (Intel/Universal)"
            }
        }

        var description: String {
            switch self {
            case .auto: return "Uses FluidAudio on Apple Silicon, Whisper on Intel"
            case .fluidAudio: return "Fast CoreML-based transcription optimized for M-series chips"
            case .whisper: return "whisper.cpp - CPU-based, works on any Mac"
            }
        }
    }

    /// Selected transcription provider - defaults to "auto" which picks based on architecture
    var selectedTranscriptionProvider: TranscriptionProviderOption {
        get {
            guard let rawValue = defaults.string(forKey: Keys.selectedTranscriptionProvider),
                  let option = TranscriptionProviderOption(rawValue: rawValue)
            else {
                return .auto
            }
            return option
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue.rawValue, forKey: Keys.selectedTranscriptionProvider)
        }
    }

    /// Selected Whisper model size - defaults to "base"
    var whisperModelSize: WhisperModelSize {
        get {
            guard let rawValue = defaults.string(forKey: Keys.whisperModelSize),
                  let size = WhisperModelSize(rawValue: rawValue)
            else {
                return .base
            }
            return size
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue.rawValue, forKey: Keys.whisperModelSize)
        }
    }
}

// swiftlint:enable type_body_length

private extension SettingsStore {
    /// Keys
    enum Keys {
        static let showMainWindowAtLoginLaunch = "ShowMainWindowAtLoginLaunch"
        static let fileTranscriptionSpeakerLabelsEnabled = "FileTranscriptionSpeakerLabelsEnabled"
        static let fileTranscriptionExpectedSpeakerCount = "FileTranscriptionExpectedSpeakerCount"
        static let enableDebugLogs = "EnableDebugLogs"
        static let hotkeyShortcutKey = "HotkeyShortcutKey"
        static let primaryDictationShortcutsKey = "PrimaryDictationShortcuts"
        static let dictationShortcutDefaultsToCommandSection = "DictationShortcutDefaultsToCommandSection"
        static let preferredInputDeviceUID = "PreferredInputDeviceUID"
        static let microphonePriority = "MicrophonePriority"
        static let suppressedMicrophoneUIDs = "SuppressedMicrophoneUIDs"
        static let preferredOutputDeviceUID = "PreferredOutputDeviceUID"
        static let microphoneSelectionMode = "MicrophoneSelectionMode"
        // Keep the original persisted key so existing installs migrate in place.
        static let microphoneSelectionMigrationVersion = "AppOnlyMicrophoneSelectionMigrationVersion"
        static let showMicrophoneChangeAlerts = "ShowMicrophoneChangeAlerts"
        static let showPasteCheckAlerts = "ShowPasteCheckAlerts"
        static let visualizerNoiseThreshold = "VisualizerNoiseThreshold"
        static let launchAtStartup = "LaunchAtStartup"
        static let showInDock = "ShowInDock"
        static let accentColorOption = "AccentColorOption"
        static let customAccentColorHex = "CustomAccentColorHex"
        static let themePreference = "ThemePreference"
        static let enableTranscriptionSounds = "EnableTranscriptionSounds"
        static let transcriptionStartSound = "TranscriptionStartSound"
        static let transcriptionSoundVolume = "TranscriptionSoundVolume"
        static let pressAndHoldMode = "PressAndHoldMode"
        static let hotkeyMode = "HotkeyMode"
        static let holdSpaceToMute = "HoldSpaceToMute"
        static let enableStreamingPreview = "EnableStreamingPreview"
        static let experimentalParakeetUnifiedFinalEnabled = "ExperimentalParakeetUnifiedFinalEnabled"
        static let returnDictationToStartingField = "ReturnDictationToStartingField"
        static let skipSilentRecordingsEnabled = "SkipSilentRecordingsEnabled"
        static let copyTranscriptionToClipboard = "CopyTranscriptionToClipboard"
        static let textInsertionMode = "TextInsertionMode"
        static let spokenSendEnabled = "SpokenSendEnabled"
        static let spokenSendImmediatelyEnabled = "SpokenSendImmediatelyEnabled"
        static let spokenSendPhrase = "SpokenSendPhrase"
        static let spokenSendKey = "SpokenSendKey"
        static let reliablePasteMigrationV1 = "TextInsertionModeMigratedToReliablePasteV1"
        static let autoUpdateCheckEnabled = UpdateKeys.autoUpdateCheckEnabled
        static let showUpdatePopups = UpdateKeys.showUpdatePopups
        static let lastUpdateCheckDate = UpdateKeys.lastUpdateCheckDate
        static let updatePromptSnoozedUntil = UpdateKeys.updatePromptSnoozedUntil
        static let snoozedUpdateVersion = UpdateKeys.snoozedUpdateVersion
        static let playgroundUsed = "PlaygroundUsed"
        static let onboardingCompleted = "OnboardingCompleted"
        static let onboardingGeneration = "OnboardingGeneration"
        static let manualOnboardingResetRequested = "ManualOnboardingResetRequested"
        static let manualOnboardingResetRequestedAt = "ManualOnboardingResetRequestedAt"
        static let onboardingCurrentStep = "OnboardingFlowStep"
        /// Step index of the earlier six-page onboarding; read only until the new key is saved.
        static let legacyOnboardingCurrentStep = "OnboardingCurrentStep"
        static let onboardingPlaygroundValidated = "OnboardingPlaygroundValidated"
        static let onboardingPlaygroundSkipped = "OnboardingPlaygroundSkipped"
        static let onboardingSelectedLanguageID = "OnboardingSelectedLanguageID"

        static let cancelRecordingHotkeyShortcut = "CancelRecordingHotkeyShortcut"
        static let pasteLastTranscriptionHotkeyShortcut = "PasteLastTranscriptionHotkeyShortcut"
        static let pasteLastTranscriptionShortcutEnabled = "PasteLastTranscriptionShortcutEnabled"

        // Filler Words
        static let fillerWords = "FillerWords"
        static let removeFillerWordsEnabled = "RemoveFillerWordsEnabled"
        static let autoConvertPunctuationEnabled = "AutoConvertPunctuationEnabled"
        static let literalDictationFormattingEnabled = "LiteralDictationFormattingEnabled"
        static let punctuationDictionaryPrefix = "PunctuationDictionaryPrefix"
        static let punctuationDictionaryRules = "PunctuationDictionaryRules"
        static let spokenFormattingActionRules = "SpokenFormattingActionRules"

        /// GAAV Mode (removes capitalization and trailing punctuation)
        static let gaavModeEnabled = "GAAVModeEnabled"
        static let gaavLowercaseFirstLetterEnabled = "GAAVLowercaseFirstLetterEnabled"
        static let gaavRemoveTrailingPeriodEnabled = "GAAVRemoveTrailingPeriodEnabled"

        /// Continuous Dictation Mode (append trailing space + smart caps for chaining)
        static let continuousDictationModeEnabled = "ContinuousDictationModeEnabled"
        static let continuousDictationSpacingEnabled = "ContinuousDictationSpacingEnabled"
        static let contextAwareCapitalizationEnabled = "ContextAwareCapitalizationEnabled"

        // Custom Dictionary
        static let customDictionaryEntries = "CustomDictionaryEntries"
        static let automaticDictionaryLearningEnabled = "AutomaticDictionaryLearningEnabled"
        static let automaticDictionarySuggestionFrequency = "AutomaticDictionarySuggestionFrequency"
        static let automaticDictionaryPromptDelay = "AutomaticDictionaryPromptDelay"
        static let vocabularyBoostingEnabled = "VocabularyBoostingEnabled"
        static let pronunciationMatchingEnabled = "PronunciationMatchingEnabled"

        // Transcription Provider (ASR)
        static let selectedTranscriptionProvider = "SelectedTranscriptionProvider"
        static let whisperModelSize = "WhisperModelSize"

        /// Unified Speech Model (replaces above two)
        static let selectedSpeechModel = "SelectedSpeechModel"
        static let selectedWhisperLanguageCode = "SelectedWhisperLanguageCode"
        static let selectedCohereLanguage = "SelectedCohereLanguage"
        static let selectedNemotronLanguage = "SelectedNemotronLanguage"
        static let selectedAppleSpeechLocaleIdentifier = "SelectedAppleSpeechLocaleIdentifier"
        static let externalCoreMLArtifactsDirectories = "ExternalCoreMLArtifactsDirectories"

        // Overlay Position
        static let overlayPosition = "OverlayPosition"
        static let notchPresentationMode = "NotchPresentationMode"
        static let overlayBottomOffset = "OverlayBottomOffset"
        static let overlayBottomOffsetMigratedTo50 = "OverlayBottomOffsetMigratedTo50"
        static let overlaySize = "OverlaySize"
        static let overlayMaterial = "OverlayMaterial"
        static let overlayGlassOpacity = "OverlayGlassOpacity"
        static let transcriptionPreviewCharLimit = "TranscriptionPreviewCharLimit"

        /// Media Playback Control
        static let pauseMediaDuringTranscription = "PauseMediaDuringTranscription"
    }
}

extension SettingsStore {
    enum SpokenSendKey: String, CaseIterable, Identifiable, Codable {
        case enter
        case shiftEnter
        case commandEnter

        var id: String {
            self.rawValue
        }

        var displayName: String {
            switch self {
            case .enter:
                return "Enter"
            case .shiftEnter:
                return "Shift + Enter"
            case .commandEnter:
                return "Command + Enter"
            }
        }

        var eventFlags: CGEventFlags {
            switch self {
            case .enter:
                return []
            case .shiftEnter:
                return .maskShift
            case .commandEnter:
                return .maskCommand
            }
        }
    }

    var spokenSendEnabled: Bool {
        get { self.defaults.object(forKey: Keys.spokenSendEnabled) as? Bool ?? false }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.spokenSendEnabled)
        }
    }

    var spokenSendImmediatelyEnabled: Bool {
        get { self.defaults.object(forKey: Keys.spokenSendImmediatelyEnabled) as? Bool ?? true }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.spokenSendImmediatelyEnabled)
        }
    }

    var spokenSendPhrase: String {
        get { self.defaults.string(forKey: Keys.spokenSendPhrase) ?? "send it" }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.spokenSendPhrase)
        }
    }

    var spokenSendKey: SpokenSendKey {
        get {
            guard let raw = self.defaults.string(forKey: Keys.spokenSendKey),
                  let key = SpokenSendKey(rawValue: raw)
            else {
                return .enter
            }
            return key
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue.rawValue, forKey: Keys.spokenSendKey)
        }
    }

    static func migrateTextInsertionModeToReliablePasteIfNeeded(defaults: UserDefaults) {
        guard !defaults.bool(forKey: Keys.reliablePasteMigrationV1) else { return }
        defaults.set(TextInsertionMode.reliablePaste.rawValue, forKey: Keys.textInsertionMode)
        defaults.set(true, forKey: Keys.reliablePasteMigrationV1)
    }

    enum TextInsertionMode: String, CaseIterable, Identifiable, Codable {
        case reliablePaste
        case standard

        var id: String {
            self.rawValue
        }

        var displayName: String {
            switch self {
            case .standard:
                return "Direct Paste"
            case .reliablePaste:
                return "Clipboard Paste (Recommended)"
            }
        }

        var description: String {
            switch self {
            case .standard:
                return "Posts text directly without changing the clipboard. Some editors may reject or truncate it."
            case .reliablePaste:
                return "Fast, compatible insertion using a temporary clipboard entry that is restored after paste."
            }
        }
    }

    var textInsertionMode: TextInsertionMode {
        get {
            guard let raw = self.defaults.string(forKey: Keys.textInsertionMode),
                  let mode = TextInsertionMode(rawValue: raw)
            else {
                return .reliablePaste
            }
            return mode
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue.rawValue, forKey: Keys.textInsertionMode)
        }
    }

    /// Available Whisper model sizes
    enum WhisperModelSize: String, CaseIterable, Identifiable {
        case tiny = "ggml-tiny.bin"
        case base = "ggml-base.bin"
        case small = "ggml-small.bin"
        case medium = "ggml-medium.bin"
        case large = "ggml-large-v3.bin"

        var id: String {
            rawValue
        }

        var displayName: String {
            switch self {
            case .tiny: return "Tiny (~75 MB)"
            case .base: return "Base (~142 MB)"
            case .small: return "Small (~466 MB)"
            case .medium: return "Medium (~1.5 GB)"
            case .large: return "Large (~2.9 GB)"
            }
        }

        var description: String {
            switch self {
            case .tiny: return "Fastest, lower accuracy"
            case .base: return "Good balance of speed and accuracy"
            case .small: return "Better accuracy, slower"
            case .medium: return "High accuracy, requires more memory"
            case .large: return "Best accuracy, large download"
            }
        }
    }
}

extension SettingsStore.SpeechModel {
    var supportedLanguageCodes: String? {
        switch self {
        case .parakeetTDT, .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro:
            return "BG, HR, CS, DA, NL, EN, ET, FI, FR, DE, EL, HU, IT, LV, LT, MT, PL, PT, RO, SK, SL, ES, SV, RU, UK"
        case .parakeetRealtime:
            return "EN"
        case .cohereTranscribeSixBit, .cohereV2Nano:
            return "AR, DE, EL, EN, ES, FR, IT, JA, KO, NL, PL, PT, VI, ZH"
        case .qwen3Asr, .qwen3Asr17B:
            // https://huggingface.co/Qwen/Qwen3-ASR-1.7B#released-models-description-and-download
            return "ZH, EN, YUE, AR, DE, FR, ES, PT, ID, IT, KO, RU, TH, VI, JA, TR, HI, MS, NL, SV, DA, FI, PL, CS, FIL, FA, EL, HU, MK, RO"
        case .nemotronOffline, .nemotronStreaming, .nemotronStreaming320:
            return "40 language-locales"
        case .appleSpeechAnalyzer:
            return "EN, ES, FR, DE, IT, JA, KO, PT, ZH"
        default:
            return nil
        }
    }

    var supportedLanguageNames: String? {
        switch self {
        case .parakeetTDT, .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro:
            return """
            Bulgarian, Croatian, Czech, Danish, Dutch, English, Estonian, Finnish, French, German, Greek, Hungarian, Italian, Latvian, Lithuanian, Maltese, Polish, Portuguese, Romanian, Slovak, Slovenian, Spanish, Swedish, Russian, and Ukrainian
            """
        case .cohereTranscribeSixBit, .cohereV2Nano:
            return "Arabic, German, Greek, English, Spanish, French, Italian, Japanese, Korean, Dutch, Polish, Portuguese, Vietnamese, and Mandarin Chinese"
        case .qwen3Asr, .qwen3Asr17B:
            return "Chinese, English, Cantonese, Arabic, German, French, Spanish, Portuguese, Indonesian, Italian, Korean, Russian, Thai, " +
                "Vietnamese, Japanese, Turkish, Hindi, Malay, Dutch, Swedish, Danish, Finnish, Polish, Czech, Filipino, Persian, Greek, " +
                "Hungarian, Macedonian, and Romanian"
        case .nemotronOffline, .nemotronStreaming, .nemotronStreaming320:
            return "Spanish, Italian, Portuguese, Hindi, Korean, English, German, French, Russian, Turkish, Vietnamese, Dutch, Japanese, Arabic, " +
                "Ukrainian; Polish, Norwegian Bokmal, Finnish, Mandarin, Czech, Bulgarian, Slovak, Swedish, Croatian, Romanian, Estonian, " +
                "Danish, and Hungarian are Alpha; Greek, Hebrew, Lithuanian, Slovenian, Latvian, Maltese, Thai, and Norwegian Nynorsk are Experimental."
        default:
            return nil
        }
    }
}

extension SettingsStore {
    enum CohereLanguage: String, CaseIterable, Identifiable, Codable {
        case arabic = "ar"
        case german = "de"
        case greek = "el"
        case english = "en"
        case spanish = "es"
        case french = "fr"
        case italian = "it"
        case japanese = "ja"
        case korean = "ko"
        case dutch = "nl"
        case polish = "pl"
        case portuguese = "pt"
        case vietnamese = "vi"
        case mandarinChinese = "zh"

        var id: String {
            self.rawValue
        }

        var displayName: String {
            switch self {
            case .arabic: return "Arabic"
            case .german: return "German"
            case .greek: return "Greek"
            case .english: return "English"
            case .spanish: return "Spanish"
            case .french: return "French"
            case .italian: return "Italian"
            case .japanese: return "Japanese"
            case .korean: return "Korean"
            case .dutch: return "Dutch"
            case .polish: return "Polish"
            case .portuguese: return "Portuguese"
            case .vietnamese: return "Vietnamese"
            case .mandarinChinese: return "Mandarin Chinese"
            }
        }

        var tokenString: String {
            "<|\(self.rawValue)|>"
        }
    }

    // MARK: - Unified Speech Model Selection

    /// The selected speech recognition model.
    /// This unified setting replaces the old TranscriptionProviderOption + WhisperModelSize combination.
    var selectedSpeechModel: SpeechModel {
        get {
            // Check if already using new system
            if let rawValue = defaults.string(forKey: Keys.selectedSpeechModel),
               let model = SpeechModel(rawValue: rawValue)
            {
                // If Qwen was previously selected, transparently fall back while preview is disabled.
                if model == .qwen3Asr, !SpeechModel.qwenPreviewEnabled {
                    return SpeechModel.defaultModel
                }
                if model == .nemotronStreaming320 {
                    return .nemotronStreaming
                }
                let requiresAppleSiliconWhisper = model == .whisperLargeTurbo || model == .whisperLarge
                if requiresAppleSiliconWhisper, !CPUArchitecture.isAppleSilicon {
                    return .whisperBase
                }
                // Validate model is available on this architecture
                if model.requiresAppleSilicon && !CPUArchitecture.isAppleSilicon {
                    return .whisperBase
                }
                if model.requiresMacOS15, #unavailable(macOS 15.0) {
                    return .whisperBase
                }
                if model.requiresMacOS26, #unavailable(macOS 26.0) {
                    return .whisperBase
                }
                return model
            }

            // Migration: Convert old settings to new SpeechModel
            return self.migrateToSpeechModel()
        }
        set {
            objectWillChange.send()
            let model = newValue == .nemotronStreaming320 ? SpeechModel.nemotronStreaming : newValue
            self.defaults.set(model.rawValue, forKey: Keys.selectedSpeechModel)
        }
    }

    /// The language Whisper should transcribe, or `nil` to detect it from each recording.
    /// Existing installs keep automatic detection until the user selects a language.
    var selectedWhisperLanguageCode: String? {
        get {
            Self.whisperLanguageCode(fromStoredValue: self.defaults.string(forKey: Keys.selectedWhisperLanguageCode))
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue ?? Self.automaticWhisperLanguageCode, forKey: Keys.selectedWhisperLanguageCode)
        }
    }

    static func whisperLanguageCode(fromStoredValue value: String?) -> String? {
        guard let value, value != self.automaticWhisperLanguageCode else { return nil }
        return VoiceEngineLanguageCatalog.whisperLanguage(forCode: value) == nil ? nil : value
    }

    static func whisperLanguageBackupValue(for languageCode: String?) -> String {
        languageCode ?? self.automaticWhisperLanguageCode
    }

    static func whisperLanguageCode(fromBackupValue value: String) -> String? {
        value == self.automaticWhisperLanguageCode ? nil : value
    }

    var selectedCohereLanguage: CohereLanguage {
        get {
            if let rawValue = self.defaults.string(forKey: Keys.selectedCohereLanguage),
               let language = CohereLanguage(rawValue: rawValue)
            {
                return language
            }
            return .english
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue.rawValue, forKey: Keys.selectedCohereLanguage)
        }
    }

    var selectedNemotronLanguage: NemotronLanguage {
        get {
            if let rawValue = self.defaults.string(forKey: Keys.selectedNemotronLanguage),
               let language = NemotronLanguage.supportedLanguage(rawValue: rawValue)
            {
                return language
            }
            return .english
        }
        set {
            objectWillChange.send()
            self.defaults.set(newValue.rawValue, forKey: Keys.selectedNemotronLanguage)
        }
    }

    /// Read only the persisted choice; callers can resolve the fallback off the main thread.
    func storedExternalCoreMLArtifactsPath(for model: SpeechModel) -> String? {
        let paths = self.defaults.dictionary(forKey: Keys.externalCoreMLArtifactsDirectories) as? [String: String] ?? [:]
        guard let path = paths[model.rawValue], !path.isEmpty else { return nil }
        return path
    }

    func externalCoreMLArtifactsDirectory(for model: SpeechModel) -> URL? {
        guard let spec = model.externalCoreMLSpec else { return nil }
        let paths = self.defaults.dictionary(forKey: Keys.externalCoreMLArtifactsDirectories) as? [String: String] ?? [:]
        if let storedPath = paths[model.rawValue], storedPath.isEmpty == false {
            return URL(fileURLWithPath: storedPath, isDirectory: true)
        }

        let cachesDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        let fallback = cachesDirectory?.appendingPathComponent(spec.artifactFolderHint, isDirectory: true)
        guard let fallback else { return nil }
        if FileManager.default.fileExists(atPath: fallback.path) {
            return fallback
        }
        return nil
    }

    func setExternalCoreMLArtifactsDirectory(_ directory: URL?, for model: SpeechModel) {
        guard model.requiresExternalArtifacts else { return }
        objectWillChange.send()
        var paths = self.defaults.dictionary(forKey: Keys.externalCoreMLArtifactsDirectories) as? [String: String] ?? [:]
        if let directory {
            paths[model.rawValue] = directory.standardizedFileURL.path
        } else {
            paths.removeValue(forKey: model.rawValue)
        }
        self.defaults.set(paths, forKey: Keys.externalCoreMLArtifactsDirectories)
    }

    /// Migrates old TranscriptionProviderOption + WhisperModelSize settings to new SpeechModel
    private func migrateToSpeechModel() -> SpeechModel {
        let oldProvider = self.defaults.string(forKey: Keys.selectedTranscriptionProvider) ?? "auto"
        let oldWhisperSize = self.defaults.string(forKey: Keys.whisperModelSize) ?? "ggml-base.bin"

        let newModel: SpeechModel

        switch oldProvider {
        case "whisper":
            // Map old whisper size to new model
            switch oldWhisperSize {
            case "ggml-tiny.bin": newModel = .whisperTiny
            case "ggml-base.bin": newModel = .whisperBase
            case "ggml-small.bin": newModel = .whisperSmall
            case "ggml-medium.bin": newModel = .whisperMedium
            case "ggml-large-v3.bin": newModel = CPUArchitecture.isAppleSilicon ? .whisperLarge : .whisperBase
            default: newModel = .whisperBase
            }
        case "fluidAudio":
            newModel = CPUArchitecture.isAppleSilicon ? .parakeetTDT : .whisperBase
        default: // "auto"
            newModel = SpeechModel.defaultModel
        }

        // Persist the migrated value
        self.defaults.set(newModel.rawValue, forKey: Keys.selectedSpeechModel)
        DebugLogger.shared.info("Migrated speech model settings: \(oldProvider)/\(oldWhisperSize) -> \(newModel.rawValue)", source: "SettingsStore")

        return newModel
    }
}
