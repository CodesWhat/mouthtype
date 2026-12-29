import Carbon.HIToolbox
import CoreGraphics
import Foundation
import MouthtypeCore
import MouthtypeTestSupport
import Synchronization
import Testing
@testable import MouthtypeMac

/// Stands in for Carbon: no real key is ever registered.
@MainActor
final class FakeHotKeys: HotKeyRegistering {
    private struct Held {
        let shortcut: GlobalShortcuts.Shortcut
        let action: @MainActor () -> Void
        let release: (@MainActor () -> Void)?
    }

    private var held: [Held] = []
    var refuses = false
    var shortcuts: [GlobalShortcuts.Shortcut] { held.map(\.shortcut) }

    func register(_ shortcut: GlobalShortcuts.Shortcut, action: @escaping @MainActor () -> Void, release: (@MainActor () -> Void)?) -> Bool {
        guard !refuses else { return false }
        held.append(Held(shortcut: shortcut, action: action, release: release))
        return true
    }

    func unregisterAll() { held = [] }

    func press(modifiers: Int? = nil) {
        held.first { modifiers == nil || $0.shortcut.modifiers == modifiers }?.action()
    }

    func release() { held.first?.release?() }
}

private final class UnusedTap: TapHandle {
    var isEnabled = true
    func enable() {}
    func teardown() {}
}

/// Counts every call that would make a tap or read the keyboard.
@MainActor
final class UntrustedSystem: HotkeySystem {
    var isProcessTrusted = false
    var isSecureInputEnabled = false
    private(set) var tapRoles: [TapRole] = []
    private(set) var keyStateReads = 0
    var refusesTaps = false
    /// Refuses this many more taps, then allows them.
    var tapRefusalsLeft = 0
    var currentFlags: UInt64 {
        keyStateReads += 1
        return 0
    }

    func isKeyDown(_ keyCode: UInt16) -> Bool {
        keyStateReads += 1
        return false
    }

    func makeTap(role: TapRole, context: TapContext, runLoop: CFRunLoop, countsInput: Bool) -> (any TapHandle)? {
        guard !refusesTaps else { return nil }
        guard tapRefusalsLeft == 0 else {
            tapRefusalsLeft -= 1
            return nil
        }
        tapRoles.append(role)
        return UnusedTap()
    }
}

@MainActor @Suite struct TapFreeHotkeyTests {
    private nonisolated static let command = CGEventFlags.maskCommand.rawValue
    private nonisolated static let commandD = DictationShortcut(keyCode: 2, modifiers: command, keyName: "D")

    private final class Rig {
        let system = UntrustedSystem()
        let keys = FakeHotKeys()
        let escape = FakeHotKeys()
        var time: UInt64 = 1_000_000_000
        var probes = 0
        private(set) var service: HotkeyService!
        private var seen: [HotkeyEvent] = []
        private var reader: Task<Void, Never>?

        @MainActor init(_ source: HotkeySource, mode: RecordingMode = .hold, mouse: MouseTrigger = .none) {
            service = HotkeyService(
                options: .init(source: source, configuration: .init(recordingMode: mode), mouseTrigger: mouse),
                otherKeysHeld: { [unowned self] _ in
                    probes += 1
                    return false
                },
                system: system, keys: keys, escapeKeys: escape, now: { [unowned self] in time })
            reader = Task { [weak self, events = service.events] in
                for await event in events { self?.seen.append(event) }
            }
        }

        @MainActor func press() { keys.press() }

        @MainActor func release(after seconds: Double = 1) {
            time += UInt64(seconds * 1_000_000_000)
            keys.release()
        }

        /// The next event's name.
        @MainActor func next() async -> String {
            await pollUntil { !seen.isEmpty }
            guard !seen.isEmpty else { return "nothing" }
            return switch seen.removeFirst() {
            case .pressed: "pressed"
            case .released: "released"
            case .locked: "locked"
            case .cancelled(let reason): "cancelled \(reason)"
            case .discarded(let reason): "discarded \(reason)"
            }
        }
    }

    private func started(_ mode: RecordingMode = .hold, mouse: MouseTrigger = .none) throws -> Rig {
        let rig = Rig(.shortcut(Self.commandD), mode: mode, mouse: mouse)
        try rig.service.start()
        return rig
    }

    @Test func holdsTheKeyWithoutATapOrAKeyStateRead() async throws {
        let mouse = try #require(MouseTrigger.allCases.first { $0 != .none })
        let rig = try started(mouse: mouse)
        #expect(rig.keys.shortcuts == [.init(keyCode: 2, modifiers: cmdKey)])
        #expect(rig.escape.shortcuts.isEmpty)
        #expect(rig.service.health == .listening)
        rig.press()
        rig.release()
        #expect(await rig.next() == "pressed")
        #expect(await rig.next() == "released")
        rig.service.setProcessing(true)
        rig.service.setProcessing(false)
        #expect(rig.system.tapRoles.isEmpty)
        #expect(rig.system.keyStateReads == 0)
        #expect(rig.probes == 0)
        #expect(rig.service.userInputGeneration == nil)
        #expect(rig.service.mouseTrigger == mouse)
        rig.service.stop()
        #expect(rig.keys.shortcuts.isEmpty)
        #expect(rig.service.health == .off)
    }

    @Test func aShortHoldIsDiscarded() async throws {
        let rig = try started()
        rig.press()
        rig.release(after: 0.01)
        #expect(await rig.next() == "pressed")
        #expect(await rig.next() == "discarded tooShort")
    }

    @Test func toggleModeStopsOnTheSecondPress() async throws {
        let rig = try started(.toggle)
        rig.press()
        rig.release(after: 0.05)
        #expect(await rig.next() == "pressed")
        #expect(await rig.next() == "locked")
        #expect(!rig.escape.shortcuts.isEmpty)
        rig.press()
        rig.release(after: 0.05)
        #expect(await rig.next() == "released")
        #expect(rig.escape.shortcuts.isEmpty)
    }

    /// Carbon matches modifiers exactly, so Esc during a hold arrives as ⌘Esc.
    @Test(arguments: [0, cmdKey])
    func escapeCancelsATakeAndItsReleaseIsIgnored(modifiers: Int) async throws {
        let rig = try started()
        rig.press()
        #expect(Set(rig.escape.shortcuts.map(\.modifiers)) == [0, cmdKey])
        rig.escape.press(modifiers: modifiers)
        #expect(rig.escape.shortcuts.isEmpty)
        rig.release()
        rig.press()
        #expect(await rig.next() == "pressed")
        #expect(await rig.next() == "cancelled escape")
        #expect(await rig.next() == "pressed")
    }

    @Test(arguments: [0, CGEventFlags.maskShift.rawValue])
    func forceQuitIsNeverTaken(shift: UInt64) async throws {
        let flags = Self.command | CGEventFlags.maskAlternate.rawValue | shift
        let rig = Rig(.shortcut(DictationShortcut(keyCode: 2, modifiers: flags, keyName: "D")))
        try rig.service.start()
        defer { rig.service.stop() }
        rig.press()
        #expect(rig.escape.shortcuts == [.init(keyCode: kVK_Escape, modifiers: 0)])
    }

    @Test func escapeIsNotHeldWhileProcessing() throws {
        let rig = try started()
        rig.press()
        rig.release()
        rig.service.setProcessing(true)
        #expect(rig.escape.shortcuts.isEmpty)
    }

    @Test func aRefusedKeyFailsToStart() {
        let rig = Rig(.shortcut(Self.commandD))
        rig.keys.refuses = true
        #expect(throws: HotkeyService.StartError.hotKeyRefused) { try rig.service.start() }
        #expect(!rig.service.isRunning)
        #expect(rig.service.health == .off)
    }

    @Test(arguments: [
        DictationShortcut(keyCode: 63, keyName: "Fn / Globe"), DictationShortcut(keyCode: 57, keyName: "Caps Lock"),
        DictationShortcut(keyCode: 61, keyName: "Right Option"), DictationShortcut(keyCode: 0, keyName: "A"),
        DictationShortcut(keyCode: 0, modifiers: CGEventFlags.maskShift.rawValue, keyName: "A"),
        DictationShortcut(keyCode: 96, modifiers: CGEventFlags.maskShift.rawValue, keyName: "F5"),
        DictationShortcut(keyCode: 96, modifiers: CGEventFlags.maskSecondaryFn.rawValue, keyName: "F5"),
        DictationShortcut(keyCode: 2, modifiers: command | CGEventFlags.maskSecondaryFn.rawValue, keyName: "D"),
    ])
    func carbonCannotHold(shortcut: DictationShortcut) {
        #expect(!shortcut.worksWithoutAccessibility)
        let rig = Rig(.shortcut(shortcut))
        #expect(throws: HotkeyService.StartError.accessibilityMissing) { try rig.service.start() }
        #expect(rig.keys.shortcuts.isEmpty)
        #expect(rig.system.tapRoles.isEmpty)
    }

    @Test(arguments: [
        commandD, DictationShortcut(keyCode: 49, modifiers: CGEventFlags.maskAlternate.rawValue, keyName: "Space"),
        DictationShortcut(keyCode: 40, modifiers: CGEventFlags.maskControl.rawValue | CGEventFlags.maskShift.rawValue, keyName: "K"),
        DictationShortcut(keyCode: 96, keyName: "F5"),
    ])
    func carbonCanHold(shortcut: DictationShortcut) {
        #expect(shortcut.worksWithoutAccessibility)
    }

    @Test func aPressAfterALostReleaseIsAReleaseThenAPress() async throws {
        let rig = try started()
        rig.press()
        rig.time += 1_000_000_000
        rig.press()
        #expect(await rig.next() == "pressed")
        #expect(await rig.next() == "released")
        #expect(await rig.next() == "pressed")
    }

    @Test func aTogglePressStopsALockedTakeAfterALostRelease() async throws {
        let rig = try started(.toggle)
        rig.press()
        rig.time += 1_000_000_000
        rig.press()
        #expect(await rig.next() == "pressed")
        #expect(await rig.next() == "locked")
        #expect(await rig.next() == "released")
    }

    @Test(arguments: [RecordingMode.hold, .toggle])
    func aTakeEndedElsewhereLetsGoOfEscapeAndTheNextPressStarts(mode: RecordingMode) async throws {
        let rig = try started(mode)
        let pressedAt = rig.time
        rig.press()
        rig.service.takeEnded(startedAt: pressedAt)
        #expect(rig.escape.shortcuts.isEmpty)
        // A release that turns up late does nothing.
        rig.release()
        rig.press()
        #expect(await rig.next() == "pressed")
        if mode == .toggle { #expect(await rig.next() == "locked") }
        #expect(await rig.next() == "pressed")
    }

    @Test func theEndOfAnEarlierTakeLeavesANewOneAlone() async throws {
        let rig = try started()
        let first = rig.time
        rig.press()
        rig.release()
        rig.time += 1_000_000_000
        rig.press()
        rig.service.takeEnded(startedAt: first)
        #expect(!rig.escape.shortcuts.isEmpty)
        rig.release()
        #expect(await rig.next() == "pressed")
        #expect(await rig.next() == "released")
        #expect(await rig.next() == "pressed")
        #expect(await rig.next() == "released")
    }

    @Test func aFailedMoveToTheTapsIsTriedAgainWhenTheNextTakeEnds() throws {
        let rig = try started()
        rig.system.isProcessTrusted = true
        rig.system.refusesTaps = true
        rig.service.accessibilityChanged(true)
        #expect(!rig.keys.shortcuts.isEmpty)
        rig.system.refusesTaps = false
        rig.press()
        #expect(!rig.keys.shortcuts.isEmpty)
        rig.release()
        defer { rig.service.stop() }
        #expect(rig.keys.shortcuts.isEmpty)
        #expect(rig.system.tapRoles == [.flags, .keys])
    }

    @Test func theMonitorReportsALostGrantOnlyWhenItIsGone() throws {
        let rig = try started()
        rig.system.isProcessTrusted = true
        rig.service.accessibilityChanged(true)
        defer { rig.service.stop() }
        var lost = 0
        rig.service.onAccessibilityLost = { lost += 1 }
        rig.service.monitorTick(runWatchdog: false)
        #expect(lost == 0)
        rig.system.isProcessTrusted = false
        rig.service.monitorTick(runWatchdog: false)
        #expect(lost == 1)
    }

    @Test func theGrantArrivingIdleMovesToTheTaps() throws {
        let rig = try started()
        rig.system.isProcessTrusted = true
        rig.service.accessibilityChanged(true)
        defer { rig.service.stop() }
        #expect(rig.keys.shortcuts.isEmpty)
        #expect(rig.system.tapRoles == [.flags, .keys])
    }

    @Test func theGrantArrivingMidTakeWaitsForItToEnd() async throws {
        let rig = try started()
        rig.press()
        rig.system.isProcessTrusted = true
        rig.service.accessibilityChanged(true)
        #expect(rig.system.tapRoles.isEmpty)
        rig.release()
        defer { rig.service.stop() }
        #expect(await rig.next() == "pressed")
        #expect(await rig.next() == "released")
        #expect(rig.keys.shortcuts.isEmpty)
        #expect(rig.system.tapRoles == [.flags, .keys])
    }

    @Test func theGrantArrivingDuringALockWaitsForTheLockToEnd() throws {
        let rig = try started(.toggle)
        rig.press()
        rig.release(after: 0.05)
        rig.system.isProcessTrusted = true
        rig.service.accessibilityChanged(true)
        #expect(rig.system.tapRoles.isEmpty)
        rig.service.releaseLock()
        defer { rig.service.stop() }
        #expect(rig.system.tapRoles == [.flags, .keys])
    }

    @Test(arguments: [(RecordingMode.hold, RecordingMode.toggle), (.toggle, .hold)])
    func changingHoldOrToggleKeepsATakeStartedWhileNothingListened(from: RecordingMode, to: RecordingMode) async throws {
        let rig = Rig(.shortcut(Self.commandD), mode: from)
        defer { rig.service.stop() }
        // Start Dictation from the menu or automation.
        rig.service.adoptLockedRecording(startedAt: 7)
        try rig.service.switchRecordingMode(to)
        try rig.service.start()
        #expect(rig.service.lockedTakeStart == 7)
        // The key still ends the take, so nothing was cancelled ahead of it.
        rig.press()
        #expect(await rig.next() == "released")
    }

    @Test func changingTheMouseButtonKeepsATakeStartedWhileNothingListened() async throws {
        let mouse = try #require(MouseTrigger.allCases.first { $0 != .none })
        let rig = Rig(.shortcut(Self.commandD))
        defer { rig.service.stop() }
        rig.service.adoptLockedRecording(startedAt: 7)
        try rig.service.switchMouseTrigger(mouse)
        try rig.service.start()
        #expect(rig.service.lockedTakeStart == 7)
        rig.press()
        #expect(await rig.next() == "released")
    }

    @Test func theGrantGoingEndsAHeldTakeAndHoldsTheKey() async throws {
        let rig = Rig(.shortcut(Self.commandD))
        rig.system.isProcessTrusted = true
        try rig.service.start()
        rig.service.process(TapSample(kind: .keyDown, keyCode: 2, flags: Self.command, timestamp: rig.time))
        rig.system.isProcessTrusted = false
        rig.service.accessibilityChanged(false)
        #expect(await rig.next() == "pressed")
        #expect(await rig.next() == "released")
        #expect(rig.keys.shortcuts == [.init(keyCode: 2, modifiers: cmdKey)])
        rig.press()
        #expect(await rig.next() == "pressed")
    }

    @Test func theGrantGoingKeepsALockedTakeForTheNextPressToStop() async throws {
        let rig = Rig(.shortcut(Self.commandD), mode: .toggle)
        rig.system.isProcessTrusted = true
        try rig.service.start()
        rig.service.process(TapSample(kind: .keyDown, keyCode: 2, flags: Self.command, timestamp: rig.time))
        rig.service.process(TapSample(kind: .keyUp, keyCode: 2, flags: Self.command, timestamp: rig.time))
        rig.system.isProcessTrusted = false
        rig.service.accessibilityChanged(false)
        #expect(!rig.escape.shortcuts.isEmpty)
        rig.press()
        #expect(await rig.next() == "pressed")
        #expect(await rig.next() == "locked")
        #expect(await rig.next() == "released")
    }

    @Test func theGrantGoingTurnsAnFnShortcutOff() throws {
        let rig = Rig(.fnFlag)
        rig.system.isProcessTrusted = true
        try rig.service.start()
        rig.system.isProcessTrusted = false
        rig.service.accessibilityChanged(false)
        #expect(!rig.service.isRunning)
        #expect(rig.keys.shortcuts.isEmpty)
    }
}

@MainActor @Suite struct GlobalShortcutsIsolationTests {
    private func make(_ signature: OSType) -> GlobalShortcuts {
        GlobalShortcuts(signature: signature, register: { _, _ in (noErr, OpaquePointer(bitPattern: 1)) }, unregister: { _ in })
    }

    /// Sends the event Carbon would, through the application target's handlers. No key is registered.
    private func send(_ signature: OSType, kind: Int) {
        var event: EventRef?
        CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kind), 0, EventAttributes(kEventAttributeNone), &event)
        guard let event else { return }
        var id = EventHotKeyID(signature: signature, id: 1)
        SetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &id)
        SendEventToEventTarget(event, GetApplicationEventTarget())
        ReleaseEvent(event)
    }

    @Test func eachInstanceFiresOnlyItsOwnKeysAndKeepsThemWhenTheOtherClears() {
        let first = make(0x5454_4131), second = make(0x5454_4132)
        var fired: [String] = []
        _ = first.register(.pause, action: { fired.append("first down") }, release: { fired.append("first up") })
        _ = second.register(.pause, action: { fired.append("second down") })
        defer { first.unregisterAll() }
        send(0x5454_4131, kind: kEventHotKeyPressed)
        send(0x5454_4131, kind: kEventHotKeyReleased)
        send(0x5454_4132, kind: kEventHotKeyPressed)
        #expect(fired == ["first down", "first up", "second down"])
        second.unregisterAll()
        send(0x5454_4131, kind: kEventHotKeyPressed)
        #expect(fired.last == "first down" && fired.count == 4)
    }
}

@MainActor @Suite(.serialized) struct UntrustedShortcutSaveTests {
    private func restoring(_ body: () throws -> Void) rethrows {
        let saved = UserDefaults.standard.object(forKey: ShortcutSettings.preferenceKey)
        defer { UserDefaults.standard.set(saved, forKey: ShortcutSettings.preferenceKey) }
        try body()
    }

    @Test func savingRegistersWhatCarbonCanHoldAndKeepsTheOldOneOtherwise() {
        restoring {
            let keys = FakeHotKeys()
            let delegate = AppDelegate.forTesting()
            delegate.inputTrusted = { false }
            delegate.makeHotkeyService = {
                HotkeyService(options: $0, otherKeysHeld: { _ in false }, system: UntrustedSystem(), keys: keys, escapeKeys: FakeHotKeys())
            }
            delegate.resumeAfterImportedShortcut = {}
            let model = delegate.settingsWindow.model
            let f5 = DictationShortcut(keyCode: 96, keyName: "F5")

            #expect(model.applyImportedShortcut(f5) == nil)
            #expect(ShortcutSettings.load() == f5)
            #expect(keys.shortcuts == [.init(keyCode: 96, modifiers: 0)])

            let needsKey = "Without Accessibility, use a key with ⌘, ⌥ or ⌃, or a function key."
            #expect(model.applyImportedShortcut(nil) == needsKey)
            #expect(model.applyImportedShortcut(DictationShortcut(keyCode: 57, keyName: "Caps Lock")) == needsKey)
            #expect(ShortcutSettings.load() == f5)

            keys.refuses = true
            #expect(model.applyImportedShortcut(Self.commandD) == "Another app is using that shortcut. Try a different one.")
            #expect(ShortcutSettings.load() == f5)
        }
    }

    private nonisolated static let commandD = DictationShortcut(keyCode: 2, modifiers: CGEventFlags.maskCommand.rawValue, keyName: "D")
}

/// The delegate's own wiring, with a fake grant, fake keys and fake taps.
@MainActor @Suite(.serialized) struct InputWiringTests {
    private static let command = CGEventFlags.maskCommand.rawValue

    @MainActor private final class Rig {
        let system = UntrustedSystem()
        let keys = FakeHotKeys()
        let trigger = FakeHotKeys()
        var services: [HotkeyService] = []
        var global: [GlobalShortcuts.Shortcut] = []
        let delegate = AppDelegate.forTesting()

        init() {
            delegate.inputTrusted = { [unowned self] in system.isProcessTrusted }
            delegate.makeHotkeyService = { [unowned self] options in
                let service = HotkeyService(
                    options: options, otherKeysHeld: { _ in false }, system: system, keys: keys, escapeKeys: FakeHotKeys(),
                    triggerKeys: trigger)
                services.append(service)
                return service
            }
            delegate.shortcuts = GlobalShortcuts(
                register: { [unowned self] shortcut, _ in
                    global.append(shortcut)
                    return (noErr, OpaquePointer(bitPattern: 1))
                }, unregister: { _ in })
        }

        func grant(_ granted: Bool) {
            system.isProcessTrusted = granted
            delegate.accessibilityChanged(granted)
        }
    }

    /// Runs with these saved and puts back what was there. A saved shortcut also keeps the Fn remap out of it.
    private func saving(_ shortcut: DictationShortcut, voiceEdit: VoiceEditShortcut? = nil, _ body: () throws -> Void) rethrows {
        let defaults = UserDefaults.standard
        let keys = [ShortcutSettings.preferenceKey, VoiceEditShortcut.preferenceKey]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        ShortcutSettings.save(shortcut)
        if let voiceEdit { defaults.set(voiceEdit.rawValue, forKey: VoiceEditShortcut.preferenceKey) }
        try body()
    }

    @Test func theGrantComingAndGoingMovesTheOneListenerBetweenHotKeyAndTaps() {
        saving(DictationShortcut(keyCode: 2, modifiers: Self.command, keyName: "D")) {
            let rig = Rig()
            defer { rig.services.forEach { $0.stop() } }
            let held = [GlobalShortcuts.Shortcut(keyCode: 2, modifiers: cmdKey)]

            // Launch without the grant.
            rig.grant(false)
            #expect(rig.keys.shortcuts == held)
            #expect(rig.system.tapRoles.isEmpty)
            #expect(rig.system.keyStateReads == 0)

            rig.grant(true)
            #expect(rig.keys.shortcuts.isEmpty)
            #expect(rig.system.tapRoles == [.flags, .keys])

            rig.grant(false)
            #expect(rig.keys.shortcuts == held)
            #expect(rig.system.tapRoles == [.flags, .keys])
            #expect(rig.services.count == 1)
        }
    }

    @Test func theTriggerKeysStateReachesAModelBuiltWithoutAWindow() {
        saving(DictationShortcut(keyCode: 2, modifiers: Self.command, keyName: "D")) {
            let rig = Rig()
            defer { rig.services.forEach { $0.stop() } }
            rig.grant(false)
            #expect(!rig.delegate.settingsModelBuilt)
            let model = rig.delegate.settingsModel
            #expect(model.triggerKeyState == rig.services.first?.triggerKeyState)

            rig.trigger.refuses = true
            rig.services.first?.switchTriggerKey(.f13)
            #expect(model.triggerKeyState == .refused)
            rig.trigger.refuses = false
            rig.services.first?.switchTriggerKey(.f14)
            #expect(model.triggerKeyState == .listening)
            #expect(!rig.delegate.settingsWindowBuilt)
        }
    }

    @Test func aShortcutThatNeedsTheGrantStartsWhenItArrives() {
        saving(DictationShortcut(keyCode: 61, keyName: "Right Option")) {
            let rig = Rig()
            defer { rig.services.forEach { $0.stop() } }
            rig.grant(false)
            #expect(rig.services.first?.isRunning == false)
            #expect(rig.keys.shortcuts.isEmpty)

            rig.grant(true)
            #expect(rig.services.first?.isRunning == true)
            #expect(rig.system.tapRoles.first == .flags)

            rig.grant(false)
            #expect(rig.services.first?.isRunning == false)
            #expect(rig.keys.shortcuts.isEmpty)
        }
    }

    /// Runs with no saved shortcut, the default Fn key, and puts back what was there.
    private func onDefaultFn(_ body: () async throws -> Void) async rethrows {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: ShortcutSettings.preferenceKey)
        defer { defaults.set(saved, forKey: ShortcutSettings.preferenceKey) }
        defaults.removeObject(forKey: ShortcutSettings.preferenceKey)
        try await body()
    }

    @Test func theGrantArrivingOnTheDefaultFnKeyStartsTheRemappedListener() async {
        await onDefaultFn {
            let rig = Rig()
            defer { rig.services.forEach { $0.stop() } }
            rig.grant(false)
            #expect(!rig.delegate.remapCoordinator.isActive)
            rig.grant(true)
            #expect(rig.delegate.remapCoordinator.isActive)
            #expect(rig.services.first?.source == .remapped(keyCode: 80))
            #expect(rig.services.first?.isRunning == true)
        }
    }

    @Test func theGrantArrivingDuringAStartedTakeKeepsIt() async throws {
        try await onDefaultFn {
            let rig = Rig()
            defer { rig.services.forEach { $0.stop() } }
            rig.grant(false)
            let service = try #require(rig.services.first)
            var events = service.events.makeAsyncIterator()
            // Start Dictation, or a tone shortcut.
            service.adoptLockedRecording(startedAt: 7)
            rig.grant(true)
            #expect(service.lockedTakeStart == 7)
            #expect(service.isRunning)
            #expect(service.keyTapInstalled)
            // The remapped key ends the take, so nothing was cancelled ahead of it.
            service.process(TapSample(kind: .keyDown, keyCode: 80, flags: 0, timestamp: 1_000_000_000))
            let first = await events.next(isolation: #isolation)
            #expect(first == .released(at: 1_000_000_000))
        }
    }

    /// Fn can't be held without the taps, so the listener stops with the take still locked. The lock has to be there when
    /// the grant returns, unless the menu ended the take in between.
    @Test(arguments: [(true, false), (true, true), (false, false), (false, true)])
    func aLockedFnTakeOutlivesTheGrantGoing(remapped: Bool, menuStop: Bool) async throws {
        try await onDefaultFn {
            let rig = Rig()
            defer { rig.services.forEach { $0.stop() } }
            if !remapped {
                let preferences = TestDefaults.make("input-wiring-locked-remap-off")
                preferences.set(false, forKey: FnRemapCoordinator.preferenceKey)
                rig.delegate.remapCoordinator = FnRemapCoordinator(
                    remap: FnRemap(store: FakeKeyMapping(), defaults: TestDefaults.make("input-wiring-locked-remap-off-state")),
                    preferences: preferences)
            }
            rig.grant(true)
            let service = try #require(rig.services.first)
            #expect(service.source == (remapped ? .remapped(keyCode: 80) : .fnFlag))
            var events = service.events.makeAsyncIterator()
            @MainActor func fn(down: Bool, milliseconds: UInt64) {
                let time = milliseconds * 1_000_000
                service.process(
                    remapped
                        ? TapSample(kind: down ? .keyDown : .keyUp, keyCode: 80, flags: 0, timestamp: time)
                        : TapSample(
                            kind: .flagsChanged, keyCode: 63, flags: down ? CGEventFlags.maskSecondaryFn.rawValue : 0, timestamp: time))
            }
            // Two quick taps lock.
            fn(down: true, milliseconds: 1_000)
            fn(down: false, milliseconds: 1_050)
            fn(down: true, milliseconds: 1_150)
            fn(down: false, milliseconds: 1_200)
            let take: UInt64 = 1_150_000_000
            #expect(service.lockedTakeStart == take)

            rig.grant(false)
            #expect(!service.isRunning)
            #expect(service.health == .off)
            #expect(service.lockedTakeStart == take)
            if menuStop { service.releaseLock(startedAt: take) }

            rig.grant(true)
            #expect(service.isRunning)
            #expect(service.lockedTakeStart == (menuStop ? nil : take))
            let flagged = service.tapContext(for: .flags).shared.recording.load(ordering: .relaxed)
            #expect(flagged == !menuStop)
            // One tap: it stops the locked take, or after a menu stop starts a new one.
            fn(down: true, milliseconds: 5_000)
            fn(down: false, milliseconds: 5_050)
            #expect(!service.holdsLockedTake)
            var seen: [HotkeyEvent] = []
            for _ in 0..<5 {
                if let event = await events.next(isolation: #isolation) { seen.append(event) }
            }
            #expect(seen.last == (menuStop ? HotkeyEvent.pressed(at: 5_000_000_000) : .released(at: 5_000_000_000)))
        }
    }

    /// With the remap off the grant moves no source, so starting the taps has to give the take its Esc tap.
    @Test func theGrantArrivingDuringAStartedTakeOnThePlainFnKeyGivesEscItsTap() async throws {
        try await onDefaultFn {
            let rig = Rig()
            defer { rig.services.forEach { $0.stop() } }
            let preferences = TestDefaults.make("input-wiring-remap-off")
            preferences.set(false, forKey: FnRemapCoordinator.preferenceKey)
            rig.delegate.remapCoordinator = FnRemapCoordinator(
                remap: FnRemap(store: FakeKeyMapping(), defaults: TestDefaults.make("input-wiring-remap-off-state")),
                preferences: preferences)
            rig.grant(false)
            let service = try #require(rig.services.first)
            service.adoptLockedRecording(startedAt: 0)
            rig.grant(true)
            #expect(service.source == .fnFlag)
            #expect(service.isRunning)
            #expect(service.keyTapInstalled)
        }
    }

    @Test func changingHoldOrToggleWithoutTheGrantLeavesFnAlone() async {
        await onDefaultFn {
            let rig = Rig()
            defer { rig.services.forEach { $0.stop() } }
            rig.grant(false)
            #expect(rig.delegate.activateRecordingMode(.toggle).error == nil)
            #expect(!rig.delegate.remapCoordinator.isActive)
        }
    }

    @Test func turningTheRemapOnWithNothingListeningDoesNotApplyIt() async {
        await onDefaultFn {
            let rig = Rig()
            defer { rig.services.forEach { $0.stop() } }
            rig.system.isProcessTrusted = true
            rig.system.refusesTaps = true
            rig.delegate.accessibilityChanged(true)
            #expect(!rig.delegate.remapCoordinator.isActive)
            rig.delegate.toggleRemap()
            #expect(!rig.delegate.remapCoordinator.isActive)
        }
    }

    @Test func accessTurnedOffAndOnAgainEndsWithTheTapsUp() async throws {
        try await onDefaultFn {
            let rig = Rig()
            defer { rig.services.forEach { $0.stop() } }
            rig.system.isProcessTrusted = true
            let access = AccessibilityAccess(
                defaults: TestDefaults.make("input-wiring-access"), probe: { rig.system.isProcessTrusted })
            defer { access.stop() }
            rig.delegate.accessibility = access
            access.onChange = { [unowned delegate = rig.delegate] in delegate.accessibilityChanged($0) }
            access.start(prompt: false)
            let service = try #require(rig.services.first)
            #expect(service.isRunning)

            rig.system.isProcessTrusted = false
            service.monitorTick(runWatchdog: false)
            #expect(!access.isGranted)
            #expect(!service.isRunning)

            rig.system.isProcessTrusted = true
            await pollUntil { service.isRunning }
            #expect(rig.delegate.remapCoordinator.isActive)
        }
    }

    /// The grant arrives mid-take, and at the end of it neither the taps nor the hot key can be had.
    private func losingInput(_ rig: Rig) {
        rig.grant(false)
        rig.keys.press()
        rig.grant(true)
        rig.keys.refuses = true
    }

    @Test func aMoveThatLeavesNothingListeningIsTriedAgainAtOnce() {
        saving(DictationShortcut(keyCode: 2, modifiers: Self.command, keyName: "D")) {
            let rig = Rig()
            defer { rig.services.forEach { $0.stop() } }
            losingInput(rig)
            // Both tries of the move's flag tap, so the app's own start gets through.
            rig.system.tapRefusalsLeft = 2
            rig.keys.release()
            #expect(rig.services.first?.isRunning == true)
            #expect(rig.system.tapRoles == [.flags, .keys])
        }
    }

    @Test func inputThatStayedDownStartsAtTheNextChangeOfGrant() {
        saving(DictationShortcut(keyCode: 2, modifiers: Self.command, keyName: "D")) {
            let rig = Rig()
            defer { rig.services.forEach { $0.stop() } }
            losingInput(rig)
            rig.system.refusesTaps = true
            rig.keys.release()
            #expect(rig.services.first?.isRunning == false)
            rig.system.refusesTaps = false
            rig.grant(true)
            #expect(rig.services.first?.isRunning == true)
        }
    }

    /// The Settings model over the delegate's real listener, with a take always reported as recording.
    private func model(over delegate: AppDelegate) -> SettingsModel {
        SettingsModel(
            defaults: TestDefaults.make("input-wiring-notice"),
            onRecordingModeChanged: { [unowned delegate] in delegate.activateRecordingMode($0) },
            onMouseTriggerChanged: { [unowned delegate] in delegate.activateMouseTrigger($0) },
            isRecording: { true })
    }

    /// Without the grant a ⌘D shortcut is held as a hot key, and Right Option leaves nothing listening.
    @Test(arguments: [(true, false), (false, false), (false, true)])
    func theCancelledNoticeShowsOnlyForATakeTheChangeCancelled(trusted: Bool, held: Bool) throws {
        let shortcut =
            held ? DictationShortcut(keyCode: 2, modifiers: Self.command, keyName: "D") : DictationShortcut(keyCode: 61, keyName: "Right Option")
        let mouse = try #require(MouseTrigger.allCases.first { $0 != .none && $0 != MouseTriggerPreference.current() })
        let mode: RecordingMode = RecordingModePreference.current() == .hold ? .toggle : .hold
        saving(shortcut) {
            for changesMode in [true, false] {
                let rig = Rig()
                defer { rig.services.forEach { $0.stop() } }
                rig.grant(trusted)
                rig.services.first?.adoptLockedRecording(startedAt: 0)
                let model = model(over: rig.delegate)
                if changesMode { model.setRecordingMode(mode) } else { model.setMouseTrigger(mouse) }
                #expect(model.recordingModeError == nil && model.mouseTriggerError == nil)
                let notice = changesMode ? model.recordingModeNotice : model.mouseTriggerNotice
                // A held hot key restarts for a new behavior, but the mouse button is only saved.
                let cancels = trusted || (held && changesMode)
                #expect((notice == "The active recording was cancelled.") == cancels, "recording behavior: \(changesMode)")
            }
        }
    }

    /// Start Dictation before the grant, then a change whose start of the taps is refused.
    @Test func aFailedBehaviorChangeKeepsTheLockOnATakeStillRecording() throws {
        let mode: RecordingMode = RecordingModePreference.current() == .hold ? .toggle : .hold
        try saving(DictationShortcut(keyCode: 61, keyName: "Right Option")) {
            let rig = Rig()
            defer { rig.services.forEach { $0.stop() } }
            rig.grant(false)
            let service = try #require(rig.services.first)
            service.adoptLockedRecording(startedAt: 7)
            rig.system.isProcessTrusted = true
            rig.system.refusesTaps = true
            #expect(rig.delegate.activateRecordingMode(mode).error != nil)
            #expect(service.lockedTakeStart == 7)
        }
    }

    @Test(arguments: [true, false])
    func editByVoiceYieldsItsKeysToTheDictationShortcut(claimed: Bool) throws {
        let voiceEdit = try #require(VoiceEditShortcut.controlOptionE.shortcut)
        let flags = CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue
        let dictation = DictationShortcut(keyCode: claimed ? 14 : 2, modifiers: flags, keyName: claimed ? "E" : "D")
        saving(dictation, voiceEdit: .controlOptionE) {
            let rig = Rig()
            rig.delegate.registerGlobalShortcuts()
            #expect(rig.global.contains(voiceEdit) != claimed)
            #expect(rig.global.contains(.pasteLast))
        }
    }
}
