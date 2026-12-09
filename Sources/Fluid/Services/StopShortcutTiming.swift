import CoreGraphics
import Foundation

/// When the shortcut that stops a recording began to be pressed, from the keyboard and mouse events the hotkey tap
/// sees. The keys make their own sound, often louder than the voice, and in toggle mode the recording only stops when
/// the key comes back up; Stop uses this to tell that sound from speech.
@MainActor
enum StopShortcutTiming {
    static let modifierKeys: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn]

    /// Pressing a shortcut, from its first key down to the release that stops the recording, takes less than this.
    static let longestPressSeconds: TimeInterval = 0.8

    /// System uptime when a modifier last went down with none held before.
    private(set) static var modifierDownAt: TimeInterval?
    /// System uptime when the dictation shortcut's key or button last went down.
    private(set) static var shortcutDownAt: TimeInterval?
    private static var modifiersHeld = false

    /// Takes the modifier state of a `flagsChanged` event.
    static func note(flags: CGEventFlags, at uptime: TimeInterval) {
        let held = !flags.isDisjoint(with: self.modifierKeys)
        if held, !self.modifiersHeld {
            self.modifierDownAt = uptime
        }
        self.modifiersHeld = held
    }

    static func noteShortcutDown(at uptime: TimeInterval) {
        self.shortcutDownAt = uptime
    }

    /// When the shortcut that stopped a recording at `stopUptime` began to be pressed: the earliest of its key and a
    /// modifier pressed with it, if within `longestPressSeconds` before the stop. Nil when neither is that recent.
    static func pressStart(before stopUptime: TimeInterval) -> TimeInterval? {
        [self.modifierDownAt, self.shortcutDownAt]
            .compactMap { $0 }
            .filter { $0 <= stopUptime && stopUptime - $0 <= self.longestPressSeconds }
            .min()
    }

    /// The sample where something that happened at `uptime` sits in a 16 kHz recording of `sampleCount` samples that
    /// ended at `endUptime`. Captured audio reaches the buffer a little late, so this errs early.
    nonisolated static func sample(atUptime uptime: TimeInterval, recordingEndedAt endUptime: TimeInterval, sampleCount: Int) -> Int {
        max(0, sampleCount - Int(((endUptime - uptime) * 16_000).rounded()))
    }

    #if DEBUG
    static func resetForTesting() {
        self.modifierDownAt = nil
        self.shortcutDownAt = nil
        self.modifiersHeld = false
    }
    #endif
}
