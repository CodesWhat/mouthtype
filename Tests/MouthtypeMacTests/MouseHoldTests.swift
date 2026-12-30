import Carbon.HIToolbox
import CoreGraphics
import Foundation
import MouthtypeCore
import MouthtypeTestSupport
import Testing
@testable import MouthtypeMac

/// The shortcut and the mouse button on one listener: who owns a hold, what ends a lock, and what a lost release leaves.
@MainActor @Suite struct MouseHoldTests {
    /// What can press. `shortcut` is Fn with the taps up, and ⌘D as a held hot key without Accessibility.
    enum Presser: CaseIterable, Sendable { case shortcut, mouse }

    private nonisolated static let fn = CGEventFlags.maskSecondaryFn.rawValue
    private nonisolated static let command = CGEventFlags.maskCommand.rawValue
    private nonisolated static let shift = CGEventFlags.maskShift.rawValue
    private nonisolated static let commandD = DictationShortcut(keyCode: 2, modifiers: command, keyName: "D")

    /// The service over fake taps and fake hot keys, so nothing real is registered or read.
    private final class Rig {
        let system = UntrustedSystem()
        let keys = FakeHotKeys()
        let escape = FakeHotKeys()
        var time: UInt64 = 1_000_000_000
        /// What a key-state probe would find down.
        var keysDown: Set<UInt16> = []
        private(set) var service: HotkeyService!
        private let source: HotkeySource
        private var seen: [HotkeyEvent] = []
        private var reader: Task<Void, Never>?

        @MainActor init(_ source: HotkeySource?, trusted: Bool, mode: RecordingMode) throws {
            self.source = source ?? (trusted ? .fnFlag : .shortcut(MouseHoldTests.commandD))
            system.isProcessTrusted = trusted
            service = HotkeyService(
                options: .init(source: self.source, configuration: .init(recordingMode: mode), mouseTrigger: .middle),
                otherKeysHeld: { [unowned self] excluded in !keysDown.subtracting(excluded).isEmpty },
                system: system, keys: keys, escapeKeys: escape, now: { [unowned self] in time })
            reader = Task { [weak self, events = service.events] in
                for await event in events { self?.seen.append(event) }
            }
            try service.start()
        }

        /// Whether the take is still being listened for: the key tap with the taps up, Esc held without them.
        @MainActor var recording: Bool { system.isProcessTrusted ? service.keyTapInstalled : !escape.shortcuts.isEmpty }

        @MainActor func wait(_ seconds: Double) { time += UInt64(seconds * 1_000_000_000) }

        @MainActor func down(_ presser: Presser) async { set(presser, down: true) }
        @MainActor func up(_ presser: Presser) async { set(presser, down: false) }

        /// A press too short to count as a hold.
        @MainActor func tap(_ presser: Presser) async {
            await down(presser)
            wait(0.05)
            await up(presser)
        }

        @MainActor private func set(_ presser: Presser, down: Bool) {
            switch presser {
            case .mouse: service.process(mouse: MouseSample(isDown: down, flags: 0, timestamp: time))
            case .shortcut:
                guard system.isProcessTrusted else { return down ? keys.press() : keys.release() }
                switch source {
                case .fnFlag: send(.flagsChanged, 63, flags: down ? MouseHoldTests.fn : 0)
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
            let held = source == .fnFlag ? MouseHoldTests.fn : 0
            send(.flagsChanged, 56, flags: held | (down ? MouseHoldTests.shift : 0))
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

    private func makeRig(_ source: HotkeySource? = nil, trusted: Bool = true, mode: RecordingMode = .hold) throws -> Rig {
        try Rig(source, trusted: trusted, mode: mode)
    }

    // MARK: One owner per hold

    @Test(arguments: Presser.allCases, Presser.allCases)
    func theFirstPressOwnsTheHold(first: Presser, second: Presser) async throws {
        guard first != second else { return }
        for ownerLetsGoFirst in [true, false] {
            let rig = try makeRig()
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

    @Test(arguments: Presser.allCases, Presser.allCases)
    func onlyTwoTapsOfOneSourceLock(first: Presser, second: Presser) async throws {
        let rig = try makeRig()
        defer { rig.service.stop() }
        await rig.tap(first)
        rig.wait(0.1)
        await rig.tap(second)
        #expect(await rig.events(4) == ["pressed", "discarded", "pressed", first == second ? "locked" : "discarded"])
    }

    @Test(arguments: [HotkeySource.fnFlag, .remapped(keyCode: 80)])
    func aShortcutHeldPastTheOwnersReleaseStartsNothing(source: HotkeySource) async throws {
        let rig = try makeRig(source)
        defer { rig.service.stop() }
        await rig.down(.mouse)
        await rig.down(.shortcut)
        rig.wait(1)
        await rig.up(.mouse)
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

    @Test func shiftAndTheShortcutPlusALetterLeaveAButtonHoldAlone() async throws {
        let rig = try makeRig()
        defer { rig.service.stop() }
        await rig.down(.mouse)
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
        await rig.up(.mouse)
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

    // MARK: One press for each release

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
        if alreadyLocked { await rig.tap(.mouse) }
        rig.wait(1)
        let outside = rig.time
        rig.service.adoptLockedRecording(startedAt: outside)
        rig.service.releaseLock(startedAt: outside)
        #expect(!rig.service.holdsLockedTake)
    }

    @Test func aLateReleaseLeavesTheNextTakesLatchAlone() async throws {
        let rig = try makeRig(mode: .toggle)
        defer { rig.service.stop() }
        await rig.down(.mouse)
        rig.wait(1)
        await rig.tap(.shortcut)
        rig.wait(1)
        await rig.down(.shortcut)
        await rig.up(.mouse)
        rig.shiftKey(down: true)
        rig.shiftKey(down: false)
        #expect(await rig.events(5) == ["pressed", "locked", "released", "pressed", "locked"])
        #expect(rig.service.holdsLockedTake)
    }

    @Test func aLatchLeftByOneSourceDoesNotSwallowAnothersPress() async throws {
        let rig = try makeRig(mode: .toggle)
        defer { rig.service.stop() }
        await rig.down(.shortcut)
        rig.service.releaseLock()
        rig.wait(1)
        await rig.tap(.mouse)
        #expect(await rig.events(4) == ["pressed", "locked", "pressed", "locked"])
        await rig.up(.shortcut)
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

    @Test(arguments: [HotkeySource.remapped(keyCode: 80), .shortcut(.init(keyCode: 2, modifiers: CGEventFlags.maskCommand.rawValue, keyName: "D"))])
    func theShortcutsKeyStillDownAfterSpaceDoesNotKeepAButtonFromStopping(source: HotkeySource) async throws {
        let rig = try makeRig(source)
        defer { rig.service.stop() }
        await rig.down(.shortcut)
        rig.keysDown = source == .remapped(keyCode: 80) ? [80] : [2]
        rig.send(.keyDown, 49, flags: source == .remapped(keyCode: 80) ? 0 : Self.command)
        rig.wait(1)
        await rig.tap(.mouse)
        #expect(await rig.events(3) == ["pressed", "locked", "released"])
    }

    @Test func withCapsLockAsTheShortcutAButtonsDoubleTapStillLocks() async throws {
        let rig = try makeRig(.shortcut(DictationShortcut(keyCode: 57, keyName: "Caps Lock")))
        defer { rig.service.stop() }
        await rig.tap(.mouse)
        rig.wait(0.1)
        await rig.tap(.mouse)
        #expect(await rig.events(4) == ["pressed", "discarded", "pressed", "locked"])
        rig.wait(1)
        rig.send(.flagsChanged, 57)
        #expect(await rig.events(1) == ["released"])
        rig.wait(1)
        rig.send(.flagsChanged, 57)
        #expect(await rig.events(2) == ["pressed", "locked"])
    }

    @Test(arguments: [CGEventFlags.maskCommand.rawValue, CGEventFlags.maskCommand.rawValue | CGEventFlags.maskAlternate.rawValue])
    func bareEscapeStillCancelsWhenTheShortcutIsOnEscape(modifiers: UInt64) async throws {
        let rig = try makeRig(.shortcut(DictationShortcut(keyCode: 53, modifiers: modifiers, keyName: "Escape")), trusted: false)
        defer { rig.service.stop() }
        await rig.down(.shortcut)
        #expect(rig.escape.shortcuts == [.init(keyCode: kVK_Escape, modifiers: 0)])
        rig.escape.press(modifiers: 0)
        #expect(await rig.events(2) == ["pressed", "cancelled"])
        #expect(rig.escape.shortcuts.isEmpty)
        await rig.up(.shortcut)
        #expect(await rig.events(0) == [])
        rig.wait(1)
        await rig.down(.shortcut)
        rig.wait(1)
        await rig.up(.shortcut)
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

    // MARK: Keys during a button hold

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

    @Test func aButtonStartsNothingWhileTheShortcutsLetterIsBeingTyped() async throws {
        let rig = try makeRig(.shortcut(Self.commandD))
        defer { rig.service.stop() }
        rig.keysDown = [Self.commandD.keyCode]
        await rig.down(.mouse)
        #expect(await rig.events(0) == [])
    }

    @Test func escapeCancelsAMouseHold() async throws {
        let rig = try makeRig()
        defer { rig.service.stop() }
        await rig.down(.mouse)
        rig.send(.keyDown, 53)
        #expect(await rig.events(2) == ["pressed", "cancelled"])
        await rig.up(.mouse)
        #expect(await rig.events(0) == [])
        rig.wait(1)
        await rig.down(.mouse)
        rig.wait(1)
        await rig.up(.mouse)
        #expect(await rig.events(2) == ["pressed", "released"])
    }

    @Test func spaceLocksAMouseHold() async throws {
        let rig = try makeRig()
        defer { rig.service.stop() }
        await rig.down(.mouse)
        rig.send(.keyDown, 49)
        #expect(await rig.events(2) == ["pressed", "locked"])
        rig.wait(1)
        await rig.up(.mouse)
        #expect(await rig.events(0) == [])
        await rig.tap(.mouse)
        #expect(await rig.events(1) == ["released"])
    }

    @Test func aLetterEarlyInAMouseHoldDiscardsIt() async throws {
        let rig = try makeRig()
        defer { rig.service.stop() }
        await rig.down(.mouse)
        rig.wait(0.1)
        rig.send(.keyDown, 0)
        #expect(await rig.events(2) == ["pressed", "discarded"])
        await rig.up(.mouse)
        #expect(await rig.events(0) == [])
    }
}
