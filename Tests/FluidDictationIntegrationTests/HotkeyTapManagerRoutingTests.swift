import AppKit
@testable import Roger_That_Debug
import XCTest

/// The tap thread's snapshot against the real handler. The rule: an event the snapshot passes
/// on unasked is one `handleKeyEvent` returns unchanged, without posting through the tap proxy.
final class HotkeyTapManagerRoutingTests: XCTestCase {
    /// Never used as a proxy: the tests only look at where it is handed to.
    private static let tapProxy = OpaquePointer(bitPattern: 0x1234)
    private static let keyboardTypes: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]
    /// Every key code a keyboard sends, and a few beyond.
    private static let allKeyCodes: [UInt16] = Array(0...131) + [145, 160, 179, 255]
    /// Every combination of fn, Command, Option, Control and Shift.
    private static let modifierCombinations: [CGEventFlags] = (0..<32).map { bits in
        let masks: [CGEventFlags] = [.maskSecondaryFn, .maskCommand, .maskAlternate, .maskControl, .maskShift]
        return masks.enumerated().reduce(into: CGEventFlags()) { flags, entry in
            if bits & (1 << entry.offset) != 0 {
                flags.insert(entry.element)
            }
        }
    }

    private static let modifierFamilies: [(flag: NSEvent.ModifierFlags, leftKey: UInt16)] = [
        (.function, 63), (.command, 55), (.option, 58), (.control, 59), (.shift, 56),
    ]
    /// The handler reads these live, so every test puts back what it found.
    private static let settingsKeys = [
        "CancelRecordingHotkeyShortcut",
        "PasteLastTranscriptionHotkeyShortcut",
        "PasteLastTranscriptionShortcutEnabled",
        "HoldSpaceToMute",
    ]

    private var settingsBeforeTest: [String: Any] = [:]

    override func setUp() {
        super.setUp()
        for key in Self.settingsKeys {
            self.settingsBeforeTest[key] = UserDefaults.standard.object(forKey: key)
        }
    }

    override func tearDown() {
        for key in Self.settingsKeys {
            if let value = self.settingsBeforeTest[key] {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        self.settingsBeforeTest = [:]
        super.tearDown()
    }

    // MARK: - Conservative routing

    @MainActor
    func testIdleManagerNeverSwallowsAnEventPassedOnUnasked() throws {
        try self.assertNothingPassedOnUnaskedIsSwallowed(in: Scenario(name: "idle, hold-to-mute on", holdSpaceToMute: true))
    }

    @MainActor
    func testDictationWithHoldToMuteNeverSwallowsAnEventPassedOnUnasked() throws {
        try self.assertNothingPassedOnUnaskedIsSwallowed(in: Scenario(
            name: "dictating, hold-to-mute on",
            mode: .hold,
            isRecording: true,
            holdSpaceToMute: true,
            cancelResult: .cancelled,
            settingsOffset: 1
        ))
    }

    @MainActor
    func testDictationWithoutHoldToMuteNeverSwallowsAnEventPassedOnUnasked() throws {
        try self.assertNothingPassedOnUnaskedIsSwallowed(in: Scenario(
            name: "dictating, hold-to-mute off",
            isRecording: true,
            cancelResult: .dismissedOverlay,
            settingsOffset: 2
        ))
    }

    @MainActor
    func testRecordingInAnotherModeNeverSwallowsAnEventPassedOnUnasked() throws {
        try self.assertNothingPassedOnUnaskedIsSwallowed(in: Scenario(
            name: "recording in another mode, hold-to-mute on",
            mode: .automatic,
            isRecording: true,
            holdSpaceToMute: true,
            isDictationMode: false,
            cancelResult: .cancelled
        ))
    }

    /// Seeded sessions of keys mixed with everything that changes what the handler swallows:
    /// dictations starting and stopping, settings, shortcut edits, activation modes, capture.
    @MainActor
    func testRandomSessionsNeverSwallowAnEventPassedOnUnasked() async throws {
        let asr = ASRService()
        defer { asr.isRunning = false }
        let configurations = Self.configurations
        let profiles = Self.settingsProfiles
        let modes: [HotkeyActivationMode] = [.toggle, .hold, .automatic]
        let cancelResults: [GlobalHotkeyManager.CancelHandlingResult] = [.unhandled, .cancelled, .dismissedOverlay]
        let keyboardShortcuts = (configurations.flatMap(\.shortcuts) + profiles.flatMap(\.boundShortcuts)).filter { !$0.isMouseShortcut }
        // Keys and modifier sets that mean something to some configuration, Space above all.
        let likelyKeys = keyboardShortcuts.map(\.keyCode) + HotkeyTapRouting.shortcutModifierKeyCodes + [0, 11, 36, 53, 49, 49, 49, 49]
        let likelyFlags = keyboardShortcuts.map { CGEventFlags(rawValue: UInt64(($0.expectedModifierFlags ?? $0.modifierFlags).rawValue)) }
            + Array(repeating: CGEventFlags(), count: 12)
        var tally = Tally()

        for seed in UInt64(1)...60 {
            var generator = SeededGenerator(seed: seed)
            func pick<Element>(_ elements: [Element]) -> Element {
                elements[Int.random(in: 0..<elements.count, using: &generator)]
            }
            func randomInput() -> KeyInput {
                let type = pick([CGEventType.keyDown, .keyDown, .keyUp, .keyUp, .flagsChanged])
                let keyCode: UInt16
                if type == .flagsChanged, Int.random(in: 0..<5, using: &generator) != 0 {
                    keyCode = pick(HotkeyTapRouting.shortcutModifierKeyCodes)
                } else if Bool.random(using: &generator) {
                    keyCode = pick(likelyKeys)
                } else {
                    keyCode = UInt16.random(in: 0...131, using: &generator)
                }
                return KeyInput(
                    type: type,
                    keyCode: keyCode,
                    flags: pick(likelyFlags),
                    isRepeat: type == .keyDown && Int.random(in: 0..<5, using: &generator) == 0,
                    text: keyCode == 11 ? "b" : nil
                )
            }

            self.apply(pick(profiles))
            SettingsStore.shared.holdSpaceToMute = Bool.random(using: &generator)
            let world = ManagerWorld()
            let manager = self.makeManager(asr: asr, world: world, primary: pick(configurations).shortcuts, mode: pick(modes))
            var recent: [String] = []

            for step in 0..<400 {
                let action: String
                switch Int.random(in: 0..<100, using: &generator) {
                case 0..<80:
                    let input = randomInput()
                    try self.play(input, on: manager, world: world, tally: &tally, context: "seed \(seed), step \(step), after [\(recent.joined(separator: "; "))]")
                    action = input.description
                case 80..<84:
                    asr.isRunning.toggle()
                    action = asr.isRunning ? "dictation starts" : "dictation stops"
                case 84..<87:
                    SettingsStore.shared.holdSpaceToMute.toggle()
                    action = "hold-to-mute \(SettingsStore.shared.holdSpaceToMute ? "on" : "off")"
                case 87..<89:
                    let configuration = pick(configurations)
                    manager.updatePrimaryShortcuts(configuration.shortcuts)
                    action = "shortcuts: \(configuration.name)"
                case 89..<91:
                    let mode = pick(modes)
                    manager.setHotkeyMode(mode)
                    action = "mode \(mode.rawValue)"
                case 91..<93:
                    // A shortcut is recorded in Settings. ContentView resets the tracking when that starts and when it ends.
                    world.isCapturingShortcut = true
                    manager.resetModifierOnlyShortcutTracking()
                    for _ in 0..<4 {
                        try self.play(randomInput(), on: manager, world: world, tally: &tally, context: "seed \(seed), step \(step), while a shortcut is recorded")
                    }
                    world.isCapturingShortcut = false
                    manager.resetModifierOnlyShortcutTracking()
                    action = "a shortcut was recorded"
                case 93:
                    world.isDictationMode.toggle()
                    action = world.isDictationMode ? "dictation mode" : "another mode"
                case 94:
                    world.cancelResult = pick(cancelResults)
                    action = "cancel is \(world.cancelResult)"
                case 95:
                    manager.reconcileHoldToMute(isPhysicallyDown: false)
                    action = "Space found released"
                case 96, 97:
                    // Shortcut settings reach the snapshot on the main thread's next turn.
                    let profile = pick(profiles)
                    self.apply(profile)
                    await self.mainThreadTurn()
                    action = "settings: \(profile.name)"
                default:
                    // Queued starts, stops and refreshes get their turn.
                    await self.mainThreadTurn()
                    action = "main thread turn"
                }
                recent.append(action)
                if recent.count > 8 {
                    recent.removeFirst()
                }
            }
            asr.isRunning = false
            await self.mainThreadTurn()
        }

        XCTAssertTrue(tally.violations.isEmpty, tally.report)
        XCTAssertGreaterThan(tally.swallowed, 0, "The sessions have to reach the handler's swallow paths")
        XCTAssertGreaterThan(tally.passedOnUnasked, 0)
    }

    /// The sweeps are only worth something if they notice. An outdated snapshot stands in for
    /// a swallow path that nobody added to the routing.
    @MainActor
    func testSweepReportsWhatTheHandlerTakesBehindAnOutdatedSnapshot() throws {
        self.useQuietSettings()
        SettingsStore.shared.holdSpaceToMute = true
        let asr = ASRService()
        defer { asr.isRunning = false }
        let world = ManagerWorld()
        let manager = self.makeManager(asr: asr, world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])])
        asr.isRunning = true
        let nothingConsulted = HotkeyTapRouting(consultsEveryKey: false, keyCodes: [], modifierKeyCodes: [])
        let held: CGEventFlags = [.maskControl, .maskCommand]
        var tally = Tally()

        // A shortcut press the snapshot does not announce.
        manager.keyTapRouting.publish(nothingConsulted)
        XCTAssertTrue(try self.play(KeyInput(type: .keyDown, keyCode: 2, flags: held), on: manager, world: world, tally: &tally, context: "outdated"))
        XCTAssertEqual(tally.violations.count, 1)
        XCTAssertEqual(tally.violations.last?.contains("swallowed"), true)

        // The handler has published the real snapshot again, so the release is consulted.
        XCTAssertTrue(try self.play(KeyInput(type: .keyUp, keyCode: 2, flags: held), on: manager, world: world, tally: &tally, context: "current"))
        XCTAssertTrue(try self.play(KeyInput(type: .keyDown, keyCode: 49, timestamp: 1_000_000_000, text: " "), on: manager, world: world, tally: &tally, context: "current"))
        XCTAssertEqual(tally.violations.count, 1)

        // A held Space typed out before the next letter, which goes through the tap proxy.
        manager.keyTapRouting.publish(nothingConsulted)
        XCTAssertFalse(try self.play(KeyInput(type: .keyDown, keyCode: 11, timestamp: 1_050_000_000, text: "b"), on: manager, world: world, tally: &tally, context: "outdated"))
        XCTAssertEqual(tally.violations.count, 2)
        XCTAssertEqual(tally.violations.last?.contains("tap proxy"), true)
        XCTAssertTrue(try self.play(KeyInput(type: .keyUp, keyCode: 49, timestamp: 1_100_000_000, text: " "), on: manager, world: world, tally: &tally, context: "current"))
        XCTAssertEqual(tally.violations.count, 2)
    }

    // MARK: - What the snapshot follows

    @MainActor
    func testSnapshotConsultsExactlyTheKeysOfTheLiveShortcuts() {
        self.useQuietSettings()
        SettingsStore.shared.holdSpaceToMute = true
        let asr = ASRService()
        defer { asr.isRunning = false }
        let manager = self.makeManager(asr: asr, world: ManagerWorld(), primary: [])
        XCTAssertNotEqual(manager.keyTapRouting.current, .consultEverything, "A new manager publishes real values at once")

        // Every configuration arrives as an edit of the one before.
        for configuration in Self.configurations {
            manager.updatePrimaryShortcuts(configuration.shortcuts)
            var expected = HotkeyTapRouting(
                consultsEveryKey: false,
                keyCodes: configuration.keyCodes.union([53]),
                modifierKeyCodes: configuration.modifierKeyCodes
            )
            XCTAssertEqual(manager.keyTapRouting.current, expected, configuration.name)

            // Hold-to-mute is on, so a running dictation makes Space a key that can be taken.
            asr.isRunning = true
            expected.keyCodes.insert(49)
            XCTAssertEqual(manager.keyTapRouting.current, expected, "\(configuration.name), dictating")
            asr.isRunning = false
        }
    }

    @MainActor
    func testSnapshotFollowsHoldToMuteSettingAndDictationState() async {
        self.useQuietSettings()
        let settings = SettingsStore.shared
        let asr = ASRService()
        defer { asr.isRunning = false }
        let manager = self.makeManager(asr: asr, world: ManagerWorld(), primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])])
        func consultsSpace() -> Bool {
            manager.keyTapRouting.current.needsConsult(type: .keyDown, keyCode: 49)
        }

        XCTAssertFalse(consultsSpace())
        settings.holdSpaceToMute = true
        XCTAssertFalse(consultsSpace(), "No dictation runs, so Space cannot mute anything")
        asr.isRunning = true
        XCTAssertTrue(consultsSpace(), "The first Space of a dictation must already be consulted")
        settings.holdSpaceToMute = false
        XCTAssertFalse(consultsSpace())
        settings.holdSpaceToMute = true
        XCTAssertTrue(consultsSpace())
        XCTAssertFalse(manager.keyTapRouting.current.consultsEveryKey)
        XCTAssertFalse(manager.keyTapRouting.current.needsConsult(type: .keyDown, keyCode: 0), "Letters stay ordinary while dictating")

        // An ending dictation is announced before its state is stored, so the snapshot follows
        // on the main thread's next turn.
        asr.isRunning = false
        await self.mainThreadTurn()
        XCTAssertFalse(consultsSpace())
    }

    @MainActor
    func testSnapshotFollowsCancelAndPasteLastSettingsOnTheNextMainThreadTurn() async {
        self.useQuietSettings()
        let settings = SettingsStore.shared
        let manager = self.makeManager(asr: ASRService(), world: ManagerWorld(), primary: [])
        XCTAssertEqual(manager.keyTapRouting.current.keyCodes, [53], "A bound paste-last shortcut is not consulted while the feature is off")

        settings.pasteLastTranscriptionShortcutEnabled = true
        await self.mainThreadTurn()
        XCTAssertEqual(manager.keyTapRouting.current.keyCodes, [9, 53])

        settings.pasteLastTranscriptionHotkeyShortcut = HotkeyShortcut(keyCode: 8, modifierFlags: [.control, .option])
        await self.mainThreadTurn()
        XCTAssertEqual(manager.keyTapRouting.current.keyCodes, [8, 53])

        settings.pasteLastTranscriptionShortcutEnabled = false
        await self.mainThreadTurn()
        XCTAssertEqual(manager.keyTapRouting.current.keyCodes, [53])

        settings.cancelRecordingHotkeyShortcut = nil
        await self.mainThreadTurn()
        XCTAssertEqual(manager.keyTapRouting.current.keyCodes, [])

        settings.cancelRecordingHotkeyShortcut = HotkeyShortcut(keyCode: 64, modifierFlags: [.control, .shift])
        await self.mainThreadTurn()
        XCTAssertEqual(manager.keyTapRouting.current.keyCodes, [64])
    }

    @MainActor
    func testSnapshotConsultsEveryKeyWhileAShortcutIsRecorded() throws {
        self.useQuietSettings()
        let world = ManagerWorld()
        let manager = self.makeManager(asr: ASRService(), world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])])
        XCTAssertFalse(manager.keyTapRouting.current.consultsEveryKey)

        // ContentView resets the tracking when recording a shortcut starts and when it ends.
        world.isCapturingShortcut = true
        manager.resetModifierOnlyShortcutTracking()
        for type in Self.keyboardTypes {
            for keyCode in Self.allKeyCodes {
                XCTAssertTrue(manager.keyTapRouting.current.needsConsult(type: type, keyCode: keyCode))
            }
        }
        world.isCapturingShortcut = false
        manager.resetModifierOnlyShortcutTracking()
        XCTAssertFalse(manager.keyTapRouting.current.consultsEveryKey)
        XCTAssertFalse(manager.keyTapRouting.current.needsConsult(type: .keyDown, keyCode: 0))

        // Without that reset, the first handled event publishes it.
        world.isCapturingShortcut = true
        _ = try self.handle(KeyInput(type: .keyUp, keyCode: 0), on: manager)
        XCTAssertTrue(manager.keyTapRouting.current.consultsEveryKey)
    }

    @MainActor
    func testSnapshotConsultsEveryKeyFromOwnedSpaceToItsRelease() throws {
        self.useQuietSettings()
        let settings = SettingsStore.shared
        settings.holdSpaceToMute = true
        let asr = ASRService()
        defer { asr.isRunning = false }
        let manager = self.makeManager(asr: asr, world: ManagerWorld(), primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])])
        asr.isRunning = true
        let spaceDown = KeyInput(type: .keyDown, keyCode: 49)

        XCTAssertTrue(try self.handle(spaceDown, on: manager), "Space starts the mute")
        XCTAssertTrue(asr.isDictationMuted)
        // The handler has published the ownership by the time it answers.
        for type in Self.keyboardTypes {
            for keyCode in Self.allKeyCodes {
                XCTAssertTrue(manager.keyTapRouting.current.needsConsult(type: type, keyCode: keyCode))
            }
        }

        // Ownership outlives the dictation and the setting, and so does consulting.
        asr.isRunning = false
        settings.holdSpaceToMute = false
        XCTAssertTrue(manager.keyTapRouting.current.consultsEveryKey)
        XCTAssertTrue(try self.handle(KeyInput(type: .keyDown, keyCode: 49, isRepeat: true), on: manager), "The held Space keeps being swallowed")
        XCTAssertTrue(try self.handle(KeyInput(type: .keyUp, keyCode: 49), on: manager))
        XCTAssertFalse(manager.keyTapRouting.current.consultsEveryKey, "Typing is ordinary again after the release")
        XCTAssertFalse(manager.keyTapRouting.current.needsConsult(type: .keyDown, keyCode: 49))

        // A release that never arrived is recovered without a key event.
        settings.holdSpaceToMute = true
        asr.isRunning = true
        XCTAssertTrue(try self.handle(spaceDown, on: manager))
        XCTAssertTrue(manager.keyTapRouting.current.consultsEveryKey)
        manager.reconcileHoldToMute(isPhysicallyDown: false)
        XCTAssertFalse(manager.keyTapRouting.current.consultsEveryKey)
    }

    // MARK: - Tap-thread entry

    @MainActor
    func testOrdinaryKeyLeavesTheTapEntryBeforeItsHandlerRunsAndIsHandledAfterwards() async throws {
        self.useQuietSettings()
        let world = ManagerWorld()
        let manager = self.makeManager(asr: ASRService(), world: world, primary: [HotkeyShortcut(keyCode: 61, modifierFlags: [])])
        let optionDown = KeyInput(type: .flagsChanged, keyCode: 61, flags: .maskAlternate)
        let optionUp = KeyInput(type: .flagsChanged, keyCode: 61)

        XCTAssertTrue(try self.handle(optionDown, on: manager))
        // A letter typed while Right Option is held. This test is the main thread's current
        // work, so a call that waited for the handler could not come back.
        XCTAssertTrue(try self.routeUnasked(KeyInput(type: .keyDown, keyCode: 0, flags: .maskAlternate), on: manager))
        XCTAssertTrue(try self.routeUnasked(KeyInput(type: .keyUp, keyCode: 0, flags: .maskAlternate), on: manager))
        XCTAssertEqual(manager.keyTapGate.undrainedDeliveryCount, 2, "Both handlers still wait for the main thread")
        XCTAssertFalse(manager.keyTapGate.isStalled)

        await self.mainThreadTurn()
        XCTAssertEqual(manager.keyTapGate.undrainedDeliveryCount, 0)
        XCTAssertTrue(try self.handle(optionUp, on: manager))
        await self.settle()
        XCTAssertEqual(world.starts, 0, "The handler saw the letter, so releasing Right Option is not a clean tap")

        XCTAssertTrue(try self.handle(optionDown, on: manager))
        XCTAssertTrue(try self.handle(optionUp, on: manager))
        await self.settle()
        XCTAssertEqual(world.starts, 1, "A clean tap still starts the dictation")
    }

    @MainActor
    func testTapEntrySwallowsWhatTheHandlerSwallowsWhileTheMainThreadAnswers() async throws {
        self.useQuietSettings()
        let held: CGEventFlags = [.maskControl, .maskCommand]
        let session: [(input: KeyInput, isSwallowed: Bool)] = [
            (KeyInput(type: .flagsChanged, keyCode: 59, flags: .maskControl), false),
            (KeyInput(type: .flagsChanged, keyCode: 55, flags: held), false),
            (KeyInput(type: .keyDown, keyCode: 2, flags: held), true),
            (KeyInput(type: .keyDown, keyCode: 2, flags: held, isRepeat: true), true),
            (KeyInput(type: .keyDown, keyCode: 0, flags: held), false),
            (KeyInput(type: .keyUp, keyCode: 0, flags: held), false),
            (KeyInput(type: .keyUp, keyCode: 2, flags: held), true),
            (KeyInput(type: .flagsChanged, keyCode: 55, flags: .maskControl), false),
            (KeyInput(type: .flagsChanged, keyCode: 59), false),
        ]

        try await self.whileTheMainThreadAnswers {
            let world = ManagerWorld()
            let manager = self.makeManager(asr: ASRService(), world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])])
            let run = try await self.routeOffTheMainThread(session.map(\.input), on: manager)
            guard run.wasAnsweredInTime else { return false }
            XCTAssertEqual(run.swallowed, session.map(\.isSwallowed))
            await self.settle()
            XCTAssertEqual(manager.keyTapGate.undrainedDeliveryCount, 0)
            XCTAssertEqual(world.starts, 1, "The owned release of Ctrl+Cmd+D starts the dictation once")
            return true
        }
    }

    @MainActor
    func testQuickSpaceTapThroughTheTapEntryIsReplayedWithTheLiveProxy() async throws {
        self.useQuietSettings()
        SettingsStore.shared.holdSpaceToMute = true
        let proxy = try XCTUnwrap(Self.tapProxy)
        let tap = [
            KeyInput(type: .keyDown, keyCode: 49, timestamp: 1_000_000_000, text: " "),
            KeyInput(type: .keyUp, keyCode: 49, timestamp: 1_100_000_000, text: " "),
        ]

        try await self.whileTheMainThreadAnswers {
            let asr = ASRService()
            defer { asr.isRunning = false }
            let world = ManagerWorld()
            let manager = self.makeManager(asr: asr, world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])])
            asr.isRunning = true
            let run = try await self.routeOffTheMainThread(tap, on: manager)
            guard run.wasAnsweredInTime else { return false }
            XCTAssertEqual(run.swallowed, [true, true], "Space is held back while it may be a mute")
            XCTAssertEqual(world.replayedWith, [proxy, proxy], "The release types the Space through the proxy of its own callback, which is still running")
            XCTAssertFalse(asr.isDictationMuted)
            return true
        }
    }

    /// The tap thread routed a Space while no dictation ran and passed it on. The dictation
    /// started before the main thread got to that Space, so its handler takes it for a mute.
    @MainActor
    func testSpacePassedOnBeforeTheDictationStartedIsNotTypedAgainOnRelease() async throws {
        self.useQuietSettings()
        SettingsStore.shared.holdSpaceToMute = true
        let proxy = try XCTUnwrap(Self.tapProxy)
        let asr = ASRService()
        defer { asr.isRunning = false }
        let world = ManagerWorld()
        let manager = self.makeManager(asr: asr, world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])])

        XCTAssertTrue(try self.routeUnasked(KeyInput(type: .keyDown, keyCode: 49, timestamp: 1_000_000_000, text: " "), on: manager))
        asr.isRunning = true
        await self.mainThreadTurn()
        XCTAssertTrue(asr.isDictationMuted, "The handler still starts the mute")

        // That Space reached the application already. A quick release must not type a second one.
        XCTAssertTrue(try self.handle(KeyInput(type: .keyUp, keyCode: 49, timestamp: 1_100_000_000, text: " "), on: manager, proxy: proxy))
        XCTAssertEqual(world.replayedWith, [])
        XCTAssertFalse(asr.isDictationMuted)

        // The next tap is consulted and types its Space as usual.
        XCTAssertTrue(try self.handle(KeyInput(type: .keyDown, keyCode: 49, timestamp: 2_000_000_000, text: " "), on: manager, proxy: proxy))
        XCTAssertTrue(try self.handle(KeyInput(type: .keyUp, keyCode: 49, timestamp: 2_100_000_000, text: " "), on: manager, proxy: proxy))
        XCTAssertEqual(world.replayedWith, [proxy, proxy])
    }

    @MainActor
    func testTapDisabledNoticeLeavesTheTapEntryAtOnceAndRecoveryFollowsOnTheMainThread() async throws {
        // The main-thread half of the recovery rebuilds a missing tap. With Accessibility
        // granted to the test host that would be a real one.
        try XCTSkipIf(AXIsProcessTrusted(), "The recovery would install a real event tap from this test host")
        self.useQuietSettings()
        let proxy = try XCTUnwrap(Self.tapProxy)
        let world = ManagerWorld()
        let manager = self.makeManager(asr: ASRService(), world: world, primary: [HotkeyShortcut(keyCode: 61, modifierFlags: [])])
        XCTAssertTrue(try self.handle(KeyInput(type: .flagsChanged, keyCode: 61, flags: .maskAlternate), on: manager))

        let notice = try KeyInput(type: .keyDown, keyCode: 0).makeEvent()
        for type in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] {
            // Called on the main thread, where a call that waited for the main thread could not come back.
            let returned = manager.routeKeyEventFromTapThread(type: type, event: notice, proxy: proxy)
            XCTAssertTrue(returned?.takeUnretainedValue() === notice)
        }
        XCTAssertEqual(manager.keyTapGate.undrainedDeliveryCount, 0, "The notice is not a key and does not wait in the gate")

        await self.mainThreadTurn()
        XCTAssertFalse(
            try self.handle(KeyInput(type: .flagsChanged, keyCode: 61), on: manager),
            "The recovery dropped the press that was held when the tap went away"
        )
        await self.settle()
        XCTAssertEqual(world.starts, 0)
    }

    @MainActor
    func testHandlerUsesTheTapProxyOnlyThroughALiveLease() throws {
        self.useQuietSettings()
        SettingsStore.shared.holdSpaceToMute = true
        let proxy = try XCTUnwrap(Self.tapProxy)
        let asr = ASRService()
        defer { asr.isRunning = false }
        let world = ManagerWorld()
        let manager = self.makeManager(asr: asr, world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])])
        asr.isRunning = true
        let down = KeyInput(type: .keyDown, keyCode: 49, timestamp: 1_000_000_000, text: " ")
        let letter = KeyInput(type: .keyDown, keyCode: 11, timestamp: 1_050_000_000, text: "b")
        let up = KeyInput(type: .keyUp, keyCode: 49, timestamp: 1_100_000_000, text: " ")
        let ended = HotkeyTapProxyLease(proxy)
        ended.end()

        // The release is handled while its tap callback waits for the answer.
        XCTAssertTrue(try self.handle(down, on: manager, lease: HotkeyTapProxyLease(proxy)))
        XCTAssertTrue(try self.handle(up, on: manager, lease: HotkeyTapProxyLease(proxy)))
        XCTAssertEqual(world.replayedWith, [proxy, proxy])

        // The tap thread gave up on the release before its handler ran.
        world.replayedWith = []
        XCTAssertTrue(try self.handle(down, on: manager, lease: HotkeyTapProxyLease(proxy)))
        XCTAssertTrue(try self.handle(up, on: manager, lease: ended))
        XCTAssertTrue(world.replayedWith.allSatisfy { $0 == nil }, "Nothing may be posted through a proxy whose callback has returned")

        // The same for the letter that flushes a held Space.
        world.replayedWith = []
        XCTAssertTrue(try self.handle(down, on: manager, lease: HotkeyTapProxyLease(proxy)))
        XCTAssertFalse(try self.handle(letter, on: manager, lease: ended))
        XCTAssertTrue(world.replayedWith.allSatisfy { $0 == nil })
        XCTAssertTrue(try self.handle(up, on: manager, lease: nil))

        // Inside its callback the flush goes out before the letter.
        world.replayedWith = []
        XCTAssertTrue(try self.handle(down, on: manager, lease: HotkeyTapProxyLease(proxy)))
        XCTAssertFalse(try self.handle(letter, on: manager, lease: HotkeyTapProxyLease(proxy)))
        XCTAssertEqual(world.replayedWith, [proxy, proxy])
        XCTAssertTrue(try self.handle(up, on: manager, lease: nil))
    }

    // MARK: - Stale presses

    /// A press the main thread reaches after the stale age is ordinary input: it starts
    /// nothing, and because it was never recorded its release finds nothing to finish.
    @MainActor
    func testStaleShortcutPressStartsNothingAndItsReleaseIsPassedOn() async throws {
        self.useQuietSettings()
        let held: CGEventFlags = [.maskControl, .maskCommand]
        let down = KeyInput(type: .keyDown, keyCode: 2, flags: held)
        let repeated = KeyInput(type: .keyDown, keyCode: 2, flags: held, isRepeat: true)
        let up = KeyInput(type: .keyUp, keyCode: 2, flags: held)
        let asr = ASRService()

        for mode in [HotkeyActivationMode.toggle, .hold, .automatic] {
            let world = ManagerWorld()
            let manager = self.makeManager(asr: asr, world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])], mode: mode)

            XCTAssertFalse(try self.handle(down, on: manager, waited: Self.staleWait), "\(mode): a stale press is passed on")
            XCTAssertFalse(try self.handle(repeated, on: manager, waited: Self.staleWait), "\(mode): and so are its repeats")
            XCTAssertFalse(try self.handle(up, on: manager, waited: 0), "\(mode): no press was recorded, so the release has nothing to finish")
            await self.settle()
            XCTAssertEqual(world.starts, 0, "\(mode)")
            XCTAssertEqual(world.stops, 0, "\(mode)")

            // Both the press and its release stale.
            XCTAssertFalse(try self.handle(down, on: manager, waited: Self.staleWait), "\(mode)")
            XCTAssertFalse(try self.handle(up, on: manager, waited: Self.staleWait), "\(mode)")
            await self.settle()
            XCTAssertEqual(world.starts, 0, "\(mode)")

            // The same events through the same path in time are the shortcut, as before.
            XCTAssertTrue(try self.handle(down, on: manager, waited: 0), "\(mode)")
            XCTAssertTrue(try self.handle(repeated, on: manager, waited: 0), "\(mode)")
            XCTAssertTrue(try self.handle(up, on: manager, waited: 0), "\(mode)")
            await self.settle()
            XCTAssertEqual(world.starts, 1, "\(mode): a press in time starts the dictation")
        }
    }

    /// In every mode a press in time, with its release, stops the dictation that runs. A stale
    /// one must not: nothing happened when it was pressed, and stopping now would surprise.
    @MainActor
    func testStaleShortcutPressLeavesARunningDictationAlone() async throws {
        self.useQuietSettings()
        let held: CGEventFlags = [.maskControl, .maskCommand]
        let down = KeyInput(type: .keyDown, keyCode: 2, flags: held)
        let up = KeyInput(type: .keyUp, keyCode: 2, flags: held)
        let asr = ASRService()
        defer { asr.isRunning = false }

        for mode in [HotkeyActivationMode.toggle, .hold, .automatic] {
            let world = ManagerWorld()
            let manager = self.makeManager(asr: asr, world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])], mode: mode)
            asr.isRunning = true

            XCTAssertFalse(try self.handle(down, on: manager, waited: Self.staleWait), "\(mode)")
            XCTAssertFalse(try self.handle(up, on: manager, waited: 0), "\(mode)")
            await self.settle()
            XCTAssertEqual(world.stops, 0, "\(mode)")
            XCTAssertTrue(asr.isRunning, "\(mode): the dictation goes on")

            XCTAssertTrue(try self.handle(down, on: manager, waited: 0), "\(mode)")
            XCTAssertTrue(try self.handle(up, on: manager, waited: 0), "\(mode)")
            await self.settle()
            XCTAssertEqual(world.stops, 1, "\(mode): a press in time stops it")
            XCTAssertFalse(asr.isRunning, "\(mode)")
            XCTAssertEqual(world.starts, 0, "\(mode)")
        }
    }

    @MainActor
    func testPressThatWaitedLessThanTheStaleAgeIsStillActedOn() async throws {
        XCTAssertGreaterThan(
            GlobalHotkeyManager.stalePressAge,
            HotkeyTapConsultGate.consultBudget,
            "A press whose consult merely ran out of time must still be the shortcut"
        )
        self.useQuietSettings()
        let held: CGEventFlags = [.maskControl, .maskCommand]
        let world = ManagerWorld()
        let manager = self.makeManager(asr: ASRService(), world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])])
        let late = GlobalHotkeyManager.stalePressAge / 2

        XCTAssertTrue(try self.handle(KeyInput(type: .keyDown, keyCode: 2, flags: held), on: manager, waited: late))
        XCTAssertTrue(try self.handle(KeyInput(type: .keyUp, keyCode: 2, flags: held), on: manager, waited: late))
        await self.settle()
        XCTAssertEqual(world.starts, 1)
    }

    /// Releases are handled however late they come. In hold mode that release is what stops
    /// the recording.
    @MainActor
    func testLateReleaseOfAPressMadeInTimeStillStopsAHoldRecording() async throws {
        self.useQuietSettings()
        let held: CGEventFlags = [.maskControl, .maskCommand]
        let asr = ASRService()
        defer { asr.isRunning = false }
        let world = ManagerWorld()
        let manager = self.makeManager(asr: asr, world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])], mode: .hold)

        XCTAssertTrue(try self.handle(KeyInput(type: .keyDown, keyCode: 2, flags: held), on: manager, waited: 0))
        await self.settle()
        XCTAssertEqual(world.starts, 1)
        // The recording that press started.
        asr.isRunning = true

        XCTAssertTrue(try self.handle(KeyInput(type: .keyUp, keyCode: 2, flags: held), on: manager, waited: Self.staleWait), "The release still belongs to the held press")
        await self.settle()
        XCTAssertEqual(world.stops, 1)
        XCTAssertFalse(asr.isRunning)
    }

    /// Known and accepted: toggle mode acts on the release, so a release that comes late after
    /// a press made in time still toggles.
    @MainActor
    func testLateReleaseOfAPressMadeInTimeStillTogglesInToggleMode() async throws {
        self.useQuietSettings()
        let held: CGEventFlags = [.maskControl, .maskCommand]
        let world = ManagerWorld()
        let manager = self.makeManager(asr: ASRService(), world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])])

        XCTAssertTrue(try self.handle(KeyInput(type: .keyDown, keyCode: 2, flags: held), on: manager, waited: 0))
        XCTAssertTrue(try self.handle(KeyInput(type: .keyUp, keyCode: 2, flags: held), on: manager, waited: Self.staleWait))
        await self.settle()
        XCTAssertEqual(world.starts, 1)
    }

    /// The stale press of a modifier-only shortcut is dropped before it arms anything, in both
    /// forms of such a shortcut, so the release that follows is ordinary input too.
    @MainActor
    func testStaleModifierOnlyPressIsNotArmedAndItsReleaseIsPassedOn() async throws {
        self.useQuietSettings()
        let shortcuts: [(shortcut: HotkeyShortcut, swallowedInTime: [Bool])] = [
            // Right Option down and up.
            (HotkeyShortcut(keyCode: 61, modifierFlags: []), [true, true]),
            // The flag-only form: Command goes down first, and Option completes and ends the press.
            (HotkeyShortcut(keyCode: 58, modifierFlags: [.command]), [false, true, true, false]),
        ]
        let asr = ASRService()

        for (shortcut, swallowedInTime) in shortcuts {
            let gesture = self.press(shortcut)
            XCTAssertEqual(gesture.count, swallowedInTime.count)
            let presses = gesture.count / 2

            for mode in [HotkeyActivationMode.toggle, .hold, .automatic] {
                let context = "\(shortcut.displayString), \(mode)"
                let world = ManagerWorld()
                let manager = self.makeManager(asr: asr, world: world, primary: [shortcut], mode: mode)

                // The modifiers went down long ago; they come up in time.
                for (index, input) in gesture.enumerated() {
                    XCTAssertFalse(try self.handle(input, on: manager, waited: index < presses ? Self.staleWait : 0), "\(context): \(input)")
                }
                // Down and up both long ago.
                for input in gesture {
                    XCTAssertFalse(try self.handle(input, on: manager, waited: Self.staleWait), "\(context): \(input)")
                }
                await self.settle()
                XCTAssertEqual(world.starts, 0, context)
                XCTAssertEqual(world.stops, 0, context)

                // In time the same gesture is the shortcut, as before.
                let swallowed = try gesture.map { try self.handle($0, on: manager, waited: 0) }
                XCTAssertEqual(swallowed, swallowedInTime, context)
                await self.settle()
                XCTAssertEqual(world.starts, 1, context)
            }
        }
    }

    @MainActor
    func testLateReleaseOfAModifierOnlyPressMadeInTimeStillFinishesIt() async throws {
        self.useQuietSettings()
        let optionDown = KeyInput(type: .flagsChanged, keyCode: 61, flags: .maskAlternate)
        let optionUp = KeyInput(type: .flagsChanged, keyCode: 61)
        let asr = ASRService()
        defer { asr.isRunning = false }

        // Hold mode: the late release stops the recording the press started.
        var world = ManagerWorld()
        var manager = self.makeManager(asr: asr, world: world, primary: [HotkeyShortcut(keyCode: 61, modifierFlags: [])], mode: .hold)
        XCTAssertTrue(try self.handle(optionDown, on: manager, waited: 0))
        await self.settle()
        XCTAssertEqual(world.starts, 1)
        asr.isRunning = true
        XCTAssertTrue(try self.handle(optionUp, on: manager, waited: Self.staleWait))
        await self.settle()
        XCTAssertEqual(world.stops, 1)
        XCTAssertFalse(asr.isRunning)

        // Toggle mode acts on the release, late or not.
        world = ManagerWorld()
        manager = self.makeManager(asr: asr, world: world, primary: [HotkeyShortcut(keyCode: 61, modifierFlags: [])])
        XCTAssertTrue(try self.handle(optionDown, on: manager, waited: 0))
        XCTAssertTrue(try self.handle(optionUp, on: manager, waited: Self.staleWait))
        await self.settle()
        XCTAssertEqual(world.starts, 1)
    }

    @MainActor
    func testStaleCancelShortcutStillCancels() throws {
        // Escape cancels.
        self.useQuietSettings()
        let asr = ASRService()
        defer { asr.isRunning = false }
        let world = ManagerWorld()
        let manager = self.makeManager(asr: asr, world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])])
        asr.isRunning = true

        XCTAssertTrue(try self.handle(KeyInput(type: .keyDown, keyCode: 53), on: manager, waited: Self.staleWait), "Cancelling is safe however late it comes")
        XCTAssertEqual(world.cancels, 1, "The application was asked to cancel the dictation")
    }

    /// A key typed while a modifier-only shortcut is held makes its release no clean tap. That
    /// bookkeeping is done for a stale key as well.
    @MainActor
    func testStaleKeyTypedWhileAModifierOnlyShortcutIsHeldStillSpoilsTheTap() async throws {
        self.useQuietSettings()
        let world = ManagerWorld()
        let manager = self.makeManager(asr: ASRService(), world: world, primary: [HotkeyShortcut(keyCode: 61, modifierFlags: [])])
        let optionDown = KeyInput(type: .flagsChanged, keyCode: 61, flags: .maskAlternate)
        let optionUp = KeyInput(type: .flagsChanged, keyCode: 61)

        XCTAssertTrue(try self.handle(optionDown, on: manager, waited: 0))
        XCTAssertFalse(try self.handle(KeyInput(type: .keyDown, keyCode: 0, flags: .maskAlternate), on: manager, waited: Self.staleWait))
        XCTAssertFalse(try self.handle(KeyInput(type: .keyUp, keyCode: 0, flags: .maskAlternate), on: manager, waited: Self.staleWait))
        XCTAssertTrue(try self.handle(optionUp, on: manager, waited: 0))
        await self.settle()
        XCTAssertEqual(world.starts, 0, "The handler saw the letter, so releasing Right Option is not a clean tap")

        XCTAssertTrue(try self.handle(optionDown, on: manager, waited: 0))
        XCTAssertTrue(try self.handle(optionUp, on: manager, waited: 0))
        await self.settle()
        XCTAssertEqual(world.starts, 1, "A clean tap still starts the dictation")
    }

    /// Left Command and Left Control together. The shortcut only arms when both are tracked as
    /// down, so a late Left Control has to be counted even though it arrived stale.
    @MainActor
    func testStaleModifierChangeIsStillTracked() async throws {
        self.useQuietSettings()
        let world = ManagerWorld()
        let manager = self.makeManager(asr: ASRService(), world: world, primary: [HotkeyShortcut(keyCode: 59, modifierFlags: [], modifierKeyCodes: [59, 55])])
        let both: CGEventFlags = [.maskControl, .maskCommand]
        let controlDown = KeyInput(type: .flagsChanged, keyCode: 59, flags: .maskControl)
        let commandDown = KeyInput(type: .flagsChanged, keyCode: 55, flags: both)
        let commandUp = KeyInput(type: .flagsChanged, keyCode: 55, flags: .maskControl)
        let controlUp = KeyInput(type: .flagsChanged, keyCode: 59)

        // Left Command alone, with Left Control never seen going down, is not the shortcut.
        XCTAssertFalse(try self.handle(commandDown, on: manager, waited: 0))
        manager.resetModifierOnlyShortcutTracking()

        XCTAssertFalse(try self.handle(controlDown, on: manager, waited: Self.staleWait))
        XCTAssertTrue(try self.handle(commandDown, on: manager, waited: 0), "Both keys are known to be down, so this press arms the shortcut")
        XCTAssertTrue(try self.handle(commandUp, on: manager, waited: 0))
        XCTAssertFalse(try self.handle(controlUp, on: manager, waited: 0))
        await self.settle()
        XCTAssertEqual(world.starts, 1)
    }

    /// Toggle mode drops a press whose release was missed when its key goes down again. That
    /// reset is done for a stale key-down as well, whether or not it is the shortcut itself.
    @MainActor
    func testStaleKeyDownStillDropsAPressWhoseReleaseWasMissed() async throws {
        self.useQuietSettings()
        let held: CGEventFlags = [.maskControl, .maskCommand]
        let down = KeyInput(type: .keyDown, keyCode: 2, flags: held)
        let staleKeyDowns = [
            // D typed as a letter.
            KeyInput(type: .keyDown, keyCode: 2),
            // The shortcut again, which is then not acted on either.
            down,
        ]

        for staleKeyDown in staleKeyDowns {
            let world = ManagerWorld()
            let manager = self.makeManager(asr: ASRService(), world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])])

            XCTAssertTrue(try self.handle(down, on: manager, waited: 0), "The press whose release never arrives")
            XCTAssertFalse(try self.handle(staleKeyDown, on: manager, waited: Self.staleWait), "\(staleKeyDown)")
            XCTAssertFalse(try self.handle(KeyInput(type: .keyUp, keyCode: 2), on: manager, waited: 0), "\(staleKeyDown): the release ends no shortcut press any more")
            await self.settle()
            XCTAssertEqual(world.starts, 0, "\(staleKeyDown)")
        }
    }

    @MainActor
    func testStaleSpaceDoesNotStartAMuteAndItsReleaseIsPassedOn() throws {
        self.useQuietSettings()
        SettingsStore.shared.holdSpaceToMute = true
        let proxy = try XCTUnwrap(Self.tapProxy)
        let asr = ASRService()
        defer { asr.isRunning = false }
        let world = ManagerWorld()
        let manager = self.makeManager(asr: asr, world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])])
        asr.isRunning = true
        let down = KeyInput(type: .keyDown, keyCode: 49, timestamp: 1_000_000_000, text: " ")
        let repeated = KeyInput(type: .keyDown, keyCode: 49, isRepeat: true, timestamp: 1_050_000_000, text: " ")
        let up = KeyInput(type: .keyUp, keyCode: 49, timestamp: 1_100_000_000, text: " ")
        // The tap thread gave up on a stale event long ago.
        let ended = HotkeyTapProxyLease(proxy)
        ended.end()

        XCTAssertFalse(try self.handle(down, on: manager, waited: Self.staleWait, lease: ended), "A Space typed long ago is passed on")
        XCTAssertFalse(asr.isDictationMuted, "It must not start a mute now")
        XCTAssertFalse(manager.keyTapRouting.current.consultsEveryKey, "Space was not taken")
        XCTAssertFalse(try self.handle(repeated, on: manager, waited: 0, lease: HotkeyTapProxyLease(proxy)), "A held Space that was not taken keeps typing")
        XCTAssertFalse(try self.handle(up, on: manager, waited: 0, lease: HotkeyTapProxyLease(proxy)), "Its release is not consumed")
        XCTAssertFalse(asr.isDictationMuted)
        XCTAssertEqual(world.replays, [], "That Space reached the application when it was pressed")

        // The same tap in time mutes and types its Space, as before.
        XCTAssertTrue(try self.handle(down, on: manager, waited: 0, lease: HotkeyTapProxyLease(proxy)))
        XCTAssertTrue(asr.isDictationMuted)
        XCTAssertTrue(try self.handle(up, on: manager, waited: 0, lease: HotkeyTapProxyLease(proxy)))
        XCTAssertFalse(asr.isDictationMuted)
        XCTAssertEqual(world.replays, SpaceReplay.throughTheProxy)
    }

    /// A Space taken in time stays taken: its repeats are swallowed and its release unmutes,
    /// however late the main thread gets to them.
    @MainActor
    func testLateRepeatAndReleaseOfASpaceTakenInTimeStillBelongToTheMute() throws {
        self.useQuietSettings()
        SettingsStore.shared.holdSpaceToMute = true
        let proxy = try XCTUnwrap(Self.tapProxy)
        let asr = ASRService()
        defer { asr.isRunning = false }
        let world = ManagerWorld()
        let manager = self.makeManager(asr: asr, world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])])
        asr.isRunning = true
        let ended = HotkeyTapProxyLease(proxy)
        ended.end()

        XCTAssertTrue(try self.handle(KeyInput(type: .keyDown, keyCode: 49, timestamp: 1_000_000_000, text: " "), on: manager, waited: 0, lease: HotkeyTapProxyLease(proxy)))
        XCTAssertTrue(asr.isDictationMuted)

        let repeated = KeyInput(type: .keyDown, keyCode: 49, isRepeat: true, timestamp: 1_300_000_000, text: " ")
        XCTAssertTrue(try self.handle(repeated, on: manager, waited: Self.staleWait, lease: ended), "The held Space keeps being swallowed")
        XCTAssertTrue(asr.isDictationMuted)
        XCTAssertTrue(manager.keyTapRouting.current.consultsEveryKey)

        // Held too long to be a tap, so nothing is typed, late or not.
        let up = KeyInput(type: .keyUp, keyCode: 49, timestamp: 1_600_000_000, text: " ")
        XCTAssertTrue(try self.handle(up, on: manager, waited: Self.staleWait, lease: ended))
        XCTAssertFalse(asr.isDictationMuted, "The late release unmutes")
        XCTAssertFalse(manager.keyTapRouting.current.consultsEveryKey)
        XCTAssertEqual(world.replays, [])
    }

    @MainActor
    func testStalePasteLastPressDoesNotPaste() async throws {
        // Ctrl+Option+V pastes the last transcription.
        self.apply(Self.settingsProfiles[1])
        SettingsStore.shared.holdSpaceToMute = false
        let world = ManagerWorld()
        let manager = self.makeManager(asr: ASRService(), world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])])
        let pasteLast = KeyInput(type: .keyDown, keyCode: 9, flags: [.maskControl, .maskAlternate])

        // Presses made while the main thread was stuck would otherwise all paste at once.
        for _ in 0..<3 {
            XCTAssertFalse(try self.handle(pasteLast, on: manager, waited: Self.staleWait))
        }
        await self.settle()
        XCTAssertEqual(world.pastes, 0)

        XCTAssertTrue(try self.handle(pasteLast, on: manager, waited: 0))
        await self.settle()
        XCTAssertEqual(world.pastes, 1, "The same press in time pastes, as before")
    }

    @MainActor
    func testStaleKeyIsNotOfferedToTheShortcutRecorder() throws {
        self.useQuietSettings()
        let world = ManagerWorld()
        let manager = self.makeManager(asr: ASRService(), world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])])
        // ContentView resets the tracking when recording a shortcut starts.
        world.isCapturingShortcut = true
        manager.resetModifierOnlyShortcutTracking()
        let keys = [
            KeyInput(type: .keyDown, keyCode: 0),
            KeyInput(type: .keyDown, keyCode: 2, flags: [.maskControl, .maskCommand]),
            KeyInput(type: .flagsChanged, keyCode: 61, flags: .maskAlternate),
            KeyInput(type: .keyUp, keyCode: 0),
        ]

        for key in keys {
            XCTAssertFalse(try self.handle(key, on: manager, waited: Self.staleWait), "\(key)")
        }
        XCTAssertEqual(world.capturedKeys, 0, "A key that waited this long is not the one being recorded now")

        // The recorder only takes keys while the app is frontmost, and whether the test host
        // is depends on the desktop it runs on.
        try XCTSkipUnless(NSApp.isActive, "The test host is not the active app: the recorder takes no key at all, so a key in time cannot be told from a stale one")
        XCTAssertTrue(try self.handle(keys[0], on: manager, waited: 0), "The same key in time is recorded and kept from the application")
        XCTAssertEqual(world.capturedKeys, 1)
    }

    // MARK: - Space that comes late

    /// The tap thread gave up on the release of a quick Space tap before its handler ran. The
    /// Space is still typed, once, as an event of our own that goes into the session.
    @MainActor
    func testSpaceReleaseHandledAfterItsCallbackReturnedIsTypedOnceThroughTheSession() throws {
        self.useQuietSettings()
        SettingsStore.shared.holdSpaceToMute = true
        let proxy = try XCTUnwrap(Self.tapProxy)
        let asr = ASRService()
        defer { asr.isRunning = false }
        let world = ManagerWorld()
        let manager = self.makeManager(asr: asr, world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])])
        asr.isRunning = true
        let down = KeyInput(type: .keyDown, keyCode: 49, timestamp: 1_000_000_000, text: " ")
        let up = KeyInput(type: .keyUp, keyCode: 49, timestamp: 1_100_000_000, text: " ")
        let ended = HotkeyTapProxyLease(proxy)
        ended.end()

        XCTAssertTrue(try self.handle(down, on: manager, lease: HotkeyTapProxyLease(proxy)))
        XCTAssertTrue(try self.handle(up, on: manager, lease: ended))
        XCTAssertFalse(asr.isDictationMuted)
        XCTAssertEqual(world.replays, SpaceReplay.throughTheSession)
        XCTAssertEqual(world.replayedEvents.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [49, 49])

        // Our own tap meets these two events again. The mark makes the handler pass them
        // straight on, so the late Space neither mutes nor is taken a second time.
        for event in world.replayedEvents {
            let returned = manager.handleKeyEvent(type: event.type, event: event)
            XCTAssertTrue(returned?.takeUnretainedValue() === event)
        }
        XCTAssertFalse(asr.isDictationMuted)
        XCTAssertFalse(manager.keyTapRouting.current.consultsEveryKey)

        // The release is spent. Another one types nothing.
        XCTAssertFalse(try self.handle(up, on: manager, lease: ended))
        XCTAssertEqual(world.replays.count, 2)
    }

    /// Everything else leaves the Space unmarked. The post hook is still handed the pair
    /// without a proxy, and the default post does nothing with such an event.
    @MainActor
    func testSpaceIsTypedLateOnlyForTheReleaseOfAQuickTapWhoseLeaseHasEnded() throws {
        self.useQuietSettings()
        SettingsStore.shared.holdSpaceToMute = true
        let proxy = try XCTUnwrap(Self.tapProxy)
        let asr = ASRService()
        defer { asr.isRunning = false }
        let world = ManagerWorld()
        let manager = self.makeManager(asr: asr, world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])])
        asr.isRunning = true
        let down = KeyInput(type: .keyDown, keyCode: 49, timestamp: 1_000_000_000, text: " ")
        let letter = KeyInput(type: .keyDown, keyCode: 11, timestamp: 1_050_000_000, text: "b")
        let up = KeyInput(type: .keyUp, keyCode: 49, timestamp: 1_100_000_000, text: " ")
        let ended = HotkeyTapProxyLease(proxy)
        ended.end()
        let neverHadAProxy = HotkeyTapProxyLease(nil)
        neverHadAProxy.end()

        // The release was passed on unasked and never had a lease.
        XCTAssertTrue(try self.handle(down, on: manager, lease: HotkeyTapProxyLease(proxy)))
        XCTAssertTrue(try self.handle(up, on: manager, lease: nil))
        XCTAssertEqual(world.replays, SpaceReplay.nowhere, "Without a lease nothing is typed")

        // A lease that never held a proxy has not ended a tap callback.
        world.replays = []
        XCTAssertTrue(try self.handle(down, on: manager, lease: HotkeyTapProxyLease(proxy)))
        XCTAssertTrue(try self.handle(up, on: manager, lease: neverHadAProxy))
        XCTAssertEqual(world.replays, SpaceReplay.nowhere)

        // The flush before the next letter never comes late: that letter has gone on already.
        world.replays = []
        XCTAssertTrue(try self.handle(down, on: manager, lease: HotkeyTapProxyLease(proxy)))
        XCTAssertFalse(try self.handle(letter, on: manager, lease: ended))
        XCTAssertEqual(world.replays, SpaceReplay.nowhere, "A Space behind its letter would be worse than none")
        // The flush used the tap up, so the late release has nothing left to type either.
        XCTAssertTrue(try self.handle(up, on: manager, lease: ended))
        XCTAssertEqual(world.replays, SpaceReplay.nowhere)

        // Held too long to be a tap.
        world.replays = []
        XCTAssertTrue(try self.handle(down, on: manager, lease: HotkeyTapProxyLease(proxy)))
        XCTAssertTrue(try self.handle(KeyInput(type: .keyUp, keyCode: 49, timestamp: 1_400_000_000, text: " "), on: manager, lease: ended))
        XCTAssertEqual(world.replays, [])

        // Released with Shift held, which is no plain Space.
        XCTAssertTrue(try self.handle(down, on: manager, lease: HotkeyTapProxyLease(proxy)))
        XCTAssertTrue(try self.handle(KeyInput(type: .keyUp, keyCode: 49, flags: .maskShift, timestamp: 1_100_000_000, text: " "), on: manager, lease: ended))
        XCTAssertEqual(world.replays, [])
        XCTAssertFalse(asr.isDictationMuted)
    }

    // MARK: - A main thread that does not answer

    /// The whole way through the tap entry with an injected gate: while the main thread
    /// answers the gate decides as the handler does; while it does not, the first key waits one
    /// budget and everything is passed on; then the handlers catch up in order and consulting resumes.
    @MainActor
    func testStalledMainThreadCostsOneBudgetAndItsHandlersCatchUpInOrder() async throws {
        self.useQuietSettings()
        let tap = ScriptedTap()
        let world = ManagerWorld()
        let manager = self.makeManager(asr: ASRService(), world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])], gate: tap.gate)
        XCTAssertTrue(manager.keyTapGate === tap.gate, "The manager routes through the gate it was given")
        let held: CGEventFlags = [.maskControl, .maskCommand]
        // Ctrl+Cmd+D with one repeat, and a letter typed while it is held.
        let session = [
            KeyInput(type: .keyDown, keyCode: 2, flags: held),
            KeyInput(type: .keyDown, keyCode: 2, flags: held, isRepeat: true),
            KeyInput(type: .keyDown, keyCode: 0, flags: held),
            KeyInput(type: .keyUp, keyCode: 0, flags: held),
            KeyInput(type: .keyUp, keyCode: 2, flags: held),
        ]
        let swallowedByTheHandler = [true, true, false, false, true]

        var swallowed = try await self.routeOffTheMainThread(session, on: manager).swallowed
        XCTAssertEqual(swallowed, swallowedByTheHandler)
        await self.settle()
        XCTAssertEqual(world.starts, 1)
        XCTAssertEqual(tap.stalls.value, [])

        tap.mainThread.stall()
        let started = DispatchTime.now().uptimeNanoseconds
        swallowed = try await self.routeOffTheMainThread(session, on: manager).swallowed
        let waited = TimeInterval(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
        XCTAssertEqual(swallowed, [false, false, false, false, false], "Nothing is held back while the main thread cannot answer")
        XCTAssertGreaterThanOrEqual(waited, ScriptedTap.budget * 0.9, "The main thread got its whole budget for the first key")
        XCTAssertEqual(
            tap.stalls.value,
            [.began(eventType: .keyDown, budget: ScriptedTap.budget)],
            "Only the first key ran out of time. The breaker let the others through without another wait"
        )
        XCTAssertTrue(tap.gate.isStalled)
        XCTAssertEqual(tap.gate.undrainedDeliveryCount, 5)
        await self.settle()
        XCTAssertEqual(world.starts, 1, "No handler has run yet")

        tap.mainThread.catchUp()
        XCTAssertFalse(tap.gate.isStalled)
        XCTAssertEqual(tap.gate.undrainedDeliveryCount, 0)
        let stalls = tap.stalls.value
        guard stalls.count == 2, case let .ended(duration, unchecked) = stalls[1] else {
            return XCTFail("Expected one stall that began and ended, got \(stalls)")
        }
        XCTAssertEqual(unchecked, 3, "The press, its repeat and its release needed an answer. The letter did not")
        XCTAssertGreaterThanOrEqual(duration, ScriptedTap.budget * 0.9)
        await self.settle()
        XCTAssertEqual(world.starts, 2, "Late, but not stale: handled in order, the press and its release still toggle")

        // Consulting resumes.
        swallowed = try await self.routeOffTheMainThread(session, on: manager).swallowed
        XCTAssertEqual(swallowed, swallowedByTheHandler)
        XCTAssertEqual(tap.stalls.value.count, 2)
        await self.settle()
        XCTAssertEqual(world.starts, 3)
    }

    /// The one test that lets real time pass. Staleness counts from the moment the tap thread
    /// took the event in, and only the tap entry sets that moment.
    @MainActor
    func testPressTheMainThreadReachesAfterTheStaleAgeStartsNothing() async throws {
        // This manager lives almost as long as the delay after which a manager installs its tap.
        try XCTSkipIf(AXIsProcessTrusted(), "A real event tap from this test host would route the keyboard through the scripted gate")
        self.useQuietSettings()
        let tap = ScriptedTap()
        let world = ManagerWorld()
        let manager = self.makeManager(asr: ASRService(), world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])], gate: tap.gate)
        let held: CGEventFlags = [.maskControl, .maskCommand]
        let pressAndRelease = [
            KeyInput(type: .keyDown, keyCode: 2, flags: held),
            KeyInput(type: .keyUp, keyCode: 2, flags: held),
        ]

        tap.mainThread.stall()
        let swallowed = try await self.routeOffTheMainThread(pressAndRelease, on: manager).swallowed
        XCTAssertEqual(swallowed, [false, false])
        // Both events are in. The main thread stays away longer than a press keeps its meaning.
        await self.waitUntil(DispatchTime.now() + GlobalHotkeyManager.stalePressAge + 0.1)

        tap.mainThread.catchUp()
        await self.settle()
        XCTAssertEqual(world.starts, 0, "The press went to the application long ago; starting a dictation now would surprise")
        XCTAssertFalse(tap.gate.isStalled)
        XCTAssertEqual(tap.gate.undrainedDeliveryCount, 0)
    }

    @MainActor
    func testSpaceReleaseThatRanOutOfTimeIsTypedOnceThroughTheSession() async throws {
        self.useQuietSettings()
        SettingsStore.shared.holdSpaceToMute = true
        let tap = ScriptedTap()
        let asr = ASRService()
        defer { asr.isRunning = false }
        let world = ManagerWorld()
        let manager = self.makeManager(asr: asr, world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])], gate: tap.gate)
        asr.isRunning = true
        let down = KeyInput(type: .keyDown, keyCode: 49, timestamp: 1_000_000_000, text: " ")
        let up = KeyInput(type: .keyUp, keyCode: 49, timestamp: 1_100_000_000, text: " ")

        var swallowed = try await self.routeOffTheMainThread([down], on: manager).swallowed
        XCTAssertEqual(swallowed, [true], "Space is held back while it may be a mute")
        XCTAssertTrue(asr.isDictationMuted)

        tap.mainThread.stall()
        swallowed = try await self.routeOffTheMainThread([up], on: manager).swallowed
        XCTAssertEqual(swallowed, [false], "The release is passed on when its consult runs out of time")
        XCTAssertTrue(asr.isDictationMuted, "Its handler has not run yet")
        XCTAssertEqual(world.replays, [])

        tap.mainThread.catchUp()
        XCTAssertFalse(asr.isDictationMuted)
        XCTAssertEqual(
            world.replays,
            SpaceReplay.throughTheSession,
            "The lease ended with the callback and nothing came after the release, so the Space is typed through the session"
        )
        XCTAssertEqual(Self.uncheckedCounts(in: tap.stalls.value), [1])
    }

    @MainActor
    func testLateSpaceIsNotTypedBehindAKeyThatCameAfterItsRelease() async throws {
        self.useQuietSettings()
        SettingsStore.shared.holdSpaceToMute = true
        let tap = ScriptedTap()
        let asr = ASRService()
        defer { asr.isRunning = false }
        let world = ManagerWorld()
        let manager = self.makeManager(asr: asr, world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])], gate: tap.gate)
        asr.isRunning = true
        let down = KeyInput(type: .keyDown, keyCode: 49, timestamp: 1_000_000_000, text: " ")
        let up = KeyInput(type: .keyUp, keyCode: 49, timestamp: 1_100_000_000, text: " ")
        let nextLetter = KeyInput(type: .keyDown, keyCode: 11, timestamp: 1_150_000_000, text: "b")

        var swallowed = try await self.routeOffTheMainThread([down], on: manager).swallowed
        XCTAssertEqual(swallowed, [true])

        tap.mainThread.stall()
        swallowed = try await self.routeOffTheMainThread([up, nextLetter], on: manager).swallowed
        XCTAssertEqual(swallowed, [false, false], "The letter is in the application before the main thread gets to the release")
        XCTAssertEqual(tap.gate.undrainedDeliveryCount, 2)

        tap.mainThread.catchUp()
        XCTAssertFalse(asr.isDictationMuted)
        XCTAssertEqual(world.replays, SpaceReplay.nowhere, "A Space typed now would land behind the letter, so it is not marked for the session")
    }

    /// The consult of the letter that follows a held Space runs out of time. The letter is in
    /// the application by then, so the Space it would have flushed is never typed late.
    @MainActor
    func testSpaceFlushedByALetterThatRanOutOfTimeIsNeverTypedLate() async throws {
        self.useQuietSettings()
        SettingsStore.shared.holdSpaceToMute = true
        let tap = ScriptedTap()
        let asr = ASRService()
        defer { asr.isRunning = false }
        let world = ManagerWorld()
        let manager = self.makeManager(asr: asr, world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])], gate: tap.gate)
        asr.isRunning = true
        let down = KeyInput(type: .keyDown, keyCode: 49, timestamp: 1_000_000_000, text: " ")
        let letter = KeyInput(type: .keyDown, keyCode: 11, timestamp: 1_050_000_000, text: "b")
        let up = KeyInput(type: .keyUp, keyCode: 49, timestamp: 1_100_000_000, text: " ")

        var swallowed = try await self.routeOffTheMainThread([down], on: manager).swallowed
        XCTAssertEqual(swallowed, [true])

        tap.mainThread.stall()
        swallowed = try await self.routeOffTheMainThread([letter], on: manager).swallowed
        XCTAssertEqual(swallowed, [false])
        XCTAssertEqual(tap.stalls.value.count, 1, "With Space held every key is consulted, so the letter waited")

        tap.mainThread.catchUp()
        XCTAssertEqual(world.replays, SpaceReplay.nowhere)
        XCTAssertTrue(asr.isDictationMuted, "Typing does not release the mute")

        // The main thread answers again. The release unmutes and has no Space left to type.
        swallowed = try await self.routeOffTheMainThread([up], on: manager).swallowed
        XCTAssertEqual(swallowed, [true])
        XCTAssertFalse(asr.isDictationMuted)
        XCTAssertEqual(world.replays, SpaceReplay.nowhere)
    }

    /// The consult of the Space key-down itself runs out of time, so that Space is typed by
    /// being passed on. Its late handler still starts the mute, and the release must not type
    /// a second Space.
    @MainActor
    func testSpacePassedOnWhenItsConsultRanOutIsNotTypedAgainOnRelease() async throws {
        self.useQuietSettings()
        SettingsStore.shared.holdSpaceToMute = true
        let tap = ScriptedTap()
        let asr = ASRService()
        defer { asr.isRunning = false }
        let world = ManagerWorld()
        let manager = self.makeManager(asr: asr, world: world, primary: [HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])], gate: tap.gate)
        asr.isRunning = true
        let down = KeyInput(type: .keyDown, keyCode: 49, timestamp: 1_000_000_000, text: " ")
        let up = KeyInput(type: .keyUp, keyCode: 49, timestamp: 1_100_000_000, text: " ")

        tap.mainThread.stall()
        var swallowed = try await self.routeOffTheMainThread([down], on: manager).swallowed
        XCTAssertEqual(swallowed, [false])
        XCTAssertFalse(asr.isDictationMuted)

        tap.mainThread.catchUp()
        XCTAssertTrue(asr.isDictationMuted, "Late, but not stale: the handler still starts the mute")

        swallowed = try await self.routeOffTheMainThread([up], on: manager).swallowed
        XCTAssertEqual(swallowed, [true])
        XCTAssertFalse(asr.isDictationMuted)
        XCTAssertEqual(world.replays, [], "That Space reached the application when it was passed on")
    }

    // MARK: - Fixtures

    private struct Configuration {
        let name: String
        let shortcuts: [HotkeyShortcut]
        /// The key codes whose key-down and key-up these shortcuts can swallow.
        let keyCodes: Set<UInt16>
        /// The modifier key codes whose flags-changed event they can swallow.
        let modifierKeyCodes: Set<UInt16>
    }

    @MainActor
    private static var configurations: [Configuration] {
        let chord = HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])
        let rightOption = HotkeyShortcut(keyCode: 61, modifierFlags: [])
        let flagOnly = HotkeyShortcut(keyCode: 58, modifierFlags: [.command])
        return [
            Configuration(name: "no shortcut", shortcuts: [], keyCodes: [], modifierKeyCodes: []),
            Configuration(name: "Ctrl+Cmd+D", shortcuts: [chord], keyCodes: [2], modifierKeyCodes: []),
            Configuration(name: "Right Option", shortcuts: [rightOption], keyCodes: [61], modifierKeyCodes: [61]),
            Configuration(
                name: "captured Left Option",
                shortcuts: [HotkeyShortcut(keyCode: 58, modifierFlags: [], modifierKeyCodes: [58])],
                keyCodes: [58],
                modifierKeyCodes: [58]
            ),
            Configuration(name: "fn", shortcuts: [HotkeyShortcut(keyCode: 63, modifierFlags: [])], keyCodes: [63], modifierKeyCodes: [63]),
            Configuration(
                name: "Left Cmd and Left Ctrl together",
                shortcuts: [HotkeyShortcut(keyCode: 59, modifierFlags: [], modifierKeyCodes: [59, 55])],
                keyCodes: [55],
                modifierKeyCodes: [55, 59]
            ),
            Configuration(name: "flag-only Cmd+Option", shortcuts: [flagOnly], keyCodes: [58], modifierKeyCodes: [54, 55, 58, 61]),
            Configuration(name: "bare F5", shortcuts: [HotkeyShortcut(keyCode: 96, modifierFlags: [])], keyCodes: [96], modifierKeyCodes: []),
            Configuration(
                name: "bare O and bare Space, which never record",
                shortcuts: [HotkeyShortcut(keyCode: 31, modifierFlags: []), HotkeyShortcut(keyCode: 49, modifierFlags: [])],
                keyCodes: [],
                modifierKeyCodes: []
            ),
            Configuration(name: "Option+Space", shortcuts: [HotkeyShortcut(keyCode: 49, modifierFlags: [.option])], keyCodes: [49], modifierKeyCodes: []),
            Configuration(
                name: "mouse button, Right Cmd and Shift+F",
                shortcuts: [
                    HotkeyShortcut(mouseButton: 3, modifierFlags: []),
                    HotkeyShortcut(keyCode: 54, modifierFlags: []),
                    HotkeyShortcut(keyCode: 3, modifierFlags: [.shift]),
                ],
                keyCodes: [3, 54],
                modifierKeyCodes: [54]
            ),
            Configuration(
                // The device-side bit from IOKit's IOLLEvent.h makes the chord match the right Command key only.
                name: "Right Cmd+M, side-specific",
                shortcuts: [HotkeyShortcut(keyCode: 46, modifierFlags: NSEvent.ModifierFlags.command.union(.init(rawValue: 0x10)))],
                keyCodes: [46],
                modifierKeyCodes: []
            ),
            Configuration(
                name: "Right Option, Ctrl+Cmd+D and flag-only Cmd+Option",
                shortcuts: [rightOption, chord, flagOnly],
                keyCodes: [2, 58, 61],
                modifierKeyCodes: [54, 55, 58, 61]
            ),
        ]
    }

    private struct SettingsProfile {
        let name: String
        let cancel: HotkeyShortcut?
        let pasteLast: HotkeyShortcut?
        let isPasteLastEnabled: Bool

        var boundShortcuts: [HotkeyShortcut] {
            [self.cancel, self.pasteLast].compactMap { $0 }
        }

        /// The shortcuts the handler acts on.
        var activeShortcuts: [HotkeyShortcut] {
            [self.cancel, self.isPasteLastEnabled ? self.pasteLast : nil].compactMap { $0 }
        }
    }

    /// Chords nobody presses by accident: a second copy of the debug app reads the same settings.
    @MainActor
    private static var settingsProfiles: [SettingsProfile] {
        let pasteChord = HotkeyShortcut(keyCode: 9, modifierFlags: [.control, .option])
        return [
            SettingsProfile(name: "Escape cancels, paste-last bound but off", cancel: HotkeyShortcut(keyCode: 53, modifierFlags: []), pasteLast: pasteChord, isPasteLastEnabled: false),
            SettingsProfile(
                name: "Ctrl+Shift+F17 cancels, Ctrl+Option+V pastes",
                cancel: HotkeyShortcut(keyCode: 64, modifierFlags: [.control, .shift]),
                pasteLast: pasteChord,
                isPasteLastEnabled: true
            ),
            SettingsProfile(name: "no cancel, bare F19 pastes", cancel: nil, pasteLast: HotkeyShortcut(keyCode: 80, modifierFlags: []), isPasteLastEnabled: true),
        ]
    }

    private struct Scenario {
        let name: String
        var mode = HotkeyActivationMode.toggle
        var isRecording = false
        var holdSpaceToMute = false
        var isDictationMode = true
        var cancelResult = GlobalHotkeyManager.CancelHandlingResult.unhandled
        /// The settings profile of the first configuration; the others follow in turn.
        var settingsOffset = 0
    }

    private struct TapRun {
        /// Which events came back swallowed.
        let swallowed: [Bool]
        /// False when a call took so long that its consult may have run out of time.
        let wasAnsweredInTime: Bool
    }

    private struct Tally {
        var passedOnUnasked = 0
        var consulted = 0
        var swallowed = 0
        var violations: [String] = []

        var report: String {
            "\(self.violations.count) event(s) broke the rule:\n" + self.violations.prefix(12).joined(separator: "\n")
        }
    }

    private struct KeyInput: CustomStringConvertible {
        var type: CGEventType
        var keyCode: UInt16
        var flags: CGEventFlags = []
        var isRepeat = false
        var timestamp: UInt64?
        var text: String?

        func makeEvent() throws -> CGEvent {
            let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: self.keyCode, keyDown: self.type == .keyDown))
            event.type = self.type
            // Explicit, so a key held on the real keyboard during the run changes nothing.
            event.flags = self.flags
            event.setIntegerValueField(.keyboardEventAutorepeat, value: self.isRepeat ? 1 : 0)
            if let timestamp = self.timestamp {
                event.timestamp = timestamp
            }
            if let text = self.text {
                let characters = Array(text.utf16)
                event.keyboardSetUnicodeString(stringLength: characters.count, unicodeString: characters)
            }
            return event
        }

        var description: String {
            let name: String
            switch self.type {
            case .keyDown: name = self.isRepeat ? "repeated key-down" : "key-down"
            case .keyUp: name = "key-up"
            case .flagsChanged: name = "flags-changed"
            default: name = "event type \(self.type.rawValue)"
            }
            return "\(name) of key \(self.keyCode) with flags 0x\(String(self.flags.rawValue, radix: 16))"
        }
    }

    // MARK: - Helpers

    /// Sweeps every configuration in one manager state and collects each event that the
    /// snapshot passed on unasked although the handler swallowed it or posted around it.
    @MainActor
    private func assertNothingPassedOnUnaskedIsSwallowed(in scenario: Scenario, file: StaticString = #filePath, line: UInt = #line) throws {
        let asr = ASRService()
        defer { asr.isRunning = false }
        let profiles = Self.settingsProfiles
        var tally = Tally()

        for (index, configuration) in Self.configurations.enumerated() {
            let profile = profiles[(index + scenario.settingsOffset) % profiles.count]
            self.apply(profile)
            SettingsStore.shared.holdSpaceToMute = scenario.holdSpaceToMute
            let world = ManagerWorld()
            world.isDictationMode = scenario.isDictationMode
            world.cancelResult = scenario.cancelResult
            let manager = self.makeManager(asr: asr, world: world, primary: configuration.shortcuts, mode: scenario.mode)
            // Only now, so the snapshot has to follow the dictation as it starts.
            asr.isRunning = scenario.isRecording

            let shortcuts = configuration.shortcuts + profile.activeShortcuts
            let context = "\(scenario.name) | \(configuration.name) | \(profile.name)"
            let swallowedBefore = tally.swallowed
            for input in self.gestures(for: shortcuts) + self.sweep(for: shortcuts) {
                try self.play(input, on: manager, world: world, tally: &tally, context: context)
            }
            if !configuration.keyCodes.isEmpty {
                XCTAssertGreaterThan(tally.swallowed, swallowedBefore, "\(context): the sweep never reached its shortcut", file: file, line: line)
            }
            asr.isRunning = false
        }

        XCTAssertTrue(tally.violations.isEmpty, tally.report, file: file, line: line)
        XCTAssertGreaterThan(tally.swallowed, 0, "The sweep has to reach the handler's swallow paths", file: file, line: line)
        XCTAssertGreaterThan(tally.passedOnUnasked, tally.consulted, "Most keys are ordinary input and must not be consulted", file: file, line: line)
    }

    /// Routes `input` as the tap thread would, then hands it to the real handler. An event the
    /// snapshot passed on unasked has to come back unchanged, with nothing posted around it.
    @MainActor
    @discardableResult
    private func play(
        _ input: KeyInput,
        on manager: GlobalHotkeyManager,
        world: ManagerWorld,
        tally: inout Tally,
        context: @autoclosure () -> String
    ) throws -> Bool {
        let event = try input.makeEvent()
        let needsConsult = manager.keyTapRouting.current.needsConsult(type: input.type, keyCode: input.keyCode)
        let replaysBefore = world.replayedWith.count
        let result = manager.handleKeyEvent(type: input.type, event: event)
        let isSwallowed = result == nil
        let cameBackUnchanged = withExtendedLifetime(event) { result?.takeUnretainedValue() === event }

        guard !needsConsult else {
            tally.consulted += 1
            tally.swallowed += isSwallowed ? 1 : 0
            return isSwallowed
        }
        tally.passedOnUnasked += 1
        if isSwallowed {
            tally.violations.append("\(context()): the handler swallowed a \(input)")
        } else if !cameBackUnchanged {
            tally.violations.append("\(context()): the handler replaced a \(input)")
        } else if world.replayedWith.count != replaysBefore {
            tally.violations.append("\(context()): the handler posted through the tap proxy for a \(input)")
        }
        return isSwallowed
    }

    /// Hands `input` to the handler as the main-thread path of the tap does. True when it was swallowed.
    @MainActor
    private func handle(_ input: KeyInput, on manager: GlobalHotkeyManager, proxy: CGEventTapProxy? = nil) throws -> Bool {
        let event = try input.makeEvent()
        return withExtendedLifetime(event) {
            manager.handleKeyEvent(type: input.type, event: event, proxy: proxy) == nil
        }
    }

    /// The same with the lease the tap thread made for the event, which may have ended.
    @MainActor
    private func handle(_ input: KeyInput, on manager: GlobalHotkeyManager, lease: HotkeyTapProxyLease?) throws -> Bool {
        let event = try input.makeEvent()
        return withExtendedLifetime(event) {
            manager.handleKeyEvent(type: input.type, event: event, proxyLease: lease) == nil
        }
    }

    /// Longer than a press keeps its meaning.
    @MainActor
    private static var staleWait: TimeInterval {
        GlobalHotkeyManager.stalePressAge + 1
    }

    /// Hands `input` to the handler as the tap thread's delivery does, `waited` seconds after
    /// the tap thread took it in. True when it was swallowed.
    @MainActor
    private func handle(_ input: KeyInput, on manager: GlobalHotkeyManager, waited: TimeInterval, lease: HotkeyTapProxyLease? = nil) throws -> Bool {
        let event = try input.makeEvent()
        return withExtendedLifetime(event) {
            manager.handleKeyEvent(type: input.type, event: event, proxyLease: lease, tapReceivedAt: DispatchTime.now() - waited) == nil
        }
    }

    /// Lets real time pass until `deadline` on the clock staleness is measured with. The main
    /// thread stays free meanwhile.
    @MainActor
    private func waitUntil(_ deadline: DispatchTime) async {
        while DispatchTime.now() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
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

    /// Calls the tap-thread entry point on the main thread itself. Only an event that needs no
    /// answer comes back from there without waiting out the budget, so anything else fails here.
    /// True when the event came back unchanged.
    @MainActor
    private func routeUnasked(_ input: KeyInput, on manager: GlobalHotkeyManager, file: StaticString = #filePath, line: UInt = #line) throws -> Bool {
        let proxy = try XCTUnwrap(Self.tapProxy)
        let event = try input.makeEvent()
        guard !manager.keyTapRouting.current.needsConsult(type: input.type, keyCode: input.keyCode) else {
            XCTFail("A \(input) would be consulted", file: file, line: line)
            return false
        }
        let result = manager.routeKeyEventFromTapThread(type: input.type, event: event, proxy: proxy)
        return withExtendedLifetime(event) { result?.takeUnretainedValue() === event }
    }

    /// Plays `inputs` through the tap-thread entry point from another thread, as the tap does,
    /// while the main thread is free to answer.
    @MainActor
    private func routeOffTheMainThread(_ inputs: [KeyInput], on manager: GlobalHotkeyManager) async throws -> TapRun {
        // Both go to the one other thread and are not touched here again.
        nonisolated(unsafe) let proxy = try XCTUnwrap(Self.tapProxy)
        nonisolated(unsafe) let events = try inputs.map { try ($0.type, $0.makeEvent()) }
        return await withCheckedContinuation { (continuation: CheckedContinuation<TapRun, Never>) in
            Thread.detachNewThread {
                var swallowed: [Bool] = []
                var slowestCall: TimeInterval = 0
                for (type, event) in events {
                    let started = DispatchTime.now().uptimeNanoseconds
                    swallowed.append(manager.routeKeyEventFromTapThread(type: type, event: event, proxy: proxy) == nil)
                    slowestCall = max(slowestCall, TimeInterval(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000)
                }
                // A consult that ran out of time took at least the whole budget.
                continuation.resume(returning: TapRun(
                    swallowed: swallowed,
                    wasAnsweredInTime: slowestCall < HotkeyTapConsultGate.consultBudget * 0.8
                ))
            }
        }
    }

    /// The manager's gate waits 250 ms for the real main thread. A test host that is busy for
    /// longer makes it pass the event on, which is what it is for and not what these tests are
    /// about. `attempt` returns false for such a run and is repeated with a fresh manager.
    @MainActor
    private func whileTheMainThreadAnswers(file: StaticString = #filePath, line: UInt = #line, _ attempt: () async throws -> Bool) async throws {
        var attemptsLeft = 5
        while attemptsLeft > 0 {
            if try await attempt() {
                return
            }
            attemptsLeft -= 1
        }
        XCTFail("The main thread never answered within the consult budget", file: file, line: line)
    }

    /// Returns once everything that was queued on the main thread before the call has run.
    @MainActor
    private func mainThreadTurn() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    /// Lets queued recording actions run to their end.
    @MainActor
    private func settle() async {
        for _ in 0..<10 {
            await self.mainThreadTurn()
        }
    }

    /// `gate` stands in for the manager's own, which waits for the real main thread.
    @MainActor
    private func makeManager(
        asr: ASRService,
        world: ManagerWorld,
        primary: [HotkeyShortcut],
        mode: HotkeyActivationMode = .toggle,
        gate: HotkeyTapConsultGate? = nil
    ) -> GlobalHotkeyManager {
        let manager = GlobalHotkeyManager(
            asrService: asr,
            primaryShortcuts: primary,
            startRecordingCallback: { world.starts += 1 },
            dictationModeCallback: { world.starts += 1 },
            stopAndProcessCallback: { _ in
                world.stops += 1
                asr.isRunning = false
            },
            isDictateRecordingProvider: { world.isDictationMode },
            isShortcutCaptureActiveProvider: { world.isCapturingShortcut },
            shortcutCaptureHandler: { _ in
                world.capturedKeys += 1
                return nil
            },
            isSessionLockedProvider: { false },
            keyTapGate: gate ?? HotkeyTapConsultGate()
        )
        manager.setHotkeyMode(mode)
        manager.setCancelCallback {
            world.cancels += 1
            // An unhandled cancel during a recording would stop the real ASR service.
            return asr.isRunning && world.cancelResult == .unhandled ? .cancelled : world.cancelResult
        }
        manager.setPasteLastTranscriptionCallback { world.pastes += 1 }
        manager.holdToMuteChecksPhysicalKeyState = false
        manager.holdToMuteSpaceTap.contextProvider = {
            HoldToMuteSpaceTap.Context(pid: 100, leftClicks: 0, rightClicks: 0, otherClicks: 0)
        }
        manager.holdToMuteSpaceTap.postEvent = { proxy, event in
            world.replayedWith.append(proxy)
            world.replays.append(SpaceReplay(type: event.type, usedProxy: proxy != nil, isMarked: GlobalHotkeyManager.isSynthesizedTypingEvent(event)))
            world.replayedEvents.append(event)
        }
        return manager
    }

    @MainActor
    private func apply(_ profile: SettingsProfile) {
        let settings = SettingsStore.shared
        settings.cancelRecordingHotkeyShortcut = profile.cancel
        settings.pasteLastTranscriptionHotkeyShortcut = profile.pasteLast
        settings.pasteLastTranscriptionShortcutEnabled = profile.isPasteLastEnabled
    }

    /// Escape cancels, paste-last is bound but off, hold-to-mute is off.
    @MainActor
    private func useQuietSettings() {
        self.apply(Self.settingsProfiles[0])
        SettingsStore.shared.holdSpaceToMute = false
    }

    @MainActor
    private static func eventFlags(_ flags: NSEvent.ModifierFlags) -> CGEventFlags {
        CGEventFlags(rawValue: UInt64(flags.intersection(HotkeyShortcut.relevantModifierMask).rawValue))
    }

    /// How a person presses the shortcut: its modifiers go down one by one, then the key with
    /// one repeat, then everything is released in reverse. `interruption` is typed while it is held.
    @MainActor
    private func press(_ shortcut: HotkeyShortcut, interruptedBy interruption: [KeyInput] = []) -> [KeyInput] {
        guard !shortcut.isMouseShortcut else { return [] }
        let flagKeys = Self.modifierFamilies.filter { shortcut.relevantModifierFlags.contains($0.flag) }.map(\.leftKey)
        let explicitKeys = shortcut.normalizedModifierKeyCodes
        let modifierKeys: [UInt16]
        if !shortcut.isModifierOnlyShortcut {
            modifierKeys = flagKeys
        } else if explicitKeys.isEmpty {
            modifierKeys = flagKeys + [shortcut.keyCode]
        } else {
            modifierKeys = explicitKeys
        }

        var inputs: [KeyInput] = []
        var held = NSEvent.ModifierFlags()
        for keyCode in modifierKeys {
            held.formUnion(HotkeyShortcut.modifierFlag(forKeyCode: keyCode) ?? [])
            inputs.append(KeyInput(type: .flagsChanged, keyCode: keyCode, flags: Self.eventFlags(held)))
        }
        let heldFlags = Self.eventFlags(held)
        if !shortcut.isModifierOnlyShortcut {
            inputs.append(KeyInput(type: .keyDown, keyCode: shortcut.keyCode, flags: heldFlags))
            inputs.append(KeyInput(type: .keyDown, keyCode: shortcut.keyCode, flags: heldFlags, isRepeat: true))
        }
        for var input in interruption {
            input.flags = heldFlags
            inputs.append(input)
        }
        if !shortcut.isModifierOnlyShortcut {
            inputs.append(KeyInput(type: .keyUp, keyCode: shortcut.keyCode, flags: heldFlags))
        }
        for keyCode in modifierKeys.reversed() {
            held.subtract(HotkeyShortcut.modifierFlag(forKeyCode: keyCode) ?? [])
            inputs.append(KeyInput(type: .flagsChanged, keyCode: keyCode, flags: Self.eventFlags(held)))
        }
        return inputs
    }

    /// Each shortcut pressed cleanly and with a letter typed while it is held, then Space as a
    /// quick tap, with Shift, and held across the next letter and a modifier change.
    @MainActor
    private func gestures(for shortcuts: [HotkeyShortcut]) -> [KeyInput] {
        let letter = [KeyInput(type: .keyDown, keyCode: 0), KeyInput(type: .keyUp, keyCode: 0)]
        var inputs: [KeyInput] = []
        for shortcut in shortcuts {
            inputs += self.press(shortcut)
            inputs += self.press(shortcut, interruptedBy: letter)
        }
        inputs += [
            KeyInput(type: .keyDown, keyCode: 49, timestamp: 1_000_000_000, text: " "),
            KeyInput(type: .keyUp, keyCode: 49, timestamp: 1_100_000_000, text: " "),
            KeyInput(type: .keyDown, keyCode: 49, flags: .maskShift),
            KeyInput(type: .keyUp, keyCode: 49, flags: .maskShift),
            KeyInput(type: .keyDown, keyCode: 49, timestamp: 2_000_000_000, text: " "),
            KeyInput(type: .keyDown, keyCode: 11, timestamp: 2_050_000_000, text: "b"),
            KeyInput(type: .keyDown, keyCode: 49, isRepeat: true, timestamp: 2_060_000_000, text: " "),
            KeyInput(type: .flagsChanged, keyCode: 56, flags: .maskShift),
            KeyInput(type: .keyUp, keyCode: 11, flags: .maskShift),
            KeyInput(type: .flagsChanged, keyCode: 56),
            KeyInput(type: .keyUp, keyCode: 49, timestamp: 2_400_000_000, text: " "),
        ]
        return inputs
    }

    /// Every key code as key-down, repeat, key-up and modifier change, under every combination
    /// of modifiers and under the exact flags of each shortcut.
    @MainActor
    private func sweep(for shortcuts: [HotkeyShortcut]) -> [KeyInput] {
        // A side-specific shortcut only matches with its side bits, which the combinations lack.
        let exactFlags = shortcuts.filter { !$0.isMouseShortcut }.map { CGEventFlags(rawValue: UInt64($0.modifierFlags.rawValue)) }
        var covered: Set<UInt64> = []
        var inputs: [KeyInput] = []
        for flags in Self.modifierCombinations + exactFlags where covered.insert(flags.rawValue).inserted {
            for keyCode in Self.allKeyCodes {
                inputs.append(KeyInput(type: .keyDown, keyCode: keyCode, flags: flags))
                inputs.append(KeyInput(type: .keyDown, keyCode: keyCode, flags: flags, isRepeat: true))
                inputs.append(KeyInput(type: .keyUp, keyCode: keyCode, flags: flags))
                inputs.append(KeyInput(type: .flagsChanged, keyCode: keyCode, flags: flags))
                // A modifier that went down comes up again before the next key.
                if !flags.isEmpty, HotkeyShortcut.modifierFlag(forKeyCode: keyCode) != nil {
                    inputs.append(KeyInput(type: .flagsChanged, keyCode: keyCode))
                }
            }
        }
        return inputs
    }
}

/// What the app around the manager reports to it. The tests change it as the app would.
@MainActor
private final class ManagerWorld {
    var isDictationMode = true
    var isCapturingShortcut = false
    var cancelResult = GlobalHotkeyManager.CancelHandlingResult.unhandled
    var starts = 0
    /// Recordings stopped and handed on for transcription.
    var stops = 0
    var pastes = 0
    /// Times the cancel shortcut reached the application.
    var cancels = 0
    /// Keys the shortcut recorder was offered.
    var capturedKeys = 0
    /// The proxy each replayed Space event was posted with.
    var replayedWith: [CGEventTapProxy?] = []
    /// The same posts by what decides where each one goes.
    var replays: [SpaceReplay] = []
    var replayedEvents: [CGEvent] = []
}

/// One event handed to the Space replay's post hook.
private struct SpaceReplay: Equatable {
    let type: CGEventType
    let usedProxy: Bool
    /// Marked as our own typing, which is what lets an event without a proxy into the session.
    let isMarked: Bool

    /// Key-down and key-up, out through the proxy of a callback that is still running.
    static let throughTheProxy = SpaceReplay.pair(usedProxy: true, isMarked: false)
    /// Posted into the session after the callback returned.
    static let throughTheSession = SpaceReplay.pair(usedProxy: false, isMarked: true)
    /// No proxy and no mark: the default post does nothing with these.
    static let nowhere = SpaceReplay.pair(usedProxy: false, isMarked: false)

    private static func pair(usedProxy: Bool, isMarked: Bool) -> [SpaceReplay] {
        [
            SpaceReplay(type: .keyDown, usedProxy: usedProxy, isMarked: isMarked),
            SpaceReplay(type: .keyUp, usedProxy: usedProxy, isMarked: isMarked),
        ]
    }
}

/// An injected gate with a short budget over a main thread the test can stall.
private struct ScriptedTap {
    static let budget: TimeInterval = 0.03

    let mainThread = ScriptedMainQueue()
    let stalls = Locked<[HotkeyTapConsultGate.StallEvent]>([])
    let gate: HotkeyTapConsultGate

    init() {
        let mainThread = self.mainThread
        let stalls = self.stalls
        self.gate = HotkeyTapConsultGate(
            budget: Self.budget,
            enqueue: { mainThread.enqueue($0) },
            // Runs with the gate's lock held, so it must not ask the gate anything.
            onStall: { event in stalls.update { $0.append(event) } }
        )
    }
}

/// The main thread's queue as the injected gate sees it. The handlers always run on the real
/// main thread, as the manager requires. While it answers, a block has run there by the time
/// `enqueue` returns. While it is stalled the blocks wait until the test lets them run.
private final class ScriptedMainQueue: @unchecked Sendable {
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
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.sync(execute: block)
        }
    }

    func stall() {
        self.lock.lock()
        self.isStalled = true
        self.lock.unlock()
    }

    /// Runs everything that waits, in order, and answers at once from then on.
    @MainActor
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

/// SplitMix64, so the sessions are the same on every run.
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
