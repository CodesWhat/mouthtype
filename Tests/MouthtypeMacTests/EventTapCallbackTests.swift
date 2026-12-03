import CoreGraphics
import Foundation
import Testing
@testable import MouthtypeMac

@Suite struct EventTapCallbackTests {
    private struct Rig {
        let context: TapContext
        let shared: TapShared
        let stream: AsyncStream<TapMessage>
        let sink: AsyncStream<TapMessage>.Continuation

        init(role: TapRole, swallowedKey: UInt16? = nil) {
            let (stream, sink) = AsyncStream.makeStream(of: TapMessage.self)
            let shared = TapShared()
            self.stream = stream
            self.sink = sink
            self.shared = shared
            self.context = TapContext(role: role, sink: sink, swallowedKey: swallowedKey, shared: shared)
        }

        /// Everything the callback yielded so far.
        func messages() async -> [TapMessage] {
            sink.finish()
            var all: [TapMessage] = []
            for await message in stream { all.append(message) }
            return all
        }
    }

    private func keyEvent(_ keyCode: CGKeyCode, down: Bool = true) throws -> CGEvent {
        try #require(CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: down))
    }

    private func isSample(_ message: TapMessage, role: TapRole, keyCode: UInt16) -> Bool {
        if case let .sample(sampleRole, sample) = message { return sampleRole == role && sample.keyCode == keyCode }
        return false
    }

    @Test func aTapDisabledByTimeoutIsReportedAndPassedThrough() async throws {
        for type in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] {
            let rig = Rig(role: .keys)
            let event = try keyEvent(0)
            let result = handleTapEvent(type: type, event: event, context: rig.context)
            #expect(result?.takeUnretainedValue() === event)
            let messages = await rig.messages()
            #expect(messages.count == 1)
            if case .disabled(.keys) = messages.first {} else { Issue.record("expected .disabled(.keys), got \(messages)") }
        }
    }

    @Test func aFlagsRoleKeyDownIsCountedAndPassedThroughUntouched() async throws {
        let rig = Rig(role: .flags)
        let event = try keyEvent(0)
        event.flags = [.maskShift]
        let before = rig.shared.userInput.load(ordering: .relaxed)
        let result = handleTapEvent(type: .keyDown, event: event, context: rig.context)
        #expect(result?.takeUnretainedValue() === event)
        #expect(event.flags == [.maskShift])
        #expect(rig.shared.userInput.load(ordering: .relaxed) == before + 1)
        #expect(await rig.messages().isEmpty)
    }

    @Test func aSwallowedEventReturnsNilAndIsDelivered() async throws {
        let rig = Rig(role: .keys, swallowedKey: 80)
        let event = try keyEvent(80)
        let result = handleTapEvent(type: .keyDown, event: event, context: rig.context)
        #expect(result == nil)
        #expect(rig.shared.swallowed.load(ordering: .relaxed) == 1)
        let messages = await rig.messages()
        #expect(messages.count == 1)
        #expect(messages.allSatisfy { isSample($0, role: .keys, keyCode: 80) })
    }

    @Test func escapeWhileRecordingIsSwallowed() async throws {
        let rig = Rig(role: .keys)
        rig.shared.recording.store(true, ordering: .relaxed)
        let event = try keyEvent(CGKeyCode(TapPolicy.escapeKeyCode))
        #expect(handleTapEvent(type: .keyDown, event: event, context: rig.context) == nil)
    }

    @Test func aPassedEventIsReturnedUnmodified() async throws {
        let rig = Rig(role: .keys, swallowedKey: 80)
        let event = try keyEvent(0)
        event.flags = [.maskCommand]
        let result = handleTapEvent(type: .keyDown, event: event, context: rig.context)
        #expect(result?.takeUnretainedValue() === event)
        #expect(event.flags == [.maskCommand])
        #expect(event.getIntegerValueField(.keyboardEventKeycode) == 0)
        #expect(rig.shared.swallowed.load(ordering: .relaxed) == 0)
    }

    @Test func escapeWhileProcessingIsReportedButNeverSwallowed() async throws {
        let rig = Rig(role: .keys)
        rig.shared.processing.store(true, ordering: .relaxed)
        let event = try keyEvent(CGKeyCode(TapPolicy.escapeKeyCode))
        let result = handleTapEvent(type: .keyDown, event: event, context: rig.context)
        #expect(result?.takeUnretainedValue() === event)
        let messages = await rig.messages()
        #expect(messages.count == 1)
    }
}
