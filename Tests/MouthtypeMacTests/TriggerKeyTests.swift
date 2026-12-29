import Carbon.HIToolbox
import CoreGraphics
import Foundation
import MouthtypeCore
import MouthtypeTestSupport
import Testing
@testable import MouthtypeMac

@MainActor @Suite struct TriggerKeyTests {
    /// What can press. `shortcut` is Fn with the taps up, and ⌘D as a held hot key without Accessibility.
    enum Presser: CaseIterable, Sendable { case shortcut, mouse, key }

    private nonisolated static let fn = CGEventFlags.maskSecondaryFn.rawValue
    private nonisolated static let command = CGEventFlags.maskCommand.rawValue
    private nonisolated static let shift = CGEventFlags.maskShift.rawValue
    private nonisolated static let commandD = DictationShortcut(keyCode: 2, modifiers: command, keyName: "D")
    private nonisolated static let bareF13 = DictationShortcut(keyCode: 105, keyName: "F13")
    private nonisolated static let f13 = GlobalShortcuts.Shortcut(keyCode: kVK_F13, modifiers: 0)
    private nonisolated static let f14 = GlobalShortcuts.Shortcut(keyCode: kVK_F14, modifiers: 0)

    /// The service over fake taps and fake hot keys, so nothing real is registered or read.
    private final class Rig {
        let system = UntrustedSystem()
        let keys = FakeHotKeys()
        let escape = FakeHotKeys()
        let trigger = FakeHotKeys()
        var time: UInt64 = 1_000_000_000
        /// What each key-state probe was told to leave out.
        var probes: [[UInt16]] = []
        /// What a key-state probe would find down.
        var keysDown: Set<UInt16> = []
        private var marked = false
        private(set) var service: HotkeyService!
        private let source: HotkeySource
        private var seen: [HotkeyEvent] = []
        private var reader: Task<Void, Never>?

        @MainActor init(_ source: HotkeySource?, trusted: Bool, mode: RecordingMode, refused: Bool, triggerKey: TriggerKey) throws {
            self.source = source ?? (trusted ? .fnFlag : .shortcut(TriggerKeyTests.commandD))
            system.isProcessTrusted = trusted
            trigger.refuses = refused
            service = HotkeyService(
                options: .init(source: self.source, configuration: .init(recordingMode: mode), mouseTrigger: .middle, triggerKey: triggerKey),
                otherKeysHeld: { [unowned self] excluded in
                    probes.append(excluded)
                    return !keysDown.subtracting(excluded).isEmpty
                },
                system: system, keys: keys, escapeKeys: escape, triggerKeys: trigger, now: { [unowned self] in time })
            reader = Task { [weak self, events = service.events] in
                for await event in events { self?.seen.append(event) }
            }
            try service.start()
        }

        /// Whether the take is still being listened for: the key tap with the taps up, Esc held without them.
        @MainActor var recording: Bool { system.isProcessTrusted ? service.keyTapInstalled : !escape.shortcuts.isEmpty }

        @MainActor func wait(_ seconds: Double) { time += UInt64(seconds * 1_000_000_000) }

        @MainActor func down(_ presser: Presser) async { await set(presser, down: true) }
        @MainActor func up(_ presser: Presser) async { await set(presser, down: false) }

        /// A press too short to count as a hold.
        @MainActor func tap(_ presser: Presser) async {
            await down(presser)
            wait(0.05)
            await up(presser)
        }

        /// Puts a sample in the taps' stream without handling it yet.
        @MainActor func queue(_ kind: TapSample.Kind, _ keyCode: UInt16, flags: UInt64 = 0, userData: Int64 = 0) {
            let sample = TapSample(kind: kind, keyCode: keyCode, flags: flags, timestamp: time, userData: userData)
            service.tapContext(for: .flags).sink.yield(.sample(.flags, sample))
        }

        /// Returns once everything in the stream has been handled, told by a stamped sample put at its end.
        @MainActor func drain() async {
            guard system.isProcessTrusted else { return }
            marked = false
            service.sampleObserver = { [unowned self] sample in if sample.userData == SyntheticEvents.stamp { marked = true } }
            queue(.keyUp, 0, userData: SyntheticEvents.stamp)
            await pollUntil { marked }
        }

        @MainActor private func set(_ presser: Presser, down: Bool) async {
            switch presser {
            case .mouse: service.process(mouse: MouseSample(isDown: down, flags: 0, timestamp: time))
            case .key:
                down ? trigger.press() : trigger.release()
                await drain()
            case .shortcut:
                guard system.isProcessTrusted else { return down ? keys.press() : keys.release() }
                switch source {
                case .fnFlag: send(.flagsChanged, 63, flags: down ? TriggerKeyTests.fn : 0)
                case .remapped(let code): send(down ? .keyDown : .keyUp, code)
                case .shortcut(let shortcut): send(down ? .keyDown : .keyUp, shortcut.keyCode, flags: shortcut.modifiers)
                }
            }
        }

        /// One sample as a tap delivers it.
        @MainActor func send(_ kind: TapSample.Kind, _ keyCode: UInt16, flags: UInt64 = 0) {
            service.process(TapSample(kind: kind, keyCode: keyCode, flags: flags, timestamp: time))
        }

        /// Shift going down or up while the shortcut stays held.
        @MainActor func shiftKey(down: Bool) {
            let held = source == .fnFlag ? TriggerKeyTests.fn : 0
            send(.flagsChanged, 56, flags: held | (down ? TriggerKeyTests.shift : 0))
        }

        /// Everything reported since the last look, once at least `count` events are in.
        @MainActor func reported(_ count: Int) async -> [HotkeyEvent] {
            await pollUntil { seen.count >= count }
            for _ in 0..<20 { await Task.yield() }
            defer { seen = [] }
            return seen
        }

        /// As `reported`, by name.
        @MainActor func events(_ count: Int) async -> [String] {
            await reported(count).map { event -> String in
                switch event {
                case .pressed: "pressed"
                case .released: "released"
                case .locked: "locked"
                case .cancelled: "cancelled"
                case .discarded: "discarded"
                }
            }
        }
    }

    private func makeRig(
        _ source: HotkeySource? = nil, trusted: Bool = true, mode: RecordingMode = .hold, refused: Bool = false,
        triggerKey: TriggerKey = .f13
    ) throws -> Rig {
        try Rig(source, trusted: trusted, mode: mode, refused: refused, triggerKey: triggerKey)
    }

    // MARK: Setting

    @Test func theKeyIsOffByDefaultAndAnUnknownSavedValueIsOff() {
        let defaults = TestDefaults.make("TriggerKeyTests")
        #expect(TriggerKeyPreference.current(defaults) == TriggerKey.none)
        for value in ["f19", "F13", "f21", 105] as [Any] {
            defaults.set(value, forKey: TriggerKeyPreference.key)
            #expect(TriggerKeyPreference.current(defaults) == TriggerKey.none)
        }
        for key in TriggerKey.allCases {
            TriggerKeyPreference.set(key, in: defaults)
            #expect(TriggerKeyPreference.current(defaults) == key)
        }
    }

    @Test func theOfferedKeysAreF13ToF20WithoutTheRemapsF19() {
        #expect(TriggerKey.none.keyCode == nil)
        #expect(TriggerKey.allCases.compactMap(\.keyCode) == [105, 107, 113, 106, 64, 79, 90])
        for key in TriggerKey.allCases {
            if let code = key.keyCode { #expect(ShortcutKeyNames.name(for: code) == key.displayName) }
        }
    }

    @Test func theSettingsRowSaysWhyTheKeyIsNotListening() {
        let state = TestCell(TriggerKeyState.off)
        let defaults = TestDefaults.make("TriggerKeyRow")
        let model = SettingsModel(defaults: defaults, triggerKeyState: { state.value })
        state.value = .clash
        model.setTriggerKey(.f13)
        #expect(TriggerKeyPreference.current(defaults) == .f13)
        #expect(model.triggerKeyError == "Your dictation shortcut already uses F13.")
        state.value = .refused
        model.refreshTriggerKeyState()
        #expect(model.triggerKeyError == "macOS wouldn\u{2019}t give Mouthtype F13. Choose another key.")
        state.value = .listening
        model.refreshTriggerKeyState()
        #expect(model.triggerKeyError == nil)
    }

    // MARK: Recording behavior

    @Test(arguments: [true, false])
    func aHoldRecordsWhileTheTriggerKeyIsDown(trusted: Bool) async throws {
        let rig = try makeRig(trusted: trusted)
        defer { rig.service.stop() }
        #expect(rig.trigger.shortcuts == [Self.f13])
        #expect(rig.service.triggerKeyState == .listening)
        await rig.down(.key)
        #expect(rig.recording)
        rig.wait(1)
        await rig.up(.key)
        #expect(await rig.events(2) == ["pressed", "released"])
        #expect(rig.service.pressFromTriggerKey && !rig.service.pressFromMouse)
        #expect(rig.probes == (trusted ? [[105]] : []))
        if !trusted { #expect(rig.system.keyStateReads == 0 && rig.system.tapRoles.isEmpty) }
        rig.service.stop()
        #expect(rig.trigger.shortcuts.isEmpty)
        #expect(rig.service.triggerKeyState == .off)
    }

    @Test(arguments: [true, false])
    func twoQuickTapsOfTheTriggerKeyLockAndTheNextPressStops(trusted: Bool) async throws {
        let rig = try makeRig(trusted: trusted)
        defer { rig.service.stop() }
        await rig.tap(.key)
        rig.wait(0.1)
        await rig.tap(.key)
        #expect(await rig.events(4) == ["pressed", "discarded", "pressed", "locked"])
        rig.wait(1)
        await rig.tap(.key)
        #expect(await rig.events(1) == ["released"])
        #expect(!rig.recording)
    }

    @Test(arguments: [true, false])
    func inToggleModeThePressStartsAndTheNextOneStops(trusted: Bool) async throws {
        let rig = try makeRig(trusted: trusted, mode: .toggle)
        defer { rig.service.stop() }
        await rig.tap(.key)
        #expect(await rig.events(2) == ["pressed", "locked"])
        rig.wait(1)
        await rig.tap(.key)
        #expect(await rig.events(1) == ["released"])
        #expect(!rig.recording)
    }

    // MARK: One owner per hold

    @Test(arguments: Presser.allCases, Presser.allCases)
    func theFirstPressOwnsTheHold(first: Presser, second: Presser) async throws {
        guard first != second else { return }
        // Without Accessibility there's no mouse tap.
        for trusted in [true, false] where trusted || (first != .mouse && second != .mouse) {
            for ownerLetsGoFirst in [true, false] {
                let rig = try makeRig(trusted: trusted)
                defer { rig.service.stop() }
                await rig.down(first)
                rig.wait(0.5)
                await rig.down(second)
                if ownerLetsGoFirst {
                    await rig.up(first)
                    #expect(await rig.events(2) == ["pressed", "released"])
                    await rig.up(second)
                    #expect(await rig.events(0) == [])
                } else {
                    await rig.up(second)
                    #expect(await rig.events(1) == ["pressed"])
                    rig.wait(0.5)
                    await rig.up(first)
                    #expect(await rig.events(1) == ["released"])
                }
                #expect(!rig.recording)
            }
        }
    }

    @Test(arguments: Presser.allCases, Presser.allCases)
    func onlyTwoTapsOfOneSourceLock(first: Presser, second: Presser) async throws {
        let rig = try makeRig()
        defer { rig.service.stop() }
        await rig.tap(first)
        rig.wait(0.1)
        await rig.tap(second)
        #expect(await rig.events(4) == ["pressed", "discarded", "pressed", first == second ? "locked" : "discarded"])
    }

    @Test(arguments: [Presser.mouse, .key], [HotkeySource.fnFlag, .remapped(keyCode: 80)])
    func aShortcutHeldPastTheOwnersReleaseStartsNothing(owner: Presser, source: HotkeySource) async throws {
        let rig = try makeRig(source)
        defer { rig.service.stop() }
        await rig.down(owner)
        await rig.down(.shortcut)
        rig.wait(1)
        await rig.up(owner)
        #expect(await rig.events(2) == ["pressed", "released"])
        // Caps Lock changes the flags with the shortcut as it was, which would read as a fresh press. Shift comes after, since it
        // dirties the chord and would hide that.
        rig.send(.flagsChanged, 57, flags: source == .fnFlag ? Self.fn : 0)
        rig.shiftKey(down: true)
        rig.shiftKey(down: false)
        #expect(await rig.events(0) == [])
        await rig.up(.shortcut)
        #expect(await rig.events(0) == [])
        rig.wait(1)
        await rig.down(.shortcut)
        rig.wait(1)
        await rig.up(.shortcut)
        #expect(await rig.events(2) == ["pressed", "released"])
    }

    @Test(arguments: [Presser.mouse, .key])
    func shiftAndTheShortcutPlusALetterLeaveAButtonHoldAlone(owner: Presser) async throws {
        let rig = try makeRig()
        defer { rig.service.stop() }
        await rig.down(owner)
        rig.wait(0.05)
        rig.send(.flagsChanged, 56, flags: Self.shift)
        rig.send(.flagsChanged, 56)
        await rig.down(.shortcut)
        rig.send(.keyDown, 0, flags: Self.fn)
        rig.shiftKey(down: true)
        rig.shiftKey(down: false)
        await rig.up(.shortcut)
        #expect(await rig.events(1) == ["pressed"])
        rig.wait(1)
        await rig.up(owner)
        #expect(await rig.events(1) == ["released"])
    }

    @Test(arguments: Presser.allCases, Presser.allCases)
    func aPressOfAnySourceEndsALockedTake(starter: Presser, ender: Presser) async throws {
        for mode in [RecordingMode.hold, .toggle] {
            let rig = try makeRig(mode: mode)
            defer { rig.service.stop() }
            await rig.tap(starter)
            if mode == .hold {
                rig.wait(0.1)
                await rig.tap(starter)
                #expect(await rig.events(4) == ["pressed", "discarded", "pressed", "locked"])
            } else {
                #expect(await rig.events(2) == ["pressed", "locked"])
            }
            rig.wait(1)
            await rig.down(ender)
            #expect(await rig.events(1) == ["released"])
            rig.wait(1)
            await rig.up(ender)
            #expect(await rig.events(0) == [])
            rig.wait(1)
            await rig.down(ender)
            rig.wait(1)
            await rig.up(ender)
            #expect(await rig.events(2) == ["pressed", mode == .hold ? "released" : "locked"])
        }
    }

    @Test(arguments: Presser.allCases, Presser.allCases)
    func aToggledTakeEndsFromAnotherSourceWhileItsStarterIsStillDown(starter: Presser, ender: Presser) async throws {
        guard starter != ender else { return }
        let rig = try makeRig(mode: .toggle)
        defer { rig.service.stop() }
        await rig.down(starter)
        rig.wait(1)
        await rig.down(ender)
        #expect(await rig.events(3) == ["pressed", "locked", "released"])
        await rig.up(ender)
        await rig.up(starter)
        #expect(await rig.events(0) == [])
        #expect(!rig.recording)
    }

    @Test func aShortcutStillDownWhenItsLockIsEndedStartsNothing() async throws {
        let rig = try makeRig()
        defer { rig.service.stop() }
        await rig.down(.shortcut)
        rig.send(.keyDown, 49, flags: Self.fn)
        rig.wait(1)
        await rig.tap(.mouse)
        #expect(await rig.events(3) == ["pressed", "locked", "released"])
        rig.shiftKey(down: true)
        rig.shiftKey(down: false)
        await rig.up(.shortcut)
        #expect(await rig.events(0) == [])
    }

    // MARK: Lost releases

    @Test(arguments: [true, false])
    func aPressAfterALostReleaseEndsTheTakeAndStartsAnother(trusted: Bool) async throws {
        let rig = try makeRig(trusted: trusted)
        defer { rig.service.stop() }
        await rig.down(.key)
        rig.wait(1)
        await rig.down(.key)
        #expect(await rig.events(3) == ["pressed", "released", "pressed"])
        rig.wait(1)
        await rig.up(.key)
        #expect(await rig.events(1) == ["released"])
    }

    @Test(arguments: [true, false], [RecordingMode.hold, .toggle])
    func theEndOfItsTakeClearsATriggerKeyWhoseReleaseWasLost(trusted: Bool, mode: RecordingMode) async throws {
        let rig = try makeRig(trusted: trusted, mode: mode)
        defer { rig.service.stop() }
        let pressedAt = rig.time
        await rig.down(.key)
        rig.service.takeEnded(startedAt: pressedAt)
        #expect(!rig.recording)
        // A release that turns up late does nothing.
        await rig.up(.key)
        #expect(await rig.events(1) == (mode == .hold ? ["pressed"] : ["pressed", "locked"]))
        rig.wait(1)
        await rig.down(.shortcut)
        #expect(await rig.events(1) == (mode == .hold ? ["pressed"] : ["pressed", "locked"]))
    }

    @Test(arguments: [true, false])
    func theEndOfAnEarlierTakeLeavesTheTriggerKeysNewOneAlone(trusted: Bool) async throws {
        let rig = try makeRig(trusted: trusted)
        defer { rig.service.stop() }
        let first = rig.time
        await rig.down(.key)
        rig.wait(1)
        await rig.up(.key)
        rig.wait(1)
        await rig.down(.key)
        rig.service.takeEnded(startedAt: first)
        #expect(rig.recording)
        rig.wait(1)
        await rig.up(.key)
        #expect(await rig.events(4) == ["pressed", "released", "pressed", "released"])
    }

    @Test(arguments: [RecordingMode.hold, .toggle])
    func theEndOfItsTakeFreesFnFromAMouseHoldWhoseReleaseWasLost(mode: RecordingMode) async throws {
        let rig = try makeRig(mode: mode)
        defer { rig.service.stop() }
        let started = mode == .hold ? ["pressed"] : ["pressed", "locked"]
        let pressedAt = rig.time
        await rig.down(.mouse)
        rig.service.takeEnded(startedAt: pressedAt)
        #expect(!rig.recording)
        #expect(await rig.events(started.count) == started)
        rig.wait(1)
        await rig.down(.shortcut)
        #expect(await rig.events(started.count) == started)
        // A release that turns up late does nothing.
        await rig.up(.mouse)
        #expect(await rig.events(0) == [])
        #expect(rig.recording)
    }

    @Test func theEndOfAnEarlierTakeLeavesTheMouseButtonsNewOneAlone() async throws {
        let rig = try makeRig()
        defer { rig.service.stop() }
        let first = rig.time
        await rig.down(.mouse)
        rig.wait(1)
        await rig.up(.mouse)
        rig.wait(1)
        await rig.down(.mouse)
        rig.service.takeEnded(startedAt: first)
        #expect(rig.recording)
        // The button still owns the hold, so Fn adds nothing.
        await rig.tap(.shortcut)
        rig.wait(1)
        await rig.up(.mouse)
        #expect(await rig.events(4) == ["pressed", "released", "pressed", "released"])
    }

    // MARK: One order, and one press for each release

    @Test func anFnPressThatCameBeforeTheKeysReleaseLandsInTheHold() async throws {
        let rig = try makeRig()
        defer { rig.service.stop() }
        await rig.down(.key)
        rig.wait(1)
        rig.queue(.flagsChanged, 63, flags: Self.fn)
        rig.trigger.release()
        rig.queue(.flagsChanged, 63)
        await rig.drain()
        #expect(await rig.events(2) == ["pressed", "released"])
    }

    @Test func theKeysReleaseKeepsTheTimeItCame() async throws {
        let rig = try makeRig()
        defer { rig.service.stop() }
        await rig.down(.key)
        rig.wait(0.05)
        rig.trigger.release()
        rig.wait(1)
        await rig.drain()
        #expect(await rig.events(2) == ["pressed", "discarded"])
    }

    @Test func endingAnEarlierTakesLockLeavesTheNewOneLocked() async throws {
        let rig = try makeRig(mode: .toggle)
        defer { rig.service.stop() }
        let first = rig.time
        await rig.tap(.shortcut)
        rig.wait(1)
        await rig.tap(.shortcut)
        rig.wait(1)
        let second = rig.time
        await rig.tap(.shortcut)
        rig.service.releaseLock(startedAt: first)
        #expect(rig.service.holdsLockedTake)
        rig.service.releaseLock(startedAt: second)
        #expect(!rig.service.holdsLockedTake)
    }

    @Test(arguments: [false, true])
    func anOutsideTakesEndReleasesTheLockItTookOver(alreadyLocked: Bool) async throws {
        let rig = try makeRig(mode: .toggle)
        defer { rig.service.stop() }
        if alreadyLocked { await rig.tap(.key) }
        rig.wait(1)
        let outside = rig.time
        rig.service.adoptLockedRecording(startedAt: outside)
        rig.service.releaseLock(startedAt: outside)
        #expect(!rig.service.holdsLockedTake)
    }

    @Test func aLateReleaseLeavesTheNextTakesLatchAlone() async throws {
        let rig = try makeRig(mode: .toggle)
        defer { rig.service.stop() }
        await rig.down(.key)
        rig.wait(1)
        await rig.tap(.mouse)
        rig.wait(1)
        await rig.down(.shortcut)
        await rig.up(.key)
        rig.shiftKey(down: true)
        rig.shiftKey(down: false)
        #expect(await rig.events(5) == ["pressed", "locked", "released", "pressed", "locked"])
        #expect(rig.service.holdsLockedTake)
    }

    @Test func aLatchLeftByOneSourceDoesNotSwallowAnothersPress() async throws {
        let rig = try makeRig(mode: .toggle)
        defer { rig.service.stop() }
        await rig.down(.key)
        rig.service.releaseLock()
        rig.wait(1)
        await rig.tap(.mouse)
        #expect(await rig.events(4) == ["pressed", "locked", "pressed", "locked"])
        await rig.up(.key)
        #expect(await rig.events(0) == [])
        #expect(rig.service.holdsLockedTake)
    }

    @Test func aModifierShortcutStaysSpentUntilEveryKeyOfItIsUp() async throws {
        let rig = try makeRig(.shortcut(DictationShortcut(keyCode: 54, modifiers: Self.shift, keyName: "Right Command")))
        defer { rig.service.stop() }
        let both = Self.shift | Self.command
        await rig.down(.mouse)
        rig.send(.flagsChanged, 56, flags: Self.shift)
        rig.send(.flagsChanged, 54, flags: both)
        rig.wait(1)
        await rig.up(.mouse)
        #expect(await rig.events(2) == ["pressed", "released"])
        // Shift comes up and goes down again while Right Command stays down.
        rig.send(.flagsChanged, 56, flags: Self.command)
        rig.send(.flagsChanged, 56, flags: both)
        #expect(await rig.events(0) == [])
        rig.send(.flagsChanged, 56, flags: Self.command)
        rig.send(.flagsChanged, 54)
        rig.wait(1)
        rig.send(.flagsChanged, 56, flags: Self.shift)
        rig.send(.flagsChanged, 54, flags: both)
        rig.wait(1)
        rig.send(.flagsChanged, 54, flags: Self.shift)
        #expect(await rig.events(2) == ["pressed", "released"])
    }

    @Test(arguments: [Presser.mouse, .key], [HotkeySource.remapped(keyCode: 80), .shortcut(.init(keyCode: 2, modifiers: CGEventFlags.maskCommand.rawValue, keyName: "D"))])
    func theShortcutsKeyStillDownAfterSpaceDoesNotKeepAButtonFromStopping(presser: Presser, source: HotkeySource) async throws {
        let rig = try makeRig(source)
        defer { rig.service.stop() }
        await rig.down(.shortcut)
        rig.keysDown = source == .remapped(keyCode: 80) ? [80] : [2]
        rig.send(.keyDown, 49, flags: source == .remapped(keyCode: 80) ? 0 : Self.command)
        rig.wait(1)
        await rig.tap(presser)
        #expect(await rig.events(3) == ["pressed", "locked", "released"])
    }

    @Test(arguments: [Presser.mouse, .key])
    func withCapsLockAsTheShortcutAButtonsDoubleTapStillLocks(presser: Presser) async throws {
        let rig = try makeRig(.shortcut(DictationShortcut(keyCode: 57, keyName: "Caps Lock")))
        defer { rig.service.stop() }
        await rig.tap(presser)
        rig.wait(0.1)
        await rig.tap(presser)
        #expect(await rig.events(4) == ["pressed", "discarded", "pressed", "locked"])
        rig.wait(1)
        rig.send(.flagsChanged, 57)
        #expect(await rig.events(1) == ["released"])
        rig.wait(1)
        rig.send(.flagsChanged, 57)
        #expect(await rig.events(2) == ["pressed", "locked"])
    }

    @Test(arguments: [Presser.shortcut, .key], [CGEventFlags.maskCommand.rawValue, CGEventFlags.maskCommand.rawValue | CGEventFlags.maskAlternate.rawValue])
    func bareEscapeStillCancelsWhenTheShortcutIsOnEscape(presser: Presser, modifiers: UInt64) async throws {
        let rig = try makeRig(.shortcut(DictationShortcut(keyCode: 53, modifiers: modifiers, keyName: "Escape")), trusted: false)
        defer { rig.service.stop() }
        await rig.down(presser)
        #expect(rig.escape.shortcuts == [.init(keyCode: kVK_Escape, modifiers: 0)])
        rig.escape.press(modifiers: 0)
        #expect(await rig.events(2) == ["pressed", "cancelled"])
        #expect(rig.escape.shortcuts.isEmpty)
        await rig.up(presser)
        #expect(await rig.events(0) == [])
        rig.wait(1)
        await rig.down(presser)
        rig.wait(1)
        await rig.up(presser)
        #expect(await rig.events(2) == ["pressed", "released"])
    }

    @Test func aDoubleTapAndSpaceLockNameTheirTakesPress() async throws {
        let rig = try makeRig()
        defer { rig.service.stop() }
        await rig.tap(.shortcut)
        rig.wait(0.1)
        let secondTap = rig.time
        await rig.tap(.shortcut)
        #expect(await rig.reported(4).last == HotkeyEvent.locked(at: secondTap, trigger: .doubleTap))
        rig.wait(1)
        await rig.tap(.shortcut)
        #expect(await rig.events(1) == ["released"])
        rig.wait(1)
        let held = rig.time
        await rig.down(.shortcut)
        rig.wait(1)
        rig.send(.keyDown, 49, flags: Self.fn)
        #expect(await rig.reported(2) == [.pressed(at: held), .locked(at: held, trigger: .fnSpace)])
    }

    @Test func aLockAdoptedAgainStillAnswersOnlyToItsOwnTake() async throws {
        let rig = try makeRig(.shortcut(Self.commandD), mode: .toggle)
        defer { rig.service.stop() }
        let first = rig.time
        await rig.tap(.shortcut)
        rig.wait(1)
        await rig.tap(.shortcut)
        rig.wait(1)
        let second = rig.time
        await rig.tap(.shortcut)
        rig.system.isProcessTrusted = false
        rig.service.accessibilityChanged(false)
        // The first take's end arrives only now.
        rig.service.takeEnded(startedAt: first)
        rig.service.releaseLock(startedAt: first)
        #expect(rig.service.holdsLockedTake)
        rig.service.releaseLock(startedAt: second)
        #expect(!rig.service.holdsLockedTake)
    }

    @Test(arguments: [false, true])
    func aPressStillQueuedWhenItsKeyIsLetGoStartsNothing(restarted: Bool) async throws {
        let rig = try makeRig()
        defer { rig.service.stop() }
        // So the consumer is waiting on the stream, as it is in the app.
        await rig.drain()
        rig.trigger.press()
        if restarted {
            rig.service.stop()
            try rig.service.start()
        } else {
            rig.service.switchTriggerKey(.none)
        }
        await rig.drain()
        #expect(await rig.events(0) == [])
        #expect(!rig.recording)
    }

    @Test func aKeyChangedWhileDownLeavesNoLatchForTheNewOne() async throws {
        let rig = try makeRig(mode: .toggle)
        defer { rig.service.stop() }
        await rig.down(.key)
        rig.service.switchTriggerKey(.f14)
        #expect(rig.trigger.shortcuts == [Self.f14])
        #expect(rig.service.holdsLockedTake)
        // F13 comes up here. It's no longer registered, so nothing reports it.
        rig.service.releaseLock()
        rig.wait(1)
        await rig.down(.key)
        #expect(await rig.events(4) == ["pressed", "locked", "pressed", "locked"])
    }

    @Test func changingAKeyStillDownLeavesAnotherSourcesHoldAlone() async throws {
        let rig = try makeRig()
        defer { rig.service.stop() }
        await rig.down(.key)
        rig.send(.keyDown, 49)
        // The menu stops the take the key locked, with the key still down.
        rig.service.releaseLock()
        rig.wait(1)
        await rig.down(.shortcut)
        rig.wait(1)
        rig.service.switchTriggerKey(.f14)
        #expect(await rig.events(3) == ["pressed", "locked", "pressed"])
        #expect(rig.recording)
    }

    /// A stale press would read the new registration's held key as one whose release was lost.
    @Test func aPressQueuedBeforeTheTapsCameDownDoesntEndTheNextOne() async throws {
        let rig = try makeRig(.shortcut(Self.commandD))
        defer { rig.service.stop() }
        await rig.drain()
        rig.trigger.press()
        rig.system.isProcessTrusted = false
        rig.service.accessibilityChanged(false)
        // Handled at once, ahead of what the taps' consumer still has.
        rig.trigger.press()
        #expect(await rig.events(1) == ["pressed"])
        #expect(rig.recording)
    }

    @Test func tapsOfTwoDifferentTriggerKeysDontLock() async throws {
        let rig = try makeRig()
        defer { rig.service.stop() }
        await rig.tap(.key)
        rig.service.switchTriggerKey(.f14)
        rig.wait(0.1)
        await rig.tap(.key)
        #expect(await rig.events(4) == ["pressed", "discarded", "pressed", "discarded"])
    }

    @Test func aButtonStopsALockedTakeWhateverElseIsHeld() async throws {
        let rig = try makeRig(.shortcut(Self.commandD))
        defer { rig.service.stop() }
        await rig.down(.shortcut)
        rig.send(.keyDown, 49, flags: Self.command)
        rig.send(.keyUp, 49, flags: Self.command)
        rig.keysDown = [Self.commandD.keyCode]
        rig.wait(1)
        rig.service.process(mouse: MouseSample(isDown: true, flags: Self.command, timestamp: rig.time))
        #expect(await rig.events(3) == ["pressed", "locked", "released"])
    }

    @Test(arguments: [TriggerKey.f13, TriggerKey.none])
    func aButtonStartsNothingWhileTheShortcutsLetterIsBeingTyped(triggerKey: TriggerKey) async throws {
        let rig = try makeRig(.shortcut(Self.commandD), triggerKey: triggerKey)
        defer { rig.service.stop() }
        rig.keysDown = [Self.commandD.keyCode]
        await rig.down(.mouse)
        #expect(await rig.events(0) == [])
    }

    // MARK: The taps

    @Test func theTriggerKeysOwnEventsThroughTheTapsAreIgnored() async throws {
        let rig = try makeRig()
        defer { rig.service.stop() }
        for owner in [Presser.key, .shortcut] {
            await rig.down(owner)
            rig.wait(0.05)
            rig.send(.keyDown, 105, flags: Self.fn)
            rig.send(.keyUp, 105, flags: Self.fn)
            rig.wait(1)
            await rig.up(owner)
            #expect(await rig.events(2) == ["pressed", "released"])
            rig.wait(1)
        }
    }

    @Test func theTapsNeitherCountNorConsumeTheTriggerKey() throws {
        let rig = try makeRig()
        defer { rig.service.stop() }
        let before = try #require(rig.service.userInputGeneration)
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_F13), keyDown: true))
        for role in [TapRole.flags, .keys] {
            let result = handleTapEvent(type: .keyDown, event: event, context: rig.service.tapContext(for: role))
            #expect(result?.takeUnretainedValue() === event)
        }
        #expect(rig.service.userInputGeneration == before)
        let typed = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_A), keyDown: true))
        _ = handleTapEvent(type: .keyDown, event: typed, context: rig.service.tapContext(for: .flags))
        #expect(rig.service.userInputGeneration == before + 1)
    }

    @Test func aShortcutOnTheSameKeyWithModifiersStillWorks() async throws {
        let rig = try makeRig(.shortcut(DictationShortcut(keyCode: 105, modifiers: Self.command, keyName: "F13")))
        defer { rig.service.stop() }
        #expect(rig.service.triggerKeyState == .listening)
        await rig.down(.shortcut)
        rig.wait(1)
        await rig.up(.shortcut)
        #expect(await rig.events(2) == ["pressed", "released"])
        rig.wait(1)
        await rig.down(.key)
        rig.send(.keyDown, 105, flags: Self.fn)
        rig.wait(1)
        await rig.up(.key)
        #expect(await rig.events(2) == ["pressed", "released"])
    }

    @Test(arguments: [true, false])
    func escapeCancelsATriggerKeyHold(trusted: Bool) async throws {
        let rig = try makeRig(trusted: trusted)
        defer { rig.service.stop() }
        await rig.down(.key)
        if trusted { rig.send(.keyDown, 53) } else { rig.escape.press(modifiers: 0) }
        #expect(await rig.events(2) == ["pressed", "cancelled"])
        await rig.up(.key)
        #expect(await rig.events(0) == [])
        rig.wait(1)
        await rig.down(.key)
        rig.wait(1)
        await rig.up(.key)
        #expect(await rig.events(2) == ["pressed", "released"])
    }

    @Test func spaceLocksATriggerKeyHold() async throws {
        let rig = try makeRig()
        defer { rig.service.stop() }
        await rig.down(.key)
        rig.send(.keyDown, 49)
        #expect(await rig.events(2) == ["pressed", "locked"])
        rig.wait(1)
        await rig.up(.key)
        #expect(await rig.events(0) == [])
        await rig.tap(.key)
        #expect(await rig.events(1) == ["released"])
    }

    @Test func aLetterEarlyInATriggerKeyHoldDiscardsIt() async throws {
        let rig = try makeRig()
        defer { rig.service.stop() }
        await rig.down(.key)
        rig.wait(0.1)
        rig.send(.keyDown, 0)
        #expect(await rig.events(2) == ["pressed", "discarded"])
        await rig.up(.key)
        #expect(await rig.events(0) == [])
    }

    // MARK: Registration

    @Test func aShortcutOnTheSameKeyWithFnIsAClashToo() throws {
        let rig = try makeRig(.shortcut(DictationShortcut(keyCode: 105, modifiers: Self.fn, keyName: "F13")))
        defer { rig.service.stop() }
        #expect(rig.service.triggerKeyState == .clash)
        #expect(rig.trigger.shortcuts.isEmpty)
    }

    @Test(arguments: [true, false])
    func aRefusedKeyLeavesTheShortcutWorking(trusted: Bool) async throws {
        let rig = try makeRig(trusted: trusted, refused: true)
        defer { rig.service.stop() }
        #expect(rig.service.triggerKeyState == .refused)
        #expect(rig.service.isRunning)
        await rig.down(.shortcut)
        rig.wait(1)
        await rig.up(.shortcut)
        #expect(await rig.events(2) == ["pressed", "released"])
    }

    @Test(arguments: [true, false])
    func aShortcutOnTheSameBareKeyKeepsItAndSaysSo(trusted: Bool) async throws {
        let rig = try makeRig(.shortcut(Self.bareF13), trusted: trusted)
        defer { rig.service.stop() }
        #expect(rig.service.triggerKeyState == .clash)
        #expect(rig.trigger.shortcuts.isEmpty)
        await rig.down(.shortcut)
        rig.wait(1)
        await rig.up(.shortcut)
        #expect(await rig.events(2) == ["pressed", "released"])
        var changes = 0
        rig.service.onTriggerKeyStateChange = { changes += 1 }
        try rig.service.switchSource(.shortcut(Self.commandD))
        #expect(rig.service.triggerKeyState == .listening)
        #expect(rig.trigger.shortcuts == [Self.f13])
        #expect(changes > 0)
    }

    @Test(arguments: [RecordingMode.hold, .toggle])
    func aKeyThatNoLongerOwnsTheTakeSwitchesAtOnce(mode: RecordingMode) async throws {
        let rig = try makeRig(mode: mode)
        defer { rig.service.stop() }
        await rig.down(.key)
        // Space locks a hold. A toggled take is locked from the press.
        if mode == .hold { rig.send(.keyDown, 49) }
        rig.service.switchTriggerKey(.f14)
        #expect(rig.trigger.shortcuts == [Self.f14])
        #expect(rig.service.holdsLockedTake)
    }

    @Test(arguments: [true, false], [TriggerKey.f14, TriggerKey.none])
    func changingTheKeyMidHoldKeepsTheTakeAndThenSwitches(trusted: Bool, next: TriggerKey) async throws {
        let rig = try makeRig(trusted: trusted)
        defer { rig.service.stop() }
        await rig.down(.key)
        rig.service.switchTriggerKey(next)
        #expect(rig.trigger.shortcuts == [Self.f13])
        #expect(await rig.events(1) == ["pressed"])
        rig.wait(1)
        await rig.up(.key)
        #expect(await rig.events(1) == ["released"])
        #expect(rig.trigger.shortcuts == (next == TriggerKey.none ? [] : [Self.f14]))
    }

    @Test(arguments: [true, false])
    func theTakeEndingSwitchesToTheNewKey(trusted: Bool) async throws {
        let rig = try makeRig(trusted: trusted)
        defer { rig.service.stop() }
        let pressedAt = rig.time
        await rig.down(.key)
        rig.service.switchTriggerKey(.f14)
        rig.service.takeEnded(startedAt: pressedAt)
        #expect(rig.trigger.shortcuts == [Self.f14])
    }

    @Test func aLostReleaseOfTheOldKeySwitchesWithoutStartingAnother() async throws {
        let rig = try makeRig()
        defer { rig.service.stop() }
        await rig.down(.key)
        rig.service.switchTriggerKey(.f14)
        rig.wait(1)
        await rig.down(.key)
        #expect(await rig.events(2) == ["pressed", "released"])
        #expect(rig.trigger.shortcuts == [Self.f14])
    }

    @Test func changingTheKeyLeavesAnotherSourcesTakeAlone() async throws {
        let rig = try makeRig()
        defer { rig.service.stop() }
        await rig.down(.shortcut)
        rig.service.switchTriggerKey(.f14)
        #expect(rig.trigger.shortcuts == [Self.f14])
        rig.wait(1)
        await rig.up(.shortcut)
        #expect(await rig.events(2) == ["pressed", "released"])
    }

    @Test func changingTheKeyAfterItsTapLockedKeepsTheLock() async throws {
        let rig = try makeRig(mode: .toggle)
        defer { rig.service.stop() }
        await rig.tap(.key)
        rig.service.switchTriggerKey(.f14)
        #expect(rig.trigger.shortcuts == [Self.f14])
        #expect(rig.service.holdsLockedTake)
        rig.wait(1)
        await rig.tap(.key)
        #expect(await rig.events(3) == ["pressed", "locked", "released"])
    }
}
