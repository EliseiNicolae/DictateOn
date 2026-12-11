import AppKit
import Foundation

/// Which keyboard events the tap thread must ask the main thread about before passing them on.
/// The rule: when this says no, `GlobalHotkeyManager.handleKeyEvent` would have returned the event
/// unchanged and would not have used the tap proxy, so the tap thread passes it on at once and the
/// main thread does its bookkeeping afterwards.
nonisolated struct HotkeyTapRouting: Equatable, Sendable {
    /// Shortcut capture can swallow any key, and an owned Space has to be typed before the next key.
    var consultsEveryKey: Bool
    /// Key codes whose key-down or key-up can be swallowed.
    var keyCodes: Set<UInt16>
    /// Modifier key codes whose flags-changed event can be swallowed.
    var modifierKeyCodes: Set<UInt16>

    /// In force until the main thread has published real values.
    static let consultEverything = HotkeyTapRouting(consultsEveryKey: true, keyCodes: [], modifierKeyCodes: [])

    static let spaceKeyCode: UInt16 = 49
    /// Every key that reports through flags-changed events and can be part of a shortcut.
    static let shortcutModifierKeyCodes: [UInt16] = [63, 55, 54, 58, 61, 59, 62, 56, 60]

    func needsConsult(type: CGEventType, keyCode: UInt16) -> Bool {
        guard !self.consultsEveryKey else { return true }
        switch type {
        case .keyDown, .keyUp:
            return self.keyCodes.contains(keyCode)
        case .flagsChanged:
            return self.modifierKeyCodes.contains(keyCode)
        default:
            // The handler passes every other type through.
            return false
        }
    }
}

/// The live values `handleKeyEvent` decides with, gathered on the main thread.
struct HotkeyTapRoutingInputs {
    var primaryShortcuts: [HotkeyShortcut] = []
    var cancelShortcut: HotkeyShortcut?
    /// Nil while the feature is off.
    var pasteLastShortcut: HotkeyShortcut?
    /// Key code of the keyboard shortcut that is held down right now.
    var heldPrimaryKeyCode: UInt16?
    var isShortcutCaptureActive = false
    var isHoldToMuteEnabled = false
    var isDictationRunningOrStarting = false
    var holdToMuteOwnsSpace = false
}

extension HotkeyTapRouting {
    @MainActor
    init(_ inputs: HotkeyTapRoutingInputs) {
        var keyCodes: Set<UInt16> = []
        var modifierKeyCodes: Set<UInt16> = []

        for shortcut in inputs.primaryShortcuts where !shortcut.isMouseShortcut {
            // A bare typing key never matches as a recording shortcut, so it stays ordinary typing.
            if !shortcut.requiresModifierForRecording {
                keyCodes.insert(shortcut.keyCode)
            }
            guard shortcut.isModifierOnlyShortcut else { continue }
            // Same two forms as `ModifierOnlyShortcutFlagsDecision`: explicit key codes start and
            // finish the press themselves, the flag-only form accepts either side of each modifier.
            let explicitKeyCodes = shortcut.normalizedModifierKeyCodes
            if !explicitKeyCodes.isEmpty {
                modifierKeyCodes.formUnion(explicitKeyCodes)
            } else if let expectedFlags = shortcut.expectedModifierFlags {
                modifierKeyCodes.formUnion(Self.shortcutModifierKeyCodes.filter { keyCode in
                    HotkeyShortcut.modifierFlag(forKeyCode: keyCode).map(expectedFlags.contains) ?? false
                })
            }
        }

        // Cancel and paste-last match without the bare-key exemption, and only as keyboard shortcuts.
        for shortcut in [inputs.cancelShortcut, inputs.pasteLastShortcut] {
            guard let shortcut, !shortcut.isMouseShortcut else { continue }
            keyCodes.insert(shortcut.keyCode)
        }

        // The release of a held shortcut is swallowed by key code alone, even after its binding changed.
        if let heldPrimaryKeyCode = inputs.heldPrimaryKeyCode {
            keyCodes.insert(heldPrimaryKeyCode)
        }

        // Space can only become owned while a dictation is running or starting with the setting on.
        if inputs.isHoldToMuteEnabled, inputs.isDictationRunningOrStarting {
            keyCodes.insert(Self.spaceKeyCode)
        }

        self.init(
            consultsEveryKey: inputs.isShortcutCaptureActive || inputs.holdToMuteOwnsSpace,
            keyCodes: keyCodes,
            modifierKeyCodes: modifierKeyCodes
        )
    }
}

/// Published by the main thread, read by the tap thread for every key.
final nonisolated class HotkeyTapRoutingStore: @unchecked Sendable {
    private let lock = NSLock()
    private var routing = HotkeyTapRouting.consultEverything

    var current: HotkeyTapRouting {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.routing
    }

    func publish(_ routing: HotkeyTapRouting) {
        self.lock.lock()
        self.routing = routing
        self.lock.unlock()
    }
}

/// A tap proxy is only valid while its callback is running. The tap thread ends the lease before
/// it returns, so a handler still running on the main thread gets nil from then on.
final nonisolated class HotkeyTapProxyLease: @unchecked Sendable {
    private let lock = NSLock()
    private var proxy: CGEventTapProxy?
    private var gaveUpProxy = false

    init(_ proxy: CGEventTapProxy?) {
        self.proxy = proxy
    }

    /// True once the callback this lease had a proxy for has returned. It never turns false again.
    var hasEnded: Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.gaveUpProxy
    }

    /// The tap thread cannot return while `body` runs, so keep it to the post call itself.
    func withProxy(_ body: (CGEventTapProxy?) -> Void) {
        self.lock.lock()
        defer { self.lock.unlock() }
        body(self.proxy)
    }

    func end() {
        self.lock.lock()
        if self.proxy != nil {
            self.gaveUpProxy = true
        }
        self.proxy = nil
        self.lock.unlock()
    }
}

/// Hands every tap event to the main thread in arrival order and, for the events that need an
/// answer, waits for it for a bounded time. After one wait runs out, nothing waits again until the
/// main thread has handled everything that was queued, so a long stall costs one budget in total.
/// `deliver` must always be called from the same thread (the tap thread), or the order is lost.
final nonisolated class HotkeyTapConsultGate: @unchecked Sendable {
    /// Longest the tap thread waits for the main thread. macOS turns off a tap that holds an event
    /// too long (undocumented, believed to be about a second), so this stays far below that.
    static let consultBudget: TimeInterval = 0.25

    nonisolated enum Outcome: Equatable, Sendable {
        /// No answer was needed. The handler runs afterwards.
        case notConsulted
        case answered(swallow: Bool)
        /// The main thread did not answer in time. The handler still runs; its answer is ignored.
        case timedOut
        /// An answer was needed, but an earlier consult timed out and the main thread has not
        /// caught up yet. The handler still runs; its answer is ignored.
        case stalled

        var swallowsEvent: Bool {
            self == .answered(swallow: true)
        }
    }

    nonisolated enum StallEvent: Equatable, Sendable {
        case began(eventType: CGEventType, budget: TimeInterval)
        /// `unchecked` counts the events that needed an answer and went on without one, the one
        /// that timed out included. Events that needed none are not counted.
        case ended(duration: TimeInterval, unchecked: Int)
    }

    /// Fields are guarded by the gate's lock.
    private final nonisolated class Ticket: @unchecked Sendable {
        let answered = DispatchSemaphore(value: 0)
        var swallow: Bool?
        var isAbandoned = false
    }

    private nonisolated struct Stall {
        let startedAt: UInt64
        var unchecked: Int
    }

    private let budget: TimeInterval
    private let enqueue: @Sendable (@escaping @Sendable () -> Void) -> Void
    private let onStall: @Sendable (StallEvent) -> Void
    private let lock = NSLock()
    private var undrainedDeliveries = 0
    /// Set while the breaker is open.
    private var stall: Stall?

    /// `enqueue` must run its blocks one at a time, in the order they were given. `onStall` is
    /// called with the gate's lock held, so that a stall's end is never reported before its
    /// beginning; it must not call back into the gate.
    init(
        budget: TimeInterval = HotkeyTapConsultGate.consultBudget,
        enqueue: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) },
        onStall: @escaping @Sendable (StallEvent) -> Void = HotkeyTapConsultGate.logStall
    ) {
        self.budget = budget
        self.enqueue = enqueue
        self.onStall = onStall
    }

    var isStalled: Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.stall != nil
    }

    var undrainedDeliveryCount: Int {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.undrainedDeliveries
    }

    /// `handler` runs exactly once on the main thread and returns whether it wants the event
    /// swallowed. `swallowForfeited` runs right after it when that wish came too late to honour.
    func deliver(
        needsConsult: Bool,
        eventType: CGEventType,
        handler: @escaping @Sendable () -> Bool,
        swallowForfeited: @escaping @Sendable () -> Void = {}
    ) -> Outcome {
        let submittedAt = DispatchTime.now().uptimeNanoseconds
        let ticket: Ticket?
        let outcomeWithoutWaiting: Outcome

        self.lock.lock()
        self.undrainedDeliveries += 1
        if !needsConsult {
            ticket = nil
            outcomeWithoutWaiting = .notConsulted
        } else if self.stall != nil {
            self.stall?.unchecked += 1
            ticket = nil
            outcomeWithoutWaiting = .stalled
        } else {
            ticket = Ticket()
            outcomeWithoutWaiting = .notConsulted
        }
        self.lock.unlock()

        self.enqueue {
            let swallow = handler()
            let answerDelivered = self.complete(ticket, swallow: swallow)
            if swallow, !answerDelivered {
                swallowForfeited()
            }
        }

        guard let ticket else { return outcomeWithoutWaiting }

        if ticket.answered.wait(timeout: .now() + self.budget) == .timedOut {
            self.lock.lock()
            // The answer may have arrived between the timeout and this lock; then it still counts.
            if ticket.swallow == nil {
                ticket.isAbandoned = true
                self.stall = Stall(startedAt: submittedAt, unchecked: 1)
                self.onStall(.began(eventType: eventType, budget: self.budget))
                self.lock.unlock()
                return .timedOut
            }
            self.lock.unlock()
        }

        self.lock.lock()
        let swallow = ticket.swallow ?? false
        self.lock.unlock()
        return .answered(swallow: swallow)
    }

    /// Returns whether the tap thread was still waiting for this answer.
    private func complete(_ ticket: Ticket?, swallow: Bool) -> Bool {
        self.lock.lock()
        var answerDelivered = false
        if let ticket, !ticket.isAbandoned {
            ticket.swallow = swallow
            answerDelivered = true
        }
        self.undrainedDeliveries -= 1
        if self.undrainedDeliveries == 0, let stall = self.stall {
            self.stall = nil
            let elapsed = DispatchTime.now().uptimeNanoseconds - stall.startedAt
            self.onStall(.ended(duration: TimeInterval(elapsed) / 1_000_000_000, unchecked: stall.unchecked))
        }
        self.lock.unlock()

        if answerDelivered {
            ticket?.answered.signal()
        }
        return answerDelivered
    }

    /// Event type and counts only: ordinary typing passes through here, so no key codes or characters.
    static func logStall(_ event: StallEvent) {
        switch event {
        case let .began(eventType, budget):
            DebugLogger.shared.warning(
                "Main thread did not answer a \(Self.name(of: eventType)) within \(Int((budget * 1000).rounded())) ms — passing key events through unchecked until it catches up",
                source: "GlobalHotkeyManager"
            )
        case let .ended(duration, unchecked):
            DebugLogger.shared.info(
                "Main thread caught up after \(Int((duration * 1000).rounded())) ms — \(unchecked) key event(s) that needed a shortcut check went through without one",
                source: "GlobalHotkeyManager"
            )
        }
    }

    private static func name(of type: CGEventType) -> String {
        switch type {
        case .keyDown: return "key-down"
        case .keyUp: return "key-up"
        case .flagsChanged: return "modifier change"
        default: return "event of type \(type.rawValue)"
        }
    }
}
