import AppKit
import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import Synchronization
import Testing
@testable import MouthtypeMac

private let headset = InputDevice(sampleRate: 48_000, channels: 1, id: 0xBEEF)

/// The Core Audio side of `HALInput`, faked. Its unit is a format converter that is never initialized or connected to a
/// device: starting and stopping are counted, and a render that reaches it fails, so a test can tell audio was asked for.
private final class FakeHardware: Sendable {
    struct State {
        var builds = 0
        var starts = 0
        var stops = 0
        var running = false
        var startStatus: OSStatus = noErr
        var transport = "bluetooth"
        var transportReads = 0
        var setting = BluetoothMicReady.oneMinute
        var chosen = true
        var chosenReads = 0
        /// What a render returns. Nil asks the fake unit, which fails.
        var renderStatus: OSStatus?
        var restart: [String] = []
        var failing: String?
        var away = false
        /// The fake clock in mach ticks. It stands still until `advance` moves it.
        var hostTime = mach_absolute_time()
        var snapshot = DeviceWatcher.Snapshot(defaultInput: nil, isAlive: true, device: headset)
        var timers: [(seconds: TimeInterval, fire: @Sendable () -> Void)] = []
    }

    let state = Mutex(State())
    private let built = Mutex<RenderContext?>(nil)
    private let delivered = Mutex(0)
    private let failed = Mutex(0)

    var builds: Int { state.withLock { $0.builds } }
    var starts: Int { state.withLock { $0.starts } }
    var stops: Int { state.withLock { $0.stops } }
    var timers: [TimeInterval] { state.withLock { $0.timers.map(\.seconds) } }
    var context: RenderContext {
        get throws {
            let context = built.withLock { $0 }
            return try #require(context)
        }
    }
    var deliveries: Int { delivered.withLock { $0 } }
    var failures: Int { failed.withLock { $0 } }

    func set(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }
    var hostTime: UInt64 { state.withLock { $0.hostTime } }
    /// The fake clock in `HostClock` nanoseconds. A buffer stamped `hostTime` reads as captured exactly now.
    var now: UInt64 { HostClock.nanoseconds(fromHostTime: hostTime) }
    func advance(seconds: UInt64) { advance(milliseconds: seconds * 1000) }
    func advance(milliseconds: UInt64) { set { $0.hostTime += AudioConvertNanosToHostTime(milliseconds * 1_000_000) } }

    /// Runs timer `index`, stale or not, as the scheduler would.
    func fire(_ index: Int) { state.withLock { $0.timers[index].fire }() }

    var sink: InputSink {
        InputSink(
            deliver: { [self] _, _, _ in delivered.withLock { $0 += 1 } }, routeChanged: {},
            inputFailed: { [self] in failed.withLock { $0 += 1 } })
    }

    /// Records a render of the take in progress as having succeeded, without delivering a buffer.
    func renderSucceeded() throws {
        try context.gate.rendered(lasting: 1, at: now)
    }

    /// `HALInput.restart`'s Core Audio calls, logged instead of made. `failing` names one that fails.
    func restartCalls() -> HALInput.RestartCalls {
        let log: @Sendable (String) -> OSStatus = { [self] step in
            state.withLock {
                $0.restart.append(step)
                return $0.failing == step ? -1 : noErr
            }
        }
        var calls = HALInput.RestartCalls()
        calls.stop = { [self] _ in
            _ = log("stop")
            state.withLock { $0.running = false }
        }
        calls.uninitialize = { _ in _ = log("uninitialize") }
        calls.configure = { _, device in
            guard log("configure") == noErr else { throw CaptureError.noInputDevice }
            return try #require(HALInput.clientFormat(sampleRate: device.sampleRate, channels: device.channels))
        }
        calls.initialize = { _ in log("initialize") }
        calls.start = { [self] _ in
            let status = log("start")
            if status == noErr { state.withLock { $0.running = true } }
            return status
        }
        return calls
    }

    /// What the realtime callback does for a buffer stamped `captured` (mach ticks), by default now. `noErr` when the unit
    /// isn't asked.
    func render(at captured: UInt64? = nil, frames: UInt32 = 512) throws -> OSStatus {
        var flags = AudioUnitRenderActionFlags()
        var stamp = AudioTimeStamp()
        stamp.mFlags = .hostTimeValid
        stamp.mHostTime = captured ?? hostTime
        return try context.render(&flags, &stamp, 1, frames)
    }

    func input(
        reformat: (@Sendable (AudioUnit, InputDevice, RenderContext) throws -> AVAudioFormat)? = nil
    ) -> HALInput {
        var driver = HALDriver()
        driver.build = { [self] _ in
            var description = AudioComponentDescription(
                componentType: kAudioUnitType_FormatConverter, componentSubType: kAudioUnitSubType_AUConverter,
                componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
            var instance: AudioUnit?
            let found = AudioComponentFindNext(nil, &description)
            let component = try #require(found)
            let status = AudioComponentInstanceNew(component, &instance)
            try #require(status == noErr)
            let unit = try #require(instance)
            let format = try #require(HALInput.clientFormat(sampleRate: 48_000, channels: 1))
            let context = RenderContext(
                unit: unit, pcm: try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)),
                pull: { [self] unit, flags, timestamp, bus, frames, list in
                    state.withLock { $0.renderStatus } ?? AudioUnitRender(unit, flags, timestamp, bus, frames, list)
                },
                clock: { [self] in now })
            built.withLock { $0 = context }
            state.withLock {
                $0.builds += 1
                $0.running = false
            }
            return HALBuiltUnit(unit: unit, context: context, format: format)
        }
        driver.reformat = { [self] unit, device, context in
            try HALInput.restart(unit, device: device, context: context, calls: restartCalls())
        }
        if let reformat { driver.reformat = reformat }
        driver.start = { [self] _ in
            state.withLock {
                guard $0.startStatus == noErr else { return $0.startStatus }
                $0.starts += 1
                $0.running = true
                return noErr
            }
        }
        driver.stop = { [self] _ in
            state.withLock {
                $0.stops += 1
                $0.running = false
            }
        }
        driver.isRunning = { [self] _ in state.withLock { $0.running } }
        driver.snapshot = { [self] _ in state.withLock { $0.snapshot } }
        driver.transport = { [self] _ in
            state.withLock {
                $0.transportReads += 1
                return $0.transport
            }
        }
        driver.isChosen = { [self] _ in
            state.withLock {
                $0.chosenReads += 1
                return $0.chosen
            }
        }
        driver.screenAway = { [self] in state.withLock { $0.away } }
        driver.setting = { [self] in state.withLock { $0.setting } }
        driver.now = { [self] in now }
        driver.schedule = { [self] seconds, fire in state.withLock { $0.timers.append((seconds, fire)) } }
        return HALInput(keepsPrepared: true, driver: driver)
    }
}

extension HALInput {
    /// Starts a take that has had a successful render.
    fileprivate func take(_ hardware: FakeHardware, followsDefault: Bool = false) throws {
        _ = try start(device: headset, followsDefault: followsDefault, sink: hardware.sink)
        try hardware.renderSucceeded()
    }
}

/// Reports the thread that drops the last reference to it.
private final class SinkProbe: Sendable {
    private let released: @Sendable (String?) -> Void
    init(released: @escaping @Sendable (String?) -> Void) { self.released = released }
    deinit { released(Thread.current.name) }

    /// A sink that alone holds a new probe.
    static func sink(released: @escaping @Sendable (String?) -> Void) -> InputSink {
        let probe = SinkProbe(released: released)
        return InputSink(deliver: { _, _, _ in }, routeChanged: { [probe] in _ = probe }, inputFailed: {})
    }
}

@Suite struct BluetoothMicReadyPolicyTests {
    @Test func thePreferenceRoundTripsAndAnUnknownValueIsOff() throws {
        let suite = "bluetooth-mic-ready-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(BluetoothMicReady.current(defaults) == .off)
        for value in BluetoothMicReady.allCases {
            BluetoothMicReady.set(value, in: defaults)
            #expect(BluetoothMicReady.current(defaults) == value)
            #expect(defaults.string(forKey: "keepBluetoothMicReady") == value.rawValue)
        }
        defaults.set("tenMinutes", forKey: BluetoothMicReady.key)
        #expect(BluetoothMicReady.current(defaults) == .off)
        defaults.set(5, forKey: BluetoothMicReady.key)
        #expect(BluetoothMicReady.current(defaults) == .off)
    }

    @Test func onlyABluetoothInputWithTheSettingOnIsKept() {
        func remaining(_ transport: String, _ setting: BluetoothMicReady, _ elapsed: TimeInterval = 0) -> TimeInterval? {
            MicReadyHold.remaining(transport: transport, setting: setting, elapsed: elapsed)
        }
        for transport in ["built-in", "usb", "virtual", "aggregate", "other"] {
            #expect(remaining(transport, .fiveMinutes) == nil, "\(transport)")
        }
        #expect(remaining("bluetooth", .off) == nil)
        #expect(remaining("bluetooth", .oneMinute) == 60)
        #expect(remaining("bluetooth", .fiveMinutes, 100) == 200)
        #expect(remaining("bluetooth", .oneMinute, 60) == nil)
        #expect(remaining("bluetooth", .oneMinute, 90) == nil)
    }

    @Test func aWaitThatWasCancelledOrReplacedNoLongerSpeaksForTheUnit() throws {
        var hold = MicReadyHold()
        var wait = hold.takeEnded(transport: "bluetooth", setting: .oneMinute, now: 0)
        let first = try #require(wait)
        #expect(hold.isWaiting && hold.isCurrent(first))
        hold.cancel()
        #expect(!hold.isWaiting && !hold.isCurrent(first))
        wait = hold.takeEnded(transport: "bluetooth", setting: .oneMinute, now: 1)
        let second = try #require(wait)
        #expect(hold.isCurrent(second) && !hold.isCurrent(first))
        wait = hold.settingChanged(to: .fiveMinutes, now: 10_000_000_001)
        let third = try #require(wait)
        #expect(third.seconds == 290)
        #expect(hold.isCurrent(third) && !hold.isCurrent(second))
        #expect(hold.settingChanged(to: .off, now: 10_000_000_001) == nil)
        #expect(!hold.isWaiting && !hold.isCurrent(third))
        #expect(hold.settingChanged(to: .oneMinute, now: 10_000_000_001) == nil)
    }
}

@Suite(.timeLimit(.minutes(1))) struct BluetoothMicReadyInputTests {
    @Test func offStopsAtOnceAndAsksNothingAboutTheDevice() throws {
        let hardware = FakeHardware()
        hardware.set { $0.setting = .off }
        let input = hardware.input()
        try input.take(hardware)
        input.stop()
        #expect(hardware.stops == 1 && !input.isKeptReady)
        #expect(hardware.timers.isEmpty && hardware.state.withLock { $0.transportReads } == 0)
        try input.take(hardware)
        #expect(hardware.starts == 2)
    }

    @Test(arguments: ["built-in", "usb", "other"])
    func anotherTransportStopsAtOnce(transport: String) throws {
        let hardware = FakeHardware()
        hardware.set { $0.transport = transport }
        let input = hardware.input()
        try input.take(hardware)
        input.stop()
        #expect(hardware.stops == 1 && !input.isKeptReady && hardware.timers.isEmpty)
    }

    @Test(arguments: [(BluetoothMicReady.oneMinute, 60.0), (.fiveMinutes, 300.0)])
    func aBluetoothUnitWaitsAndThenStops(setting: BluetoothMicReady, seconds: Double) throws {
        let hardware = FakeHardware()
        hardware.set { $0.setting = setting }
        let input = hardware.input()
        try input.take(hardware)
        input.stop()
        #expect(hardware.stops == 0 && input.isKeptReady)
        #expect(hardware.timers == [seconds])
        // Between takes the unit isn't asked for audio and nothing is delivered.
        #expect(try hardware.render() == noErr)
        #expect(hardware.deliveries == 0 && hardware.failures == 0)

        hardware.fire(0)
        #expect(!input.isKeptReady && hardware.stops == 1)
        try input.take(hardware)
        #expect(hardware.starts == 2 && hardware.builds == 1)
    }

    @Test func aTakeDuringTheWaitUsesTheRunningUnitAndAStaleTimerLeavesItAlone() throws {
        let hardware = FakeHardware()
        let input = hardware.input()
        try input.take(hardware)
        input.stop()

        try input.take(hardware)
        #expect(hardware.starts == 1 && !input.isKeptReady)
        hardware.fire(0)
        #expect(!input.isKeptReady && hardware.stops == 0)
        #expect(try hardware.context.gate.current != nil)

        input.stop()
        #expect(hardware.timers.count == 2 && input.isKeptReady)
        hardware.fire(0)
        #expect(input.isKeptReady && hardware.stops == 0)
        hardware.fire(1)
        #expect(!input.isKeptReady && hardware.stops == 1)
    }

    @Test func stoppingAndCancellingATakeBothLeaveTheUnitReady() async throws {
        let hardware = FakeHardware()
        let input = hardware.input()
        let capture = AudioCapture(input: input, resolveInput: { CaptureInputSelection(device: headset, followsDefault: false) })
        let lease = CaptureLease(owner: .dictation)

        try await capture.start(keyDownAtNanos: hardware.now, lease: lease)
        try hardware.renderSucceeded()
        _ = try await capture.stop(lease)
        #expect(input.isKeptReady && hardware.stops == 0)

        try await capture.start(keyDownAtNanos: hardware.now, lease: lease)
        try hardware.renderSucceeded()
        #expect(await capture.cancel(lease))
        #expect(input.isKeptReady && hardware.stops == 0 && hardware.starts == 1)
        #expect(hardware.timers.count == 2)

        hardware.set { $0.setting = .off }
        capture.readySettingChanged()
        #expect(!input.isKeptReady && hardware.stops == 1)

        hardware.set { $0.setting = .oneMinute }
        try await capture.start(keyDownAtNanos: hardware.now, lease: lease)
        try hardware.renderSucceeded()
        _ = try await capture.stop(lease)
        capture.releaseReadyInput(wait: true)
        #expect(!input.isKeptReady && hardware.stops == 2)
    }

    @Test func aWarmTakeGetsNothingCapturedBeforeItBegan() throws {
        let hardware = FakeHardware()
        let input = hardware.input()
        try input.take(hardware)
        input.stop()

        let before = hardware.hostTime
        hardware.advance(milliseconds: 1)
        try input.take(hardware)
        #expect(try hardware.render(at: before) == noErr)
        #expect(hardware.failures == 0, "an earlier buffer is dropped without being read")
        #expect(try hardware.render() != noErr)
        #expect(hardware.failures == 1, "a buffer from within the take is read")
    }

    @Test func aColdTakeKeepsABufferStampedBeforeTheSink() throws {
        let hardware = FakeHardware()
        let input = hardware.input()
        let before = hardware.hostTime
        hardware.advance(milliseconds: 1)
        try input.take(hardware)
        #expect(try hardware.render(at: before) != noErr)
        #expect(hardware.failures == 1)
    }

    enum Event: CaseIterable, Sendable {
        case off, shorterThanWaited, microphoneChosen, choiceMoved, newFormat, deviceGone, defaultMoved, otherDevice, quit
    }

    @Test(arguments: Event.allCases)
    func theWaitingUnitStopsAtOnce(event: Event) throws {
        let hardware = FakeHardware()
        hardware.set {
            $0.setting = .fiveMinutes
            $0.snapshot.defaultInput = headset.id
        }
        let input = hardware.input()
        try input.take(hardware, followsDefault: true)
        input.stop()
        #expect(input.isKeptReady && hardware.stops == 0)

        var otherDevice = headset
        otherDevice.id = 0xF00D
        switch event {
        case .off:
            hardware.set { $0.setting = .off }
            input.readySettingChanged()
        case .shorterThanWaited:
            hardware.advance(seconds: 90)
            hardware.set { $0.setting = .oneMinute }
            input.readySettingChanged()
        case .microphoneChosen:
            input.releaseReady(wait: false)
        case .choiceMoved:
            hardware.set { $0.chosen = false }
            input.deviceChanged()
        case .newFormat:
            hardware.set { $0.snapshot.device.sampleRate = 16_000 }
            input.deviceChanged()
        case .deviceGone:
            hardware.set { $0.snapshot.isAlive = false }
            input.deviceChanged()
        case .defaultMoved:
            hardware.set { $0.snapshot.defaultInput = otherDevice.id }
            input.deviceChanged()
        case .otherDevice:
            try input.prepare(device: otherDevice, followsDefault: true)
        case .quit:
            input.releaseReady(wait: true)
        }
        #expect(!input.isKeptReady && hardware.stops == 1)
        hardware.fire(0)
        #expect(!input.isKeptReady && hardware.stops == 1 && hardware.starts == 1)

        try input.take(hardware, followsDefault: true)
        #expect(hardware.starts == 2, "the next take is a normal start")
    }

    @MainActor @Test(arguments: ["willSleep", "screensDidSleep", "screenLocked", "sessionResigned", "didWake"])
    func sleepLockAndAnInactiveSessionStopTheWaitingUnit(event: String) throws {
        let workspace = NotificationCenter()
        let distributed = NotificationCenter()
        let hardware = FakeHardware()
        let input = hardware.input()
        let interruptions = MicReadyInterruptions(workspaceCenter: workspace, distributedCenter: distributed) {
            input.releaseReady(wait: false)
        }
        try input.take(hardware)
        input.stop()
        #expect(input.isKeptReady)

        switch event {
        case "willSleep": workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        case "screensDidSleep": workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        case "screenLocked": distributed.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        case "sessionResigned": workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        default: workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        }
        #expect(!input.isKeptReady && hardware.stops == 1 && hardware.starts == 1)
        withExtendedLifetime(interruptions) {}
    }

    @Test func anotherDeviceComingOrGoingKeepsTheWait() throws {
        let hardware = FakeHardware()
        let input = hardware.input()
        try input.take(hardware)
        input.stop()
        input.deviceChanged()
        #expect(input.isKeptReady && hardware.stops == 0)
    }

    @Test func aLongerOrStillRunningShorterSettingReschedules() throws {
        let hardware = FakeHardware()
        let input = hardware.input()
        try input.take(hardware)
        input.stop()

        hardware.advance(seconds: 30)
        hardware.set { $0.setting = .fiveMinutes }
        input.readySettingChanged()
        #expect(input.isKeptReady)
        #expect(abs(hardware.timers[1] - 270) < 5)
        hardware.fire(0)
        #expect(input.isKeptReady && hardware.stops == 0)

        hardware.set { $0.setting = .oneMinute }
        input.readySettingChanged()
        #expect(input.isKeptReady)
        #expect(abs(hardware.timers[2] - 30) < 5)
        hardware.fire(1)
        #expect(input.isKeptReady && hardware.stops == 0)
        hardware.fire(2)
        #expect(!input.isKeptReady && hardware.stops == 1)
    }

    @Test(arguments: [true, false])
    func aReleaseDuringATakeStopsTheUnitWhenItEnds(releasedByChoice: Bool) throws {
        let hardware = FakeHardware()
        let input = hardware.input()
        try input.take(hardware)
        if releasedByChoice {
            hardware.set { $0.chosen = false }
            input.deviceChanged()
            hardware.set { $0.chosen = true }
        } else {
            input.releaseReady(wait: false)
        }
        #expect(hardware.stops == 0, "the take itself carries on")
        input.stop()
        #expect(hardware.stops == 1 && !input.isKeptReady && hardware.timers.isEmpty)

        try input.take(hardware)
        input.stop()
        #expect(hardware.starts == 2 && input.isKeptReady)
    }

    @Test func aTakeEndingWithTheScreenAwayDoesNotWait() throws {
        let hardware = FakeHardware()
        hardware.set { $0.away = true }
        let input = hardware.input()
        try input.take(hardware)
        input.stop()
        #expect(hardware.stops == 1 && !input.isKeptReady && hardware.timers.isEmpty)
    }

    @Test func aWaitingUnitThatStoppedByItselfIsStartedAgain() throws {
        let hardware = FakeHardware()
        let input = hardware.input()
        try input.take(hardware)
        input.stop()
        hardware.set { $0.running = false }
        try input.take(hardware)
        #expect(hardware.starts == 2 && hardware.builds == 1)
    }

    @Test func aFailedStartOnAWaitingUnitTearsItDownAndThrows() throws {
        let hardware = FakeHardware()
        let input = hardware.input()
        try input.take(hardware)
        input.stop()
        hardware.set {
            $0.running = false
            $0.startStatus = -1
        }
        #expect(throws: CaptureError.self) { try input.take(hardware) }
        #expect(!input.isKeptReady)
        #expect(try hardware.context.gate.current == nil)
        hardware.set { $0.startStatus = noErr }
        try input.take(hardware)
        #expect(hardware.builds == 2 && hardware.starts == 2)
    }

    @Test func droppingTheInputStopsAWaitingUnit() throws {
        let hardware = FakeHardware()
        do {
            let input = hardware.input()
            try input.take(hardware)
            input.stop()
            #expect(hardware.stops == 0)
        }
        #expect(hardware.stops == 1)
    }

    @Test(arguments: ["bluetooth", "built-in"])
    func stopReturnsOnlyAfterADeliveryInProgressAndNothingFollows(transport: String) throws {
        let hardware = FakeHardware()
        hardware.set { $0.transport = transport }
        let input = hardware.input()
        let entered = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        let stopped = DispatchSemaphore(value: 0)
        let log = Mutex<[String]>([])
        let sink = InputSink(
            deliver: { _, _, _ in
                entered.signal()
                finish.wait()
                log.withLock { $0.append("delivered") }
            }, routeChanged: {}, inputFailed: {})
        _ = try input.start(device: headset, followsDefault: false, sink: sink)
        let gate = try hardware.context.gate
        let realtime: @Sendable () -> Void = {
            _ = gate.deliver(firstFrame: hardware.now) { sink in
                gate.rendered(lasting: 1, at: hardware.now)
                if let pcm = try? makePCM(sampleRate: 48_000, channels: 1, frames: 16) { sink.deliver(pcm, 0, 0) }
                return noErr
            }
        }

        Thread.detachNewThread(realtime)
        entered.wait()
        Thread.detachNewThread {
            input.stop()
            log.withLock { $0.append("stopped") }
            stopped.signal()
        }
        #expect(stopped.wait(timeout: .now() + 0.2) == .timedOut, "stop waits for the delivery")
        finish.signal()
        #expect(stopped.wait(timeout: .now() + 10) == .success)
        #expect(log.withLock { $0 } == ["delivered", "stopped"])

        // A callback after stop finds no sink, whether or not the unit still runs.
        realtime()
        #expect(log.withLock { $0 } == ["delivered", "stopped"])
        #expect(input.isKeptReady == (transport == "bluetooth"))
    }

    @Test func aCallbackThatAsksForAStopFromAnotherThreadDoesNotDeadlock() throws {
        let hardware = FakeHardware()
        let input = hardware.input()
        let stopped = DispatchSemaphore(value: 0)
        let overlapped = Mutex(false)
        let sink = InputSink(
            deliver: { _, _, _ in }, routeChanged: {},
            inputFailed: {
                DispatchQueue.global().async {
                    input.stop()
                    stopped.signal()
                }
                // The callback stays until the stop has cleared the sink, and so is waiting for this callback.
                guard let gate = try? hardware.context.gate else { return }
                let deadline = Date().addingTimeInterval(10)
                while gate.current != nil, Date() < deadline { usleep(1000) }
                let waiting = gate.current == nil && stopped.wait(timeout: .now() + 0.2) == .timedOut
                overlapped.withLock { $0 = waiting }
            })
        _ = try input.start(device: headset, followsDefault: false, sink: sink)
        // More frames than the buffer holds: the callback reports a failed input.
        #expect(try hardware.render(frames: 8192) == noErr)
        #expect(overlapped.withLock { $0 }, "stop waits for the callback that asked for it")
        #expect(stopped.wait(timeout: .now() + 10) == .success)
        #expect(hardware.stops == 1 && !input.isKeptReady)
    }

    enum FailedTake: CaseIterable, Sendable {
        case noCallbacks, onlyFailures, failedAfterSuccess, tooManyFrames
    }

    @Test(arguments: FailedTake.allCases)
    func aTakeWithoutAWorkingInputStopsTheUnit(take: FailedTake) throws {
        let hardware = FakeHardware()
        let input = hardware.input()
        _ = try input.start(device: headset, followsDefault: false, sink: hardware.sink)
        switch take {
        case .noCallbacks: break
        case .onlyFailures: #expect(try hardware.render() != noErr)
        case .failedAfterSuccess:
            hardware.set { $0.renderStatus = noErr }
            #expect(try hardware.render() == noErr)
            hardware.set { $0.renderStatus = -1 }
            #expect(try hardware.render() == -1)
        case .tooManyFrames:
            hardware.set { $0.renderStatus = noErr }
            #expect(try hardware.render() == noErr)
            #expect(try hardware.render(frames: 8192) == noErr)
        }
        input.stop()
        #expect(hardware.stops == 1 && !input.isKeptReady && hardware.timers.isEmpty)

        try input.take(hardware)
        #expect(hardware.starts == 2 && hardware.builds == 1, "the next take starts the unit again")
    }

    @Test func aTakeWhoseCallbacksStoppedWithoutAnErrorIsNotKept() throws {
        let hardware = FakeHardware()
        hardware.set { $0.renderStatus = noErr }
        let input = hardware.input()
        _ = try input.start(device: headset, followsDefault: false, sink: hardware.sink)
        #expect(try hardware.render() == noErr)
        hardware.advance(seconds: 3)
        input.stop()
        #expect(hardware.stops == 1 && !input.isKeptReady && hardware.timers.isEmpty)
    }

    @Test(arguments: [(0.032, 500), (0.0107, 500), (0.2, 2000)])
    func theInputCountsAsStoppedAfterTenBuffersAndNeverUnderHalfASecond(buffer: Double, milliseconds: UInt64) {
        let gate = SinkGate()
        #expect(!gate.isDelivering(at: 0))
        gate.rendered(lasting: buffer, at: 1_000_000_000)
        let limit = 1_000_000_000 + milliseconds * 1_000_000
        #expect(gate.isDelivering(at: limit - 1_000_000))
        #expect(!gate.isDelivering(at: limit + 1_000_000))
        gate.renderFailed()
        #expect(!gate.isDelivering(at: 1_000_000_000))
    }

    /// Callbacks deliver zeros here, as for someone who says nothing, and keep coming through a pause.
    @Test(arguments: [(true, true), (false, true), (true, false), (false, false)])
    func aQuietOrPausedTakeIsKeptOnlyWhileCallbacksArrive(paused: Bool, callbacksContinue: Bool) async throws {
        let hardware = FakeHardware()
        hardware.set { $0.renderStatus = noErr }
        let input = hardware.input()
        let capture = AudioCapture(input: input, resolveInput: { CaptureInputSelection(device: headset, followsDefault: false) })
        let lease = CaptureLease(owner: .dictation)

        try await capture.start(keyDownAtNanos: hardware.now, lease: lease)
        #expect(try hardware.render() == noErr)
        if paused { capture.setPaused(true, lease: lease) }
        hardware.advance(seconds: 30)
        if callbacksContinue { #expect(try hardware.render() == noErr) }
        _ = try await capture.stop(lease)

        #expect(input.isKeptReady == callbacksContinue)
        #expect(hardware.stops == (callbacksContinue ? 0 : 1))
    }

    @Test func aFormatChangeRestartsTheUnitInOrder() throws {
        let hardware = FakeHardware()
        let input = hardware.input()
        try input.take(hardware)
        var changed = headset
        changed.sampleRate = 16_000
        hardware.set { $0.snapshot.device = changed }
        input.deviceChanged()
        #expect(hardware.state.withLock { $0.restart } == ["stop", "uninitialize", "configure", "initialize", "start"])
        // The next callback renders into the new buffer: its length in seconds follows the new rate.
        hardware.set { $0.renderStatus = noErr }
        #expect(try hardware.render(frames: 1600) == noErr)
        hardware.advance(milliseconds: 800)
        input.stop()
        #expect(input.isKeptReady, "1600 frames at 16 kHz allow a full second")
    }

    @Test(arguments: ["configure", "initialize", "start"])
    func aRestartThatFailsDiscardsTheTake(step: String) throws {
        let hardware = FakeHardware()
        hardware.set { $0.failing = step }
        let input = hardware.input()
        let routeChanges = Mutex(0)
        let sink = InputSink(
            deliver: { _, _, _ in }, routeChanged: { routeChanges.withLock { $0 += 1 } }, inputFailed: {})
        _ = try input.start(device: headset, followsDefault: false, sink: sink)
        try hardware.renderSucceeded()
        hardware.set { $0.snapshot.device.sampleRate = 16_000 }
        input.deviceChanged()
        #expect(routeChanges.withLock { $0 } == 1)
        input.stop()
        #expect(!input.isKeptReady)
        try input.take(hardware)
        #expect(hardware.builds == 2, "the unit is built again")
    }

    /// The driver's own restart, on the fake's converter unit, which refuses the input settings.
    @Test func theRealRestartReportsAUnitItCannotConfigure() throws {
        let hardware = FakeHardware()
        let input = hardware.input(reformat: HALDriver().reformat)
        let routeChanges = Mutex(0)
        let sink = InputSink(
            deliver: { _, _, _ in }, routeChanged: { routeChanges.withLock { $0 += 1 } }, inputFailed: {})
        _ = try input.start(device: headset, followsDefault: false, sink: sink)
        hardware.set { $0.snapshot.device.sampleRate = 16_000 }
        input.deviceChanged()
        #expect(routeChanges.withLock { $0 } == 1)
        input.stop()
        #expect(!input.isKeptReady)
    }

    @Test func aTakeWhoseLatestRenderWorkedIsKept() throws {
        let hardware = FakeHardware()
        let input = hardware.input()
        _ = try input.start(device: headset, followsDefault: false, sink: hardware.sink)
        #expect(try hardware.render() != noErr)
        hardware.set { $0.renderStatus = noErr }
        #expect(try hardware.render() == noErr)
        #expect(hardware.deliveries == 1)
        input.stop()
        #expect(hardware.stops == 0 && input.isKeptReady)
    }

    @Test func aWarmTakeDoesNotInheritTheLastTakesRenders() throws {
        let hardware = FakeHardware()
        let input = hardware.input()
        try input.take(hardware)
        input.stop()
        #expect(input.isKeptReady)
        _ = try input.start(device: headset, followsDefault: false, sink: hardware.sink)
        input.stop()
        #expect(hardware.stops == 1 && !input.isKeptReady)
    }

    @Test(arguments: [true, false])
    func aFormatChangeDuringAKeptTakeIsFollowed(renderedAfter: Bool) throws {
        let hardware = FakeHardware()
        let input = hardware.input()
        try input.take(hardware)
        input.stop()
        try input.take(hardware)

        var changed = headset
        changed.sampleRate = 16_000
        hardware.set { $0.snapshot.device = changed }
        input.deviceChanged()
        #expect(try hardware.context.gate.current != nil, "the take carries on")
        if renderedAfter {
            hardware.set { $0.renderStatus = noErr }
            #expect(try hardware.render() == noErr)
        }
        input.stop()
        #expect(input.isKeptReady == renderedAfter)
        #expect(hardware.stops == (renderedAfter ? 0 : 1))

        let delivering = try input.start(device: changed, followsDefault: false, sink: hardware.sink)
        #expect(delivering.sampleRate == 16_000)
        #expect(hardware.builds == 1 && hardware.starts == (renderedAfter ? 1 : 2))
    }

    @Test(arguments: [("built-in", 0), ("usb", 0), ("bluetooth", 1)])
    func onlyABluetoothInputIsCheckedForTheChoice(transport: String, reads: Int) throws {
        let hardware = FakeHardware()
        hardware.set { $0.transport = transport }
        let input = hardware.input()
        try input.take(hardware)
        input.deviceChanged()
        #expect(hardware.state.withLock { $0.chosenReads } == reads)
        input.stop()
    }

    @Test func aQuitDoesNotWaitOnABusyQueueForLong() throws {
        let hardware = FakeHardware()
        let input = hardware.input()
        let entered = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        let stopped = DispatchSemaphore(value: 0)
        let released = DispatchSemaphore(value: 0)
        let sink = InputSink(
            deliver: { _, _, _ in
                entered.signal()
                finish.wait()
            }, routeChanged: {}, inputFailed: {})
        _ = try input.start(device: headset, followsDefault: false, sink: sink)
        hardware.set { $0.renderStatus = noErr }
        let context = try hardware.context
        Thread.detachNewThread { _ = try? hardware.render() }
        entered.wait()
        // The stop holds the control queue until the delivery ends.
        Thread.detachNewThread {
            input.stop()
            stopped.signal()
        }
        let deadline = Date().addingTimeInterval(10)
        while context.gate.current != nil, Date() < deadline { usleep(1000) }
        Thread.detachNewThread {
            input.releaseReady(wait: true)
            released.signal()
        }
        #expect(released.wait(timeout: .now() + 10) == .success)
        #expect(stopped.wait(timeout: .now()) == .timedOut, "the queue was still busy")
        finish.signal()
        #expect(stopped.wait(timeout: .now() + 10) == .success)
    }

    @Test func theOldSinkIsLetGoByTheThreadThatEndsIt() {
        let gate = SinkGate()
        let entered = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        let ended = DispatchSemaphore(value: 0)
        let releasedOn = Mutex<String?>(nil)
        gate.begin(SinkProbe.sink { name in releasedOn.withLock { $0 = name } })

        let audio = Thread {
            _ = gate.deliver(firstFrame: 0) { _ in
                entered.signal()
                finish.wait()
                return noErr
            }
        }
        audio.name = "audio"
        audio.start()
        entered.wait()
        let control = Thread {
            gate.end()
            ended.signal()
        }
        control.name = "control"
        control.start()
        let deadline = Date().addingTimeInterval(10)
        while gate.current != nil, Date() < deadline { usleep(1000) }
        finish.signal()
        #expect(ended.wait(timeout: .now() + 10) == .success)
        #expect(releasedOn.withLock { $0 } == "control")
    }
}
