import AppKit
@testable import Roger_That_Debug
import XCTest

/// Never used as a proxy: the tests only look at whether it is handed out.
private let fakeTapProxy = OpaquePointer(bitPattern: 0x1234)

/// What the tap thread decides without the main thread: which events need an answer, and how
/// long it may use the tap proxy.
final class HotkeyTapRoutingTests: XCTestCase {
    private static let keyboardTypes: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]

    // MARK: - Routing derivation

    @MainActor
    func testNoShortcutsConsultNothing() {
        let routing = HotkeyTapRouting(HotkeyTapRoutingInputs())
        XCTAssertEqual(routing, HotkeyTapRouting(consultsEveryKey: false, keyCodes: [], modifierKeyCodes: []))
        for type in Self.keyboardTypes {
            for keyCode in UInt16(0)...255 {
                XCTAssertFalse(routing.needsConsult(type: type, keyCode: keyCode))
            }
        }
    }

    @MainActor
    func testKeyWithModifiersConsultsItsKeyAndNoModifierChange() {
        let routing = self.routing(primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])])
        XCTAssertEqual(routing, HotkeyTapRouting(consultsEveryKey: false, keyCodes: [2], modifierKeyCodes: []))
        XCTAssertTrue(routing.needsConsult(type: .keyDown, keyCode: 2))
        XCTAssertTrue(routing.needsConsult(type: .keyUp, keyCode: 2), "The release is swallowed by key code alone")
        XCTAssertFalse(routing.needsConsult(type: .keyDown, keyCode: 3))
        for keyCode in HotkeyTapRouting.shortcutModifierKeyCodes + [57] {
            XCTAssertFalse(routing.needsConsult(type: .flagsChanged, keyCode: keyCode), "Pressing the modifiers of a chord is ordinary input")
        }
    }

    @MainActor
    func testModifierOnlyShortcutWithExplicitKeysConsultsOnlyThoseKeys() {
        let cases: [(shortcut: HotkeyShortcut, keys: Set<UInt16>)] = [
            (HotkeyShortcut(keyCode: 61, modifierFlags: []), [61]),
            (HotkeyShortcut(keyCode: 58, modifierFlags: [], modifierKeyCodes: [58]), [58]),
            (HotkeyShortcut(keyCode: 63, modifierFlags: []), [63]),
            (HotkeyShortcut(keyCode: 59, modifierFlags: [], modifierKeyCodes: [59, 55]), [55, 59]),
        ]
        for (shortcut, keys) in cases {
            let routing = self.routing(primary: [shortcut])
            XCTAssertEqual(routing.modifierKeyCodes, keys, shortcut.displayString)
            XCTAssertEqual(routing.keyCodes, [shortcut.keyCode], shortcut.displayString)
            for keyCode in HotkeyTapRouting.shortcutModifierKeyCodes + [57] {
                XCTAssertEqual(
                    routing.needsConsult(type: .flagsChanged, keyCode: keyCode),
                    keys.contains(keyCode),
                    "\(shortcut.displayString): modifier key \(keyCode)"
                )
            }
            XCTAssertFalse(routing.needsConsult(type: .keyDown, keyCode: 0), "Typing while the modifier is held stays ordinary")
        }
    }

    @MainActor
    func testFlagOnlyModifierShortcutConsultsBothSidesOfEachModifier() {
        let cases: [(shortcut: HotkeyShortcut, keys: Set<UInt16>)] = [
            (HotkeyShortcut(keyCode: 58, modifierFlags: [.command]), [54, 55, 58, 61]),
            (HotkeyShortcut(keyCode: 59, modifierFlags: [.shift]), [56, 59, 60, 62]),
            (HotkeyShortcut(keyCode: 63, modifierFlags: [.option]), [58, 61, 63]),
        ]
        for (shortcut, keys) in cases {
            XCTAssertTrue(shortcut.normalizedModifierKeyCodes.isEmpty, "The fixture must be the flag-only form")
            XCTAssertEqual(self.routing(primary: [shortcut]).modifierKeyCodes, keys, shortcut.displayString)
        }
    }

    @MainActor
    func testBareTypingKeyAndMouseBindingsStayOrdinaryInput() {
        let bareLetter = HotkeyShortcut(keyCode: 31, modifierFlags: [])
        let bareSpace = HotkeyShortcut(keyCode: 49, modifierFlags: [])
        let mouse = HotkeyShortcut(mouseButton: 3, modifierFlags: [.command])
        XCTAssertTrue(bareLetter.requiresModifierForRecording)
        XCTAssertEqual(
            self.routing(primary: [bareLetter, bareSpace, mouse]),
            HotkeyTapRouting(consultsEveryKey: false, keyCodes: [], modifierKeyCodes: []),
            "A bare letter never matches as a recording shortcut, and a mouse shortcut's placeholder key code is not the A key"
        )

        let bareFunctionKey = HotkeyShortcut(keyCode: 96, modifierFlags: [])
        let shiftedLetter = HotkeyShortcut(keyCode: 31, modifierFlags: [.shift])
        XCTAssertFalse(bareFunctionKey.requiresModifierForRecording)
        XCTAssertEqual(self.routing(primary: [bareFunctionKey, shiftedLetter]).keyCodes, [31, 96])
    }

    @MainActor
    func testCancelAndPasteLastKeysAreConsultedEvenAsBareKeys() {
        var inputs = HotkeyTapRoutingInputs(cancelShortcut: HotkeyShortcut(keyCode: 53, modifierFlags: []))
        XCTAssertEqual(HotkeyTapRouting(inputs).keyCodes, [53])

        // The manager hands over nil while the paste-last feature is off.
        XCTAssertNil(inputs.pasteLastShortcut)
        inputs.pasteLastShortcut = HotkeyShortcut(keyCode: 9, modifierFlags: [])
        XCTAssertEqual(HotkeyTapRouting(inputs).keyCodes, [9, 53])
        XCTAssertTrue(HotkeyTapRouting(inputs).modifierKeyCodes.isEmpty)

        inputs.cancelShortcut = nil
        inputs.pasteLastShortcut = HotkeyShortcut(mouseButton: 2, modifierFlags: [])
        XCTAssertTrue(HotkeyTapRouting(inputs).keyCodes.isEmpty, "A mouse button never arrives through the keyboard tap")
    }

    @MainActor
    func testHeldShortcutKeyIsConsultedWithoutABinding() {
        let routing = HotkeyTapRouting(HotkeyTapRoutingInputs(heldPrimaryKeyCode: 40))
        XCTAssertEqual(routing.keyCodes, [40])
        XCTAssertTrue(routing.needsConsult(type: .keyUp, keyCode: 40))
        XCTAssertFalse(routing.needsConsult(type: .flagsChanged, keyCode: 40))
    }

    @MainActor
    func testSpaceIsConsultedOnlyWhileHoldToMuteCanBegin() {
        let settingOnly = HotkeyTapRouting(HotkeyTapRoutingInputs(isHoldToMuteEnabled: true))
        XCTAssertFalse(settingOnly.needsConsult(type: .keyDown, keyCode: 49), "No dictation runs, so Space cannot mute anything")
        var inputs = HotkeyTapRoutingInputs(isDictationRunningOrStarting: true)
        XCTAssertFalse(HotkeyTapRouting(inputs).needsConsult(type: .keyDown, keyCode: 49), "The setting is off")

        inputs.isHoldToMuteEnabled = true
        let armed = HotkeyTapRouting(inputs)
        XCTAssertTrue(armed.needsConsult(type: .keyDown, keyCode: 49))
        XCTAssertTrue(armed.needsConsult(type: .keyUp, keyCode: 49))
        XCTAssertFalse(armed.consultsEveryKey)
        XCTAssertFalse(armed.needsConsult(type: .keyDown, keyCode: 0), "Letters stay ordinary while dictating")
    }

    @MainActor
    func testOwnedSpaceAndShortcutCaptureConsultEveryKey() {
        // Space stays owned until its key-up, even after the dictation and the setting are gone.
        let consultAll = [
            HotkeyTapRoutingInputs(holdToMuteOwnsSpace: true),
            HotkeyTapRoutingInputs(isShortcutCaptureActive: true),
        ]
        for inputs in consultAll {
            let routing = HotkeyTapRouting(inputs)
            XCTAssertTrue(routing.consultsEveryKey)
            for type in Self.keyboardTypes {
                for keyCode in UInt16(0)...255 {
                    XCTAssertTrue(routing.needsConsult(type: type, keyCode: keyCode))
                }
            }
        }
    }

    func testEventTypesTheHandlerPassesOnAreNotConsulted() {
        let routing = HotkeyTapRouting(consultsEveryKey: false, keyCodes: [2, 61], modifierKeyCodes: [58, 61])
        let otherTypes: [CGEventType] = [.null, .leftMouseDown, .otherMouseUp, .scrollWheel, .tapDisabledByTimeout, .tapDisabledByUserInput]
        for type in otherTypes {
            for keyCode: UInt16 in [2, 58, 61] {
                XCTAssertFalse(routing.needsConsult(type: type, keyCode: keyCode), "type \(type.rawValue), key \(keyCode)")
            }
        }
        XCTAssertFalse(routing.needsConsult(type: .flagsChanged, keyCode: 2), "Key codes and modifier key codes are separate lists")
        XCTAssertFalse(routing.needsConsult(type: .keyDown, keyCode: 58))
    }

    /// Whatever the tracking state, a modifier change that starts or finishes a modifier-only
    /// press has to be one the snapshot consults.
    @MainActor
    func testEveryModifierChangeAModifierOnlyShortcutActsOnIsConsulted() {
        let shortcuts = [
            HotkeyShortcut(keyCode: 61, modifierFlags: []),
            HotkeyShortcut(keyCode: 58, modifierFlags: [], modifierKeyCodes: [58]),
            HotkeyShortcut(keyCode: 63, modifierFlags: []),
            HotkeyShortcut(keyCode: 55, modifierFlags: []),
            HotkeyShortcut(keyCode: 56, modifierFlags: []),
            HotkeyShortcut(keyCode: 59, modifierFlags: [], modifierKeyCodes: [59, 55]),
            HotkeyShortcut(keyCode: 58, modifierFlags: [], modifierKeyCodes: [58, 56]),
            HotkeyShortcut(keyCode: 58, modifierFlags: [.command]),
            HotkeyShortcut(keyCode: 59, modifierFlags: [.shift]),
            HotkeyShortcut(keyCode: 63, modifierFlags: [.option]),
        ]
        let families: [NSEvent.ModifierFlags] = [.function, .command, .option, .control, .shift]
        let flagCombinations = (0..<32).map { bits in
            families.enumerated().reduce(into: NSEvent.ModifierFlags()) { flags, entry in
                if bits & (1 << entry.offset) != 0 {
                    flags.insert(entry.element)
                }
            }
        }
        let modifierKeys = HotkeyTapRouting.shortcutModifierKeyCodes
        let pressedSets: [Set<UInt16>] = [[]] + modifierKeys.map { [$0] }
            + [[55, 54], [58, 61], [59, 62], [56, 60], [59, 55], [58, 55], [58, 56], [63, 61]]
        var acted = 0

        for shortcut in shortcuts {
            let routing = self.routing(primary: [shortcut])
            for pressed in pressedSets {
                let states = [
                    self.trackingState(pressed: pressed, active: nil, isModeKeyPressed: false),
                    self.trackingState(pressed: pressed, active: shortcut, isModeKeyPressed: true),
                    // A press that began before the owning shortcut was tracked.
                    self.trackingState(pressed: pressed, active: nil, isModeKeyPressed: true),
                ]
                for state in states {
                    for modifiers in flagCombinations {
                        for keyCode in modifierKeys + [0, 57] {
                            let decision = ModifierOnlyShortcutFlagsDecision.evaluate(
                                shortcut: shortcut,
                                holdModeType: .transcription,
                                isEnabled: true,
                                keyCode: keyCode,
                                modifiers: modifiers,
                                state: state
                            )
                            guard decision.outcome != .ignore else { continue }
                            acted += 1
                            guard routing.needsConsult(type: .flagsChanged, keyCode: keyCode) else {
                                return XCTFail("\(shortcut.displayString) acts on modifier key \(keyCode) with flags \(modifiers.rawValue), which the snapshot passes on unasked")
                            }
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(acted, 0)
    }

    // MARK: - Store

    func testStoreConsultsEverythingUntilTheMainThreadHasPublished() {
        let store = HotkeyTapRoutingStore()
        XCTAssertEqual(store.current, .consultEverything)
        for type in Self.keyboardTypes {
            XCTAssertTrue(store.current.needsConsult(type: type, keyCode: 0))
        }

        let published = HotkeyTapRouting(consultsEveryKey: false, keyCodes: [2], modifierKeyCodes: [61])
        store.publish(published)
        XCTAssertEqual(store.current, published)
        XCTAssertFalse(store.current.needsConsult(type: .keyDown, keyCode: 0))
        store.publish(.consultEverything)
        XCTAssertEqual(store.current, .consultEverything)
    }

    func testStoreHandsOutWholeSnapshotsWhileTheyAreReplaced() {
        let store = HotkeyTapRoutingStore()
        let first = HotkeyTapRouting(consultsEveryKey: false, keyCodes: Set(0..<64), modifierKeyCodes: [61])
        let second = HotkeyTapRouting(consultsEveryKey: true, keyCodes: [], modifierKeyCodes: Set(HotkeyTapRouting.shortcutModifierKeyCodes))
        store.publish(first)
        let mixed = Locked(0)

        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            for round in 0..<4000 {
                if worker == 0 {
                    store.publish(round.isMultiple(of: 2) ? second : first)
                } else {
                    let seen = store.current
                    if seen != first, seen != second {
                        mixed.update { $0 += 1 }
                    }
                }
            }
        }
        XCTAssertEqual(mixed.value, 0)
    }

    // MARK: - Proxy lease

    func testLeaseHandsOutTheProxyUntilItEnds() {
        let lease = HotkeyTapProxyLease(fakeTapProxy)
        var seen: [CGEventTapProxy?] = []
        lease.withProxy { seen.append($0) }
        lease.withProxy { seen.append($0) }
        lease.end()
        lease.withProxy { seen.append($0) }
        // Ending twice changes nothing.
        lease.end()
        lease.withProxy { seen.append($0) }
        XCTAssertEqual(seen, [fakeTapProxy, fakeTapProxy, nil, nil])

        var ranWithoutProxy = false
        HotkeyTapProxyLease(nil).withProxy { ranWithoutProxy = $0 == nil }
        XCTAssertTrue(ranWithoutProxy)
    }

    /// The tap callback ends the lease before it returns. A post that is already under way has
    /// to finish first, or the proxy would die in the middle of it.
    func testEndingTheLeaseWaitsForAPostInFlight() {
        let lease = HotkeyTapProxyLease(fakeTapProxy)
        let order = Locked<[String]>([])
        let postStarted = DispatchSemaphore(value: 0)
        let finishPost = DispatchSemaphore(value: 0)
        let leaseEnded = DispatchSemaphore(value: 0)

        Thread.detachNewThread {
            lease.withProxy { proxy in
                postStarted.signal()
                finishPost.wait()
                order.update { $0.append(proxy == nil ? "posted without proxy" : "posted") }
            }
        }
        postStarted.wait()
        Thread.detachNewThread {
            lease.end()
            order.update { $0.append("ended") }
            leaseEnded.signal()
        }

        XCTAssertEqual(leaseEnded.wait(timeout: .now() + 0.05), .timedOut, "end() must still be waiting for the post")
        finishPost.signal()
        XCTAssertEqual(leaseEnded.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(order.value, ["posted", "ended"])
    }

    @MainActor
    func testSpaceReplayIsPostedWithTheProxyOnlyWhileItsLeaseIsLive() throws {
        let proxy = try XCTUnwrap(fakeTapProxy)
        let spaceTap = HoldToMuteSpaceTap()
        spaceTap.contextProvider = { HoldToMuteSpaceTap.Context(pid: 100, leftClicks: 0, rightClicks: 0, otherClicks: 0) }
        var postedWith: [CGEventTapProxy?] = []
        spaceTap.postEvent = { usedProxy, _ in postedWith.append(usedProxy) }
        let down = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true))
        down.timestamp = 1_000_000_000

        spaceTap.begin(down)
        spaceTap.finish(at: 1_100_000_000, lease: HotkeyTapProxyLease(proxy), allowed: true)
        XCTAssertEqual(postedWith, [proxy, proxy], "Space down and up go out through the live proxy")

        // The tap callback returned before the handler got to the replay.
        postedWith = []
        let ended = HotkeyTapProxyLease(proxy)
        ended.end()
        spaceTap.begin(down)
        spaceTap.finish(at: 1_100_000_000, lease: ended, allowed: true)
        XCTAssertTrue(postedWith.allSatisfy { $0 == nil }, "A proxy whose callback has returned must never reach the post")

        // The event was passed on unasked and never had a lease.
        postedWith = []
        spaceTap.begin(down)
        spaceTap.finish(at: 1_100_000_000, lease: nil, allowed: true)
        XCTAssertTrue(postedWith.allSatisfy { $0 == nil })
    }

    func testLeaseHasEndedOnlyOnceItGaveUpAProxy() {
        let lease = HotkeyTapProxyLease(fakeTapProxy)
        XCTAssertFalse(lease.hasEnded)
        lease.withProxy { _ in }
        XCTAssertFalse(lease.hasEnded, "Using the proxy does not end the lease")
        lease.end()
        XCTAssertTrue(lease.hasEnded)
        lease.end()
        lease.withProxy { _ in }
        XCTAssertTrue(lease.hasEnded, "It never turns false again")

        // An event that was never inside a tap callback had no proxy to give up.
        let withoutProxy = HotkeyTapProxyLease(nil)
        XCTAssertFalse(withoutProxy.hasEnded)
        withoutProxy.end()
        XCTAssertFalse(withoutProxy.hasEnded)
    }

    /// The post hook is always handed the pair. Where it goes is decided by the proxy and the
    /// mark: with a proxy downstream of the tap, with the mark into the session, otherwise nowhere.
    @MainActor
    func testSpaceReachesTheSessionLateOnlyAsOurOwnEventAfterItsLeaseEnded() throws {
        let proxy = try XCTUnwrap(fakeTapProxy)
        let ended = HotkeyTapProxyLease(proxy)
        ended.end()
        let neverHadAProxy = HotkeyTapProxyLease(nil)
        neverHadAProxy.end()
        let throughTheProxy = [
            SpacePost(type: .keyDown, usedProxy: true, isMarked: false),
            SpacePost(type: .keyUp, usedProxy: true, isMarked: false),
        ]
        let throughTheSession = [
            SpacePost(type: .keyDown, usedProxy: false, isMarked: true),
            SpacePost(type: .keyUp, usedProxy: false, isMarked: true),
        ]
        // No proxy and no mark: the default post does nothing with these.
        let nowhere = [
            SpacePost(type: .keyDown, usedProxy: false, isMarked: false),
            SpacePost(type: .keyUp, usedProxy: false, isMarked: false),
        ]

        XCTAssertEqual(
            try self.spacePosts(lease: ended, canArriveLate: true),
            throughTheSession,
            "The release of Space, handled after its callback returned, still types the Space"
        )
        XCTAssertEqual(
            try self.spacePosts(lease: ended, canArriveLate: false),
            nowhere,
            "Before a letter the Space must not come late: the letter has gone on already"
        )
        XCTAssertEqual(
            try self.spacePosts(lease: HotkeyTapProxyLease(proxy), canArriveLate: true),
            throughTheProxy,
            "A live proxy stays the way out, in order and unmarked"
        )
        XCTAssertEqual(try self.spacePosts(lease: nil, canArriveLate: true), nowhere, "An event without a lease was passed on unasked")
        XCTAssertEqual(
            try self.spacePosts(lease: neverHadAProxy, canArriveLate: true),
            nowhere,
            "A lease that never had a proxy has not ended a callback"
        )
        XCTAssertEqual(try self.spacePosts(lease: ended, allowed: false, canArriveLate: true), [], "Coming late does not make a Space typed that was not a quick tap")
    }

    /// Begins a quick Space tap and finishes it twice as described. What the post hook was
    /// handed, in order.
    @MainActor
    private func spacePosts(lease: HotkeyTapProxyLease?, allowed: Bool = true, canArriveLate: Bool) throws -> [SpacePost] {
        let spaceTap = HoldToMuteSpaceTap()
        spaceTap.contextProvider = { HoldToMuteSpaceTap.Context(pid: 100, leftClicks: 0, rightClicks: 0, otherClicks: 0) }
        var posts: [SpacePost] = []
        spaceTap.postEvent = { usedProxy, event in
            XCTAssertEqual(event.getIntegerValueField(.keyboardEventKeycode), 49)
            XCTAssertEqual(event.timestamp, 1_100_000_000)
            posts.append(SpacePost(
                type: event.type,
                usedProxy: usedProxy != nil,
                isMarked: event.getIntegerValueField(.eventSourceUserData) == TypingService.synthesizedEventUserData
            ))
        }
        let down = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true))
        down.timestamp = 1_000_000_000

        spaceTap.begin(down)
        spaceTap.finish(at: 1_100_000_000, lease: lease, allowed: allowed, canArriveLate: canArriveLate)
        // The tap is spent. A second release has nothing left to post.
        spaceTap.finish(at: 1_100_000_000, lease: lease, allowed: allowed, canArriveLate: canArriveLate)
        XCTAssertFalse(GlobalHotkeyManager.isSynthesizedTypingEvent(down), "The event the tap was given stays as it came")
        return posts
    }

    @MainActor
    private func routing(primary: [HotkeyShortcut]) -> HotkeyTapRouting {
        HotkeyTapRouting(HotkeyTapRoutingInputs(primaryShortcuts: primary))
    }

    @MainActor
    private func trackingState(pressed: Set<UInt16>, active: HotkeyShortcut?, isModeKeyPressed: Bool) -> ModifierOnlyShortcutTrackingState {
        ModifierOnlyShortcutTrackingState(
            pressedModifierKeyCodes: pressed,
            activeModifierOnlyType: active == nil ? nil : .transcription,
            activeModifierOnlyShortcut: active,
            otherKeyPressedDuringModifier: false,
            isModeKeyPressed: isModeKeyPressed
        )
    }
}

/// The bounded wait of the tap thread for the main thread, and the breaker that follows a
/// wait that ran out. Every delivery here comes from one thread, as it does from the tap thread.
final class HotkeyTapConsultGateTests: XCTestCase {
    typealias Outcome = HotkeyTapConsultGate.Outcome

    func testProductionBudgetStaysFarBelowTheTapTimeout() {
        // macOS turns a tap off when it holds an event for about a second.
        XCTAssertGreaterThan(HotkeyTapConsultGate.consultBudget, 0)
        XCTAssertLessThanOrEqual(HotkeyTapConsultGate.consultBudget, 0.5)
    }

    func testOnlyAnAnsweredSwallowKeepsTheEventFromTheSystem() {
        XCTAssertTrue(Outcome.answered(swallow: true).swallowsEvent)
        for outcome in [Outcome.answered(swallow: false), .notConsulted, .timedOut, .stalled] {
            XCTAssertFalse(outcome.swallowsEvent, "\(outcome)")
        }
    }

    func testAnswerInTimeDecidesTheEvent() {
        let main = ScriptedMainThread()
        let rig = GateRig(budget: 30) { main.enqueue($0) }

        XCTAssertEqual(rig.deliver(1, needsConsult: true, wantsSwallow: true), .answered(swallow: true))
        XCTAssertEqual(rig.deliver(2, needsConsult: true, wantsSwallow: false), .answered(swallow: false))

        XCTAssertEqual(rig.handled.value, [1, 2])
        XCTAssertEqual(rig.forfeited.value, [], "A swallow that was honoured is not forfeited")
        XCTAssertEqual(rig.stalls.value, [])
        XCTAssertFalse(rig.gate.isStalled)
        XCTAssertEqual(rig.gate.undrainedDeliveryCount, 0)
    }

    func testEventThatNeedsNoAnswerNeverWaitsForTheMainThread() {
        let main = ScriptedMainThread()
        // A delivery that waited would take ten seconds and come back as timed out.
        let rig = GateRig(budget: 10) { main.enqueue($0) }
        main.stall()

        for id in 1...3 {
            XCTAssertEqual(rig.deliver(id, needsConsult: false, wantsSwallow: id == 2), .notConsulted)
        }
        XCTAssertEqual(rig.handled.value, [], "The handler runs afterwards, when the main thread gets to it")
        XCTAssertFalse(rig.gate.isStalled, "Nothing waited, so nothing ran out of time")
        XCTAssertEqual(rig.gate.undrainedDeliveryCount, 3)

        main.catchUp()
        XCTAssertEqual(rig.handled.value, [1, 2, 3])
        XCTAssertEqual(rig.forfeited.value, [2], "The event had been passed on when its handler asked to swallow it")
        XCTAssertEqual(rig.gate.undrainedDeliveryCount, 0)
        XCTAssertEqual(rig.stalls.value, [])
    }

    func testConsultWithoutAnAnswerPassesTheEventOnAfterOneBudget() {
        let budget = 0.05
        let main = ScriptedMainThread()
        let rig = GateRig(budget: budget) { main.enqueue($0) }
        main.stall()

        let started = DispatchTime.now().uptimeNanoseconds
        let outcome = rig.deliver(1, needsConsult: true, wantsSwallow: true, type: .flagsChanged)
        let waited = Self.seconds(since: started)

        XCTAssertEqual(outcome, .timedOut)
        XCTAssertFalse(outcome.swallowsEvent)
        XCTAssertGreaterThanOrEqual(waited, budget * 0.9, "The main thread gets the whole budget to answer")
        XCTAssertLessThan(waited, budget + 5, "The wait ends with the budget")
        XCTAssertTrue(rig.gate.isStalled)
        XCTAssertEqual(rig.stalls.value, [.began(eventType: .flagsChanged, budget: budget)])
        XCTAssertEqual(rig.handled.value, [])

        main.catchUp()
        XCTAssertEqual(rig.handled.value, [1], "A timed-out event still reaches its handler")
        XCTAssertEqual(rig.forfeited.value, [1], "Its answer came too late to count")
        XCTAssertFalse(rig.gate.isStalled)
        XCTAssertEqual(rig.gate.undrainedDeliveryCount, 0)
        let stalls = rig.stalls.value
        guard stalls.count == 2, case let .ended(duration, passedThrough) = stalls[1] else {
            return XCTFail("Expected one stall that began and ended, got \(stalls)")
        }
        XCTAssertEqual(passedThrough, 1)
        XCTAssertGreaterThanOrEqual(duration, budget * 0.9)
    }

    func testOpenBreakerPassesEverythingOnWithoutWaitingUntilTheMainThreadHasCaughtUp() {
        let budget = 0.05
        let main = ScriptedMainThread()
        let rig = GateRig(budget: budget) { main.enqueue($0) }
        main.stall()
        XCTAssertEqual(rig.deliver(1, needsConsult: true, wantsSwallow: true), .timedOut)

        // 200 more keys that need an answer. Waiting for each would take ten seconds.
        let started = DispatchTime.now().uptimeNanoseconds
        let whileOpen = (2...201).map { rig.deliver($0, needsConsult: true, wantsSwallow: $0.isMultiple(of: 2), type: .keyUp) }
        XCTAssertLessThan(Self.seconds(since: started), budget * 200 / 4, "A stalled main thread costs one budget in total")
        XCTAssertEqual(whileOpen, Array(repeating: Outcome.stalled, count: 200))
        XCTAssertEqual(rig.stalls.value, [.began(eventType: .keyDown, budget: budget)], "Only the first event ran out of time")
        XCTAssertEqual(rig.handled.value, [])
        XCTAssertEqual(rig.gate.undrainedDeliveryCount, 201)

        // One handled event is not a main thread that has caught up.
        main.handleNext()
        XCTAssertEqual(rig.handled.value, [1])
        XCTAssertTrue(rig.gate.isStalled)
        XCTAssertEqual(rig.deliver(202, needsConsult: true, wantsSwallow: true), .stalled)

        main.catchUp()
        XCTAssertFalse(rig.gate.isStalled)
        XCTAssertEqual(rig.gate.undrainedDeliveryCount, 0)
        XCTAssertEqual(rig.handled.value, Array(1...202))
        XCTAssertEqual(rig.forfeited.value, [1] + Array(stride(from: 2, through: 200, by: 2)) + [202])
        let stalls = rig.stalls.value
        guard stalls.count == 2, case let .ended(_, passedThrough) = stalls[1] else {
            return XCTFail("Expected one stall that began and ended, got \(stalls)")
        }
        XCTAssertEqual(passedThrough, 202)

        // Consulting resumes.
        XCTAssertEqual(rig.deliver(203, needsConsult: true, wantsSwallow: true), .answered(swallow: true))
        XCTAssertEqual(rig.deliver(204, needsConsult: true, wantsSwallow: false), .answered(swallow: false))
        XCTAssertEqual(rig.forfeited.value.last, 202)
        XCTAssertEqual(rig.stalls.value.count, 2)
    }

    func testEveryEventIsHandledExactlyOnceInArrivalOrderWhateverItsRoute() {
        let main = ScriptedMainThread()
        let rig = GateRig(budget: 0.05) { main.enqueue($0) }

        XCTAssertEqual(rig.deliver(1, needsConsult: true, wantsSwallow: true), .answered(swallow: true))
        XCTAssertEqual(rig.deliver(2, needsConsult: false, wantsSwallow: true), .notConsulted)
        main.stall()
        XCTAssertEqual(rig.deliver(3, needsConsult: false, wantsSwallow: false), .notConsulted)
        XCTAssertEqual(rig.deliver(4, needsConsult: true, wantsSwallow: true), .timedOut)
        XCTAssertEqual(rig.deliver(5, needsConsult: false, wantsSwallow: true), .notConsulted, "An open breaker changes nothing for an event that needs no answer")
        XCTAssertEqual(rig.deliver(6, needsConsult: true, wantsSwallow: false), .stalled)
        XCTAssertEqual(rig.handled.value, [1, 2], "Nothing overtakes the stalled main thread")

        main.catchUp()
        XCTAssertEqual(rig.deliver(7, needsConsult: true, wantsSwallow: false), .answered(swallow: false))
        XCTAssertEqual(rig.deliver(8, needsConsult: false, wantsSwallow: false), .notConsulted)

        XCTAssertEqual(rig.handled.value, Array(1...8))
        XCTAssertEqual(rig.forfeited.value, [2, 4, 5], "The swallows that could not be honoured, and only those")
        XCTAssertEqual(
            rig.trail.value,
            ["handled 1", "handled 2", "forfeited 2", "handled 3", "handled 4", "forfeited 4", "handled 5", "forfeited 5", "handled 6", "handled 7", "handled 8"],
            "A forfeited swallow is reported before the next event is handled"
        )
        XCTAssertEqual(rig.gate.undrainedDeliveryCount, 0)
        XCTAssertEqual(Self.uncheckedCounts(in: rig.stalls.value), [2], "Events 4 and 6 needed an answer and got none; event 5 needed none")
    }

    /// While the breaker is open an event that needs no answer is passed on as always. Only the
    /// ones that needed an answer are stalled, and only those are counted when the breaker closes.
    func testOpenBreakerStallsAndCountsOnlyTheEventsThatNeededAnAnswer() {
        let budget = 0.05
        let main = ScriptedMainThread()
        let rig = GateRig(budget: budget) { main.enqueue($0) }
        main.stall()
        XCTAssertEqual(rig.deliver(1, needsConsult: true, wantsSwallow: true, type: .keyUp), .timedOut)

        // Typing goes on: nine ordinary keys, and three that needed an answer.
        let needingAnAnswer: Set<Int> = [4, 8, 12]
        for id in 2...13 {
            let needsConsult = needingAnAnswer.contains(id)
            XCTAssertEqual(
                rig.deliver(id, needsConsult: needsConsult, wantsSwallow: true),
                needsConsult ? .stalled : .notConsulted,
                "event \(id)"
            )
        }
        XCTAssertTrue(rig.gate.isStalled)
        XCTAssertEqual(rig.gate.undrainedDeliveryCount, 13, "Ordinary keys keep the breaker open until they are handled too")
        XCTAssertEqual(rig.stalls.value, [.began(eventType: .keyUp, budget: budget)])

        main.catchUp()
        XCTAssertFalse(rig.gate.isStalled)
        XCTAssertEqual(rig.handled.value, Array(1...13))
        XCTAssertEqual(rig.forfeited.value, Array(1...13), "Stalled or not consulted, none of them could still be swallowed")
        XCTAssertEqual(
            Self.uncheckedCounts(in: rig.stalls.value),
            [4],
            "The key that timed out and the three behind it that needed an answer. The nine ordinary keys are not counted"
        )

        // A second stall that only ordinary typing follows.
        main.stall()
        XCTAssertEqual(rig.deliver(14, needsConsult: false, wantsSwallow: false), .notConsulted)
        XCTAssertFalse(rig.gate.isStalled, "Nothing has waited yet")
        XCTAssertEqual(rig.deliver(15, needsConsult: true, wantsSwallow: false, type: .flagsChanged), .timedOut)
        for id in 16...20 {
            XCTAssertEqual(rig.deliver(id, needsConsult: false, wantsSwallow: false), .notConsulted, "event \(id)")
        }
        main.catchUp()

        let stalls = rig.stalls.value
        XCTAssertEqual(stalls.count, 4)
        XCTAssertEqual(stalls.dropFirst(2).first, .began(eventType: .flagsChanged, budget: budget))
        XCTAssertEqual(Self.uncheckedCounts(in: stalls), [4, 1], "Each stall is counted on its own, and the event that timed out is always part of it")
        XCTAssertEqual(rig.handled.value, Array(1...20))
    }

    /// Both reports are made with the gate's lock held. However closely the late answer follows
    /// the timeout, the main thread cannot report the end of a stall while the tap thread is
    /// still reporting its beginning.
    func testStallEndIsNeverReportedBeforeItsBeginning() {
        let otherThread = DispatchQueue(label: "HotkeyTapConsultGateTests.main")
        let order = Locked<[String]>([])
        let beginIsBeingReported = DispatchSemaphore(value: 0)
        let finishReportingTheBegin = DispatchSemaphore(value: 0)
        let handlerMayFinish = DispatchSemaphore(value: 0)
        let endReported = DispatchSemaphore(value: 0)
        let delivered = DispatchSemaphore(value: 0)
        let outcome = Locked<Outcome?>(nil)
        let gate = HotkeyTapConsultGate(
            budget: 0.02,
            enqueue: { otherThread.async(execute: $0) },
            // Runs with the gate's lock held, so it must not ask the gate anything.
            onStall: { event in
                switch event {
                case .began:
                    order.update { $0.append("began") }
                    beginIsBeingReported.signal()
                    finishReportingTheBegin.wait()
                case .ended:
                    order.update { $0.append("ended") }
                    endReported.signal()
                }
            }
        )

        // The tap thread. Its consult runs out of time while the handler is still busy.
        Thread.detachNewThread {
            let result = gate.deliver(needsConsult: true, eventType: .keyDown, handler: {
                handlerMayFinish.wait()
                return true
            })
            outcome.update { $0 = result }
            delivered.signal()
        }
        guard beginIsBeingReported.wait(timeout: .now() + 10) == .success else {
            handlerMayFinish.signal()
            return XCTFail("The consult never ran out of time")
        }

        // The handler finishes right behind the timeout and wants to close the breaker.
        handlerMayFinish.signal()
        XCTAssertEqual(endReported.wait(timeout: .now() + 0.05), .timedOut, "The end has to wait until the beginning has been reported")
        XCTAssertEqual(order.value, ["began"])

        finishReportingTheBegin.signal()
        XCTAssertEqual(endReported.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(delivered.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(order.value, ["began", "ended"])
        XCTAssertEqual(outcome.value, .timedOut)
        XCTAssertFalse(gate.isStalled)
        XCTAssertEqual(gate.undrainedDeliveryCount, 0)
    }

    func testAnswerFromAnotherThreadReachesTheWaitingTapThread() {
        let otherThread = DispatchQueue(label: "HotkeyTapConsultGateTests.main")
        let rig = GateRig(budget: 30) { otherThread.async(execute: $0) }

        for id in 0..<300 {
            let needsConsult = !id.isMultiple(of: 3)
            let wantsSwallow = id.isMultiple(of: 2)
            let expected: Outcome = needsConsult ? .answered(swallow: wantsSwallow) : .notConsulted
            XCTAssertEqual(rig.deliver(id, needsConsult: needsConsult, wantsSwallow: wantsSwallow), expected)
        }
        otherThread.sync {}

        XCTAssertEqual(rig.handled.value, Array(0..<300))
        XCTAssertEqual(rig.forfeited.value, (0..<300).filter { $0.isMultiple(of: 6) })
        XCTAssertEqual(rig.stalls.value, [])
        XCTAssertEqual(rig.gate.undrainedDeliveryCount, 0)
    }

    /// The handler may start just as the tap thread gives up. It is not interrupted, but from
    /// then on it gets no proxy and its wish to swallow the event no longer counts.
    func testHandlerThatOutlivesItsConsultGetsNoProxyAndForfeitsItsSwallow() {
        let otherThread = DispatchQueue(label: "HotkeyTapConsultGateTests.main")
        let rig = GateRig(budget: 0.02) { otherThread.async(execute: $0) }
        let lease = HotkeyTapProxyLease(fakeTapProxy)
        let tapThreadReturned = DispatchSemaphore(value: 0)
        let seenByHandler = Locked<[CGEventTapProxy?]>([])
        let forfeited = rig.forfeited

        // As the tap callback does: consult, then end the lease before returning.
        let outcome = rig.gate.deliver(
            needsConsult: true,
            eventType: .keyUp,
            handler: {
                tapThreadReturned.wait()
                lease.withProxy { proxy in seenByHandler.update { $0.append(proxy) } }
                return true
            },
            swallowForfeited: { forfeited.update { $0.append(1) } }
        )
        lease.end()
        XCTAssertEqual(outcome, .timedOut)
        XCTAssertTrue(rig.gate.isStalled)

        tapThreadReturned.signal()
        otherThread.sync {}
        XCTAssertEqual(seenByHandler.value, [nil])
        XCTAssertEqual(rig.forfeited.value, [1])
        XCTAssertFalse(rig.gate.isStalled, "The breaker closes when the late handler has finished")
        XCTAssertEqual(rig.stalls.value.count, 2)
    }

    /// Answers that land on both sides of the budget. Which consult runs out of time differs
    /// from run to run; what has to hold for every one of them does not.
    func testRacingAnswersAndTimeoutsNeverLoseDuplicateOrReorderAnEvent() {
        let otherThread = DispatchQueue(label: "HotkeyTapConsultGateTests.main")
        let rig = GateRig(budget: 0.0005) { otherThread.async(execute: $0) }
        let handled = rig.handled
        let forfeited = rig.forfeited
        var generator = SeededGenerator(seed: 0x5eed)
        let total = 1500
        var plans: [(needsConsult: Bool, wantsSwallow: Bool)] = []
        var outcomes: [Outcome] = []

        for id in 0..<total {
            let handlerNanoseconds = UInt64.random(in: 100_000...900_000, using: &generator)
            let wantsSwallow = Bool.random(using: &generator)
            let needsConsult = Int.random(in: 0..<4, using: &generator) != 0
            plans.append((needsConsult, wantsSwallow))
            // Mostly let the other thread catch up first, so each consult races its own handler.
            if Int.random(in: 0..<10, using: &generator) < 8 {
                otherThread.sync {}
            }
            outcomes.append(rig.gate.deliver(
                needsConsult: needsConsult,
                eventType: .keyDown,
                handler: {
                    // Busy, not asleep, so the answer lands close to the budget on either side.
                    let until = DispatchTime.now().uptimeNanoseconds + handlerNanoseconds
                    while DispatchTime.now().uptimeNanoseconds < until {}
                    handled.update { $0.append(id) }
                    return wantsSwallow
                },
                swallowForfeited: { forfeited.update { $0.append(id) } }
            ))
        }
        otherThread.sync {}

        XCTAssertEqual(rig.handled.value, Array(0..<total), "Every event is handled exactly once, in arrival order")
        XCTAssertFalse(rig.gate.isStalled)
        XCTAssertEqual(rig.gate.undrainedDeliveryCount, 0)

        let forfeitedIDs = Set(rig.forfeited.value)
        XCTAssertEqual(forfeitedIDs.count, rig.forfeited.value.count, "No swallow is forfeited twice")
        var broken: [String] = []
        for (id, outcome) in outcomes.enumerated() {
            let plan = plans[id]
            let wasForfeited = forfeitedIDs.contains(id)
            switch outcome {
            case let .answered(swallow):
                if !plan.needsConsult || swallow != plan.wantsSwallow || wasForfeited {
                    broken.append("\(id): \(outcome)")
                }
            case .timedOut:
                if !plan.needsConsult || wasForfeited != plan.wantsSwallow {
                    broken.append("\(id): \(outcome)")
                }
            case .notConsulted:
                if plan.needsConsult || wasForfeited != plan.wantsSwallow {
                    broken.append("\(id): \(outcome)")
                }
            case .stalled:
                // Only an event that needed an answer is reported as stalled.
                if !plan.needsConsult || wasForfeited != plan.wantsSwallow {
                    broken.append("\(id): \(outcome)")
                }
            }
        }
        XCTAssertEqual(broken, [], "An answer is either honoured or forfeited, never both and never neither")

        var began = 0
        var ended = 0
        var passedThroughTotal = 0
        var outOfOrder: [Int] = []
        for (index, stall) in rig.stalls.value.enumerated() {
            switch stall {
            case .began:
                began += 1
                if !index.isMultiple(of: 2) {
                    outOfOrder.append(index)
                }
            case let .ended(_, passedThrough):
                ended += 1
                passedThroughTotal += passedThrough
                // Every stall holds at least the event that timed out.
                if index.isMultiple(of: 2) || passedThrough < 1 {
                    outOfOrder.append(index)
                }
            }
        }
        let timedOut = outcomes.filter { $0 == .timedOut }.count
        let stalled = outcomes.filter { $0 == .stalled }.count
        XCTAssertEqual(began, timedOut, "Each wait that ran out opened the breaker once")
        XCTAssertEqual(ended, timedOut, "…and each time the breaker closed again")
        XCTAssertEqual(outOfOrder, [], "A stall is reported as begun, then as ended, before the next one begins")
        XCTAssertEqual(passedThroughTotal, timedOut + stalled, "Only the events that needed an answer are counted")
    }

    func testDefaultGateHandsEventsToTheMainThread() {
        let gate = HotkeyTapConsultGate()
        let handled = self.expectation(description: "The handler ran")

        // This test is the main thread's current work, so the handler cannot run before `deliver` returns.
        let outcome = gate.deliver(needsConsult: false, eventType: .keyDown, handler: {
            XCTAssertTrue(Thread.isMainThread)
            handled.fulfill()
            return false
        })
        XCTAssertEqual(outcome, .notConsulted)
        XCTAssertEqual(gate.undrainedDeliveryCount, 1)

        self.wait(for: [handled], timeout: 10)
        XCTAssertEqual(gate.undrainedDeliveryCount, 0)
    }

    private static func seconds(since start: UInt64) -> TimeInterval {
        TimeInterval(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
    }

    /// What each finished stall reported as gone on without an answer.
    private static func uncheckedCounts(in stalls: [HotkeyTapConsultGate.StallEvent]) -> [Int] {
        stalls.compactMap { stall in
            if case let .ended(_, unchecked) = stall {
                return unchecked
            }
            return nil
        }
    }
}

/// One event handed to the Space replay's post hook.
private struct SpacePost: Equatable {
    let type: CGEventType
    let usedProxy: Bool
    /// Marked as our own typing, which is what lets an event without a proxy into the session.
    let isMarked: Bool
}

/// A gate with a record of what its handlers did.
private struct GateRig {
    let gate: HotkeyTapConsultGate
    /// Event ids in the order their handlers ran.
    let handled = Locked<[Int]>([])
    /// Events whose handler asked for a swallow that could no longer be honoured.
    let forfeited = Locked<[Int]>([])
    /// Both of the above in the order they happened.
    let trail = Locked<[String]>([])
    let stalls = Locked<[HotkeyTapConsultGate.StallEvent]>([])

    init(budget: TimeInterval, enqueue: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void) {
        let stalls = self.stalls
        self.gate = HotkeyTapConsultGate(budget: budget, enqueue: enqueue, onStall: { event in stalls.update { $0.append(event) } })
    }

    /// Delivers event `id` as the tap thread would. Its handler asks for a swallow when `wantsSwallow`.
    func deliver(_ id: Int, needsConsult: Bool, wantsSwallow: Bool, type: CGEventType = .keyDown) -> HotkeyTapConsultGate.Outcome {
        let handled = self.handled
        let forfeited = self.forfeited
        let trail = self.trail
        return self.gate.deliver(
            needsConsult: needsConsult,
            eventType: type,
            handler: {
                handled.update { $0.append(id) }
                trail.update { $0.append("handled \(id)") }
                return wantsSwallow
            },
            swallowForfeited: {
                forfeited.update { $0.append(id) }
                trail.update { $0.append("forfeited \(id)") }
            }
        )
    }
}

/// Stands in for the main thread. While it is healthy a block has run by the time `enqueue`
/// returns, as on a main thread that answers at once. While it is stalled the blocks wait.
private final class ScriptedMainThread: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [@Sendable () -> Void] = []
    private var isStalled = false

    func enqueue(_ block: @escaping @Sendable () -> Void) {
        self.lock.lock()
        if self.isStalled {
            self.waiting.append(block)
            self.lock.unlock()
            return
        }
        self.lock.unlock()
        block()
    }

    func stall() {
        self.lock.lock()
        self.isStalled = true
        self.lock.unlock()
    }

    /// Runs the oldest waiting block and stays stalled.
    func handleNext() {
        self.lock.lock()
        let block = self.waiting.isEmpty ? nil : self.waiting.removeFirst()
        self.lock.unlock()
        block?()
    }

    /// Runs everything that waits, in order, and answers at once from then on.
    func catchUp() {
        while true {
            self.lock.lock()
            guard !self.waiting.isEmpty else {
                self.isStalled = false
                self.lock.unlock()
                return
            }
            let block = self.waiting.removeFirst()
            self.lock.unlock()
            block()
        }
    }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        self.stored = value
    }

    var value: Value {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.stored
    }

    func update(_ change: (inout Value) -> Void) {
        self.lock.lock()
        change(&self.stored)
        self.lock.unlock()
    }
}

/// SplitMix64, so the choices are the same on every run.
private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        self.state &+= 0x9e3779b97f4a7c15
        var value = self.state
        value = (value ^ (value >> 30)) &* 0xbf58476d1ce4e5b9
        value = (value ^ (value >> 27)) &* 0x94d049bb133111eb
        return value ^ (value >> 31)
    }
}
