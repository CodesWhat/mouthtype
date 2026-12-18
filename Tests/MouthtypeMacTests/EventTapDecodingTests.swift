import CoreGraphics
import Foundation
import Testing
@testable import MouthtypeMac

/// `handleTapEvent` and the sample decoding, driven with synthesized events that are never posted and no real tap.
@Suite struct EventTapDecodingTests {
    private struct Rig {
        let context: TapContext
        let shared: TapShared
        let stream: AsyncStream<TapMessage>
        let sink: AsyncStream<TapMessage>.Continuation

        init(
            role: TapRole, swallowedKey: UInt16? = nil, tracksFnFlag: Bool = false, idleKeysReported: Bool = false,
            shortcut: DictationShortcut? = nil, mouseButton: Int64? = nil
        ) {
            let (stream, sink) = AsyncStream.makeStream(of: TapMessage.self)
            let shared = TapShared()
            self.stream = stream
            self.sink = sink
            self.shared = shared
            self.context = TapContext(
                role: role, sink: sink, swallowedKey: swallowedKey, shared: shared, tracksFnFlag: tracksFnFlag,
                idleKeysReported: idleKeysReported, shortcut: shortcut, mouseButton: mouseButton)
        }

        func messages() async -> [TapMessage] {
            sink.finish()
            var all: [TapMessage] = []
            for await message in stream { all.append(message) }
            return all
        }

        var userInput: UInt64 { shared.userInput.load(ordering: .relaxed) }
        var held: Bool { shared.hotkeyHeld.load(ordering: .relaxed) }
        var swallowed: Int { shared.swallowed.load(ordering: .relaxed) }
        var pending: [UInt16: TapPending] { shared.pending.withLock { $0 } }
    }

    private func keyEvent(_ keyCode: CGKeyCode, down: Bool = true, flags: CGEventFlags = [], autorepeat: Bool = false) throws -> CGEvent {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: down))
        event.flags = flags
        if autorepeat { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        return event
    }

    private func mouseEvent(_ type: CGEventType, button: Int64, stamped: Bool = false) throws -> CGEvent {
        let event = try #require(
            CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: .center))
        event.setIntegerValueField(.mouseEventButtonNumber, value: button)
        if stamped { event.setIntegerValueField(.eventSourceUserData, value: SyntheticEvents.stamp) }
        return event
    }

    private let command = CGEventFlags.maskCommand
    private func shortcutK() -> DictationShortcut {
        DictationShortcut(keyCode: 40, modifiers: CGEventFlags.maskCommand.rawValue, keyName: "K")
    }

    // MARK: Sample decoding

    @Test func theKindMapsTheThreeKeyboardTypesAndNothingElse() {
        #expect(TapSample.Kind(.flagsChanged) == .flagsChanged)
        #expect(TapSample.Kind(.keyDown) == .keyDown)
        #expect(TapSample.Kind(.keyUp) == .keyUp)
        #expect(TapSample.Kind(.otherMouseDown) == nil)
        #expect(TapSample.Kind(.tapDisabledByTimeout) == nil)
    }

    @Test func aSampleCarriesFlagsKeyCodeAndAutorepeat() throws {
        let event = try keyEvent(40, flags: [.maskCommand, .maskShift], autorepeat: true)
        let sample = try #require(TapSample(type: .keyDown, event: event))
        #expect(sample.keyCode == 40)
        #expect(sample.flags & CGEventFlags.maskCommand.rawValue != 0)
        #expect(sample.flags & CGEventFlags.maskShift.rawValue != 0)
        #expect(sample.isAutorepeat)
    }

    @Test func aFlagsChangedSampleIsNeverAnAutorepeat() throws {
        let event = try keyEvent(63, autorepeat: true)
        let sample = try #require(TapSample(type: .flagsChanged, event: event))
        #expect(sample.kind == .flagsChanged)
        #expect(!sample.isAutorepeat)
    }

    @Test @MainActor func theTapMasksHoldOnlyTheIntendedMouseEvents() {
        let down = CGEventMask(1) << CGEventType.otherMouseDown.rawValue
        let left = CGEventMask(1) << CGEventType.leftMouseDown.rawValue
        let right = CGEventMask(1) << CGEventType.rightMouseDown.rawValue
        #expect(EventTap.pointerMask & (down | left | right) == down | left | right)
        #expect(EventTap.pointerMask & (CGEventMask(1) << CGEventType.otherMouseUp.rawValue) == 0)
        #expect(EventTap.triggerButtonMask & down != 0)
        #expect(EventTap.triggerButtonMask & (CGEventMask(1) << CGEventType.otherMouseUp.rawValue) != 0)
        #expect(EventTap.triggerButtonMask & (CGEventMask(1) << CGEventType.otherMouseDragged.rawValue) != 0)
        #expect(EventTap.triggerButtonMask & (left | right) == 0)
    }

    // MARK: Mouse role

    @Test func theTriggerButtonIsSwallowedAndReportedWithItsDirection() async throws {
        let rig = Rig(role: .mouse, mouseButton: 3)
        let down = try mouseEvent(.otherMouseDown, button: 3)
        #expect(handleTapEvent(type: .otherMouseDown, event: down, context: rig.context) == nil)
        let up = try mouseEvent(.otherMouseUp, button: 3)
        #expect(handleTapEvent(type: .otherMouseUp, event: up, context: rig.context) == nil)
        let messages = await rig.messages()
        let directions = messages.compactMap { message -> Bool? in
            if case let .mouse(sample) = message { return sample.isDown }
            return nil
        }
        #expect(directions == [true, false])
    }

    @Test func aDragOfTheTriggerButtonIsSwallowedWithoutAReport() async throws {
        let rig = Rig(role: .mouse, mouseButton: 3)
        let drag = try mouseEvent(.otherMouseDragged, button: 3)
        #expect(handleTapEvent(type: .otherMouseDragged, event: drag, context: rig.context) == nil)
        #expect(await rig.messages().isEmpty)
    }

    @Test func anotherButtonOrOurOwnStampedEventPassesThrough() async throws {
        let rig = Rig(role: .mouse, mouseButton: 3)
        let other = try mouseEvent(.otherMouseDown, button: 4)
        #expect(handleTapEvent(type: .otherMouseDown, event: other, context: rig.context)?.takeUnretainedValue() === other)
        let stamped = try mouseEvent(.otherMouseDown, button: 3, stamped: true)
        #expect(handleTapEvent(type: .otherMouseDown, event: stamped, context: rig.context)?.takeUnretainedValue() === stamped)
        #expect(await rig.messages().isEmpty)
    }

    @Test func aMouseTapWithNoButtonConfiguredPassesEverythingThrough() async throws {
        let rig = Rig(role: .mouse, mouseButton: nil)
        let event = try mouseEvent(.otherMouseDown, button: 3)
        #expect(handleTapEvent(type: .otherMouseDown, event: event, context: rig.context)?.takeUnretainedValue() === event)
        #expect(await rig.messages().isEmpty)
    }

    // MARK: Pointer presses

    @Test func aRealClickCountsAsInputAndAStampedOneDoesNot() async throws {
        let rig = Rig(role: .flags)
        for type in [CGEventType.leftMouseDown, .rightMouseDown, .otherMouseDown] {
            let click = try mouseEvent(type, button: 0)
            #expect(handleTapEvent(type: type, event: click, context: rig.context)?.takeUnretainedValue() === click)
        }
        #expect(rig.userInput == 3)
        let stamped = try mouseEvent(.leftMouseDown, button: 0, stamped: true)
        #expect(handleTapEvent(type: .leftMouseDown, event: stamped, context: rig.context)?.takeUnretainedValue() === stamped)
        #expect(rig.userInput == 3)
        #expect(await rig.messages().isEmpty)
    }

    // MARK: Flags role

    @Test func aFlagsRoleModifierChangeIsReportedAndPassedThrough() async throws {
        let rig = Rig(role: .flags)
        let event = try keyEvent(63, flags: .maskSecondaryFn)
        let result = handleTapEvent(type: .flagsChanged, event: event, context: rig.context)
        #expect(result?.takeUnretainedValue() === event)
        let messages = await rig.messages()
        #expect(messages.count == 1)
        if case let .sample(.flags, sample) = messages.first {
            #expect(sample.kind == .flagsChanged && sample.keyCode == 63)
        } else {
            Issue.record("expected a flags sample, got \(messages)")
        }
        #expect(rig.userInput == 0)
    }

    @Test func theFnFlagDrivesTheHeldStateOnlyWhenItIsTracked() throws {
        let tracking = Rig(role: .flags, tracksFnFlag: true)
        let down = try keyEvent(63, flags: .maskSecondaryFn)
        _ = handleTapEvent(type: .flagsChanged, event: down, context: tracking.context)
        #expect(tracking.held)
        let up = try keyEvent(63)
        _ = handleTapEvent(type: .flagsChanged, event: up, context: tracking.context)
        #expect(!tracking.held)

        let ignoring = Rig(role: .flags, tracksFnFlag: false)
        _ = handleTapEvent(type: .flagsChanged, event: down, context: ignoring.context)
        #expect(!ignoring.held)
    }

    @Test func aStampedEventIsCountedButNeverChangesTheHeldState() async throws {
        let rig = Rig(role: .flags, tracksFnFlag: true)
        let event = try keyEvent(63, flags: .maskSecondaryFn)
        event.setIntegerValueField(.eventSourceUserData, value: SyntheticEvents.stamp)
        let result = handleTapEvent(type: .flagsChanged, event: event, context: rig.context)
        #expect(result?.takeUnretainedValue() === event)
        #expect(rig.shared.stampedSeen.load(ordering: .relaxed) == 1)
        #expect(!rig.held)
        #expect(await rig.messages().isEmpty)
    }

    // MARK: Keys role, remap mode

    @Test func theRemappedKeyHoldsOnDownAndReleasesOnUp() async throws {
        let rig = Rig(role: .keys, swallowedKey: 80)
        let down = try keyEvent(80)
        #expect(handleTapEvent(type: .keyDown, event: down, context: rig.context) == nil)
        #expect(rig.held)
        let up = try keyEvent(80, down: false)
        #expect(handleTapEvent(type: .keyUp, event: up, context: rig.context) == nil)
        #expect(!rig.held)
        #expect(rig.swallowed == 2)
        #expect(rig.pending.isEmpty)
        #expect(await rig.messages().count == 2)
        #expect(rig.userInput == 0)
    }

    @Test func anIdleKeyPassesUnreportedButStillCountsAsTyping() async throws {
        let rig = Rig(role: .keys, swallowedKey: 80)
        let event = try keyEvent(0)
        #expect(handleTapEvent(type: .keyDown, event: event, context: rig.context)?.takeUnretainedValue() === event)
        #expect(rig.userInput == 1)
        #expect(await rig.messages().isEmpty)
    }

    @Test func idleKeysAreReportedWhenDiagnosticsAskForThem() async throws {
        let rig = Rig(role: .keys, swallowedKey: 80, idleKeysReported: true)
        let event = try keyEvent(0)
        #expect(handleTapEvent(type: .keyDown, event: event, context: rig.context)?.takeUnretainedValue() === event)
        #expect(await rig.messages().count == 1)
    }

    @Test func anFnComboIsSwallowedAndItsKeyUpFollowsWithoutAnEmulator() async throws {
        let rig = Rig(role: .keys, swallowedKey: 80)
        rig.shared.hotkeyHeld.store(true, ordering: .relaxed)
        let down = try keyEvent(126)
        #expect(handleTapEvent(type: .keyDown, event: down, context: rig.context) == nil)
        guard case .emulated = rig.pending[126] else {
            Issue.record("expected an emulated pending entry, got \(rig.pending)")
            return
        }
        // With no emulator nothing is posted, so the emulated counter stays at zero.
        #expect(rig.shared.emulated.load(ordering: .relaxed) == 0)
        // The replacement reaches the app, so it counts as typing.
        #expect(rig.userInput == 1)
        let up = try keyEvent(126, down: false)
        #expect(handleTapEvent(type: .keyUp, event: up, context: rig.context) == nil)
        #expect(rig.pending[126] == nil)
        #expect(rig.swallowed == 2)
        _ = await rig.messages()
    }

    @Test func fnSpaceWhileRecordingIsSwallowedAndItsRepeatsStaySilent() async throws {
        let rig = Rig(role: .keys, swallowedKey: 80)
        rig.shared.hotkeyHeld.store(true, ordering: .relaxed)
        rig.shared.recording.store(true, ordering: .relaxed)
        let down = try keyEvent(49)
        #expect(handleTapEvent(type: .keyDown, event: down, context: rig.context) == nil)
        #expect(rig.pending[49] == .swallowed)
        let repeated = try keyEvent(49, autorepeat: true)
        #expect(handleTapEvent(type: .keyDown, event: repeated, context: rig.context) == nil)
        let up = try keyEvent(49, down: false)
        #expect(handleTapEvent(type: .keyUp, event: up, context: rig.context) == nil)
        #expect(rig.pending[49] == nil)
        #expect(rig.swallowed == 3)
        #expect(await rig.messages().count == 1)
    }

    @Test func aStampedKeyIsCountedAsSeenAndPassedThrough() async throws {
        let rig = Rig(role: .keys, swallowedKey: 80, idleKeysReported: true)
        let event = try keyEvent(80)
        event.setIntegerValueField(.eventSourceUserData, value: SyntheticEvents.stamp)
        #expect(handleTapEvent(type: .keyDown, event: event, context: rig.context)?.takeUnretainedValue() === event)
        #expect(rig.shared.stampedSeen.load(ordering: .relaxed) == 1)
        #expect(rig.swallowed == 0)
        #expect(rig.userInput == 0)
        #expect(await rig.messages().isEmpty)
    }

    // MARK: Keys role, custom shortcut

    @Test func theShortcutKeyWithItsModifiersIsHeldSwallowedAndReleased() async throws {
        let rig = Rig(role: .keys, shortcut: shortcutK())
        let down = try keyEvent(40, flags: command)
        #expect(handleTapEvent(type: .keyDown, event: down, context: rig.context) == nil)
        #expect(rig.held)
        #expect(rig.pending[40] == .shortcut)
        let repeated = try keyEvent(40, flags: command, autorepeat: true)
        #expect(handleTapEvent(type: .keyDown, event: repeated, context: rig.context) == nil)
        let up = try keyEvent(40, down: false, flags: command)
        #expect(handleTapEvent(type: .keyUp, event: up, context: rig.context) == nil)
        #expect(!rig.held)
        #expect(rig.pending[40] == nil)
        // Down and up are delivered; the repeat is swallowed silently.
        #expect(await rig.messages().count == 2)
        #expect(rig.userInput == 0)
    }

    @Test func theShortcutKeyWithoutItsModifiersIsOrdinaryTyping() async throws {
        let rig = Rig(role: .keys, shortcut: shortcutK())
        let event = try keyEvent(40)
        #expect(handleTapEvent(type: .keyDown, event: event, context: rig.context)?.takeUnretainedValue() === event)
        #expect(!rig.held)
        #expect(rig.pending.isEmpty)
        #expect(rig.userInput == 1)
        #expect(await rig.messages().count == 1)
    }

    @Test func aShortcutTapPassesTheFlagsRolePrivateEventsThroughUnreported() async throws {
        let rig = Rig(role: .flags, shortcut: shortcutK())
        let event = try keyEvent(55, flags: command)
        #expect(handleTapEvent(type: .flagsChanged, event: event, context: rig.context)?.takeUnretainedValue() === event)
        #expect(!rig.held)
        #expect(await rig.messages().isEmpty)
    }

    @Test func escapeCancelsARecordingUnderAShortcutToo() async throws {
        let rig = Rig(role: .keys, shortcut: shortcutK())
        rig.shared.recording.store(true, ordering: .relaxed)
        let event = try keyEvent(CGKeyCode(TapPolicy.escapeKeyCode))
        #expect(handleTapEvent(type: .keyDown, event: event, context: rig.context) == nil)
        #expect(await rig.messages().count == 1)
    }

    // MARK: Disabled taps

    @Test func aDisabledTapReportsItsOwnRole() async throws {
        for role in [TapRole.flags, .keys, .mouse] {
            let rig = Rig(role: role)
            let event = try keyEvent(0)
            _ = handleTapEvent(type: .tapDisabledByUserInput, event: event, context: rig.context)
            let messages = await rig.messages()
            if case let .disabled(reported) = messages.first {
                #expect(reported == role)
            } else {
                Issue.record("expected .disabled(\(role)), got \(messages)")
            }
        }
    }
}
