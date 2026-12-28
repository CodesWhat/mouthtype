// Adapted from Parrot (https://github.com/humanitas-labs/parrot, 0eb4708), MIT License, Copyright (c) 2026 Humanitas Labs.
import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

/// Where an input delivers what it captures. Called on the input's own realtime thread.
struct InputSink: Sendable {
    /// One buffer at the input's own format, the host time its first frame
    /// was captured, and the host time of the callback (`HostClock`
    /// nanoseconds).
    var deliver: @Sendable (_ pcm: AVAudioPCMBuffer, _ firstFrame: UInt64, _ now: UInt64) -> Void
    /// The input route changed; the recording must be discarded.
    var routeChanged: @Sendable () -> Void
    /// The input failed to produce a buffer it was due.
    var inputFailed: @Sendable () -> Void
}

/// Capture through a Core Audio AUHAL input unit, without
/// `AVAudioEngine`'s graph on top.
///
/// Per press the unit is bound to the default input, set to deliver Float32
/// at the device's own rate, and started; `AudioCapture` converts to 16 kHz.
/// On release it is stopped and, unless `keepsPrepared`, disposed.
///
/// The one exception is opt-in (`BluetoothMicReady`): after a take on a
/// Bluetooth input a prepared unit keeps running for the chosen time, so the
/// next take uses it without another start. A take whose latest render failed,
/// that had none, or whose callbacks had stopped by its end, leaves the unit stopped instead. The microphone indicator is on for
/// that time. Nothing is rendered or delivered between takes, and the next take
/// gets no buffer captured before it began. The unit is stopped early when the
/// setting, the chosen microphone or the device changes, the screen goes away,
/// or the app quits (`releaseReady`).
///
/// With `keepsPrepared` the unit stays built and initialized between presses.
/// Outside that exception it is not running: no callback fires, and the
/// microphone indicator is off. A press only starts it. The unit is rebuilt
/// on the next press if the default input or its format changed meanwhile.
///
/// Every Core Audio call returns a status, and 0 Hz, 0 channel and
/// non-finite formats are refused before the unit is configured with them.
/// Mid-recording, the default input moving to another device or the device
/// going away is reported through the sink, so the recording is discarded
/// instead of returned partial. A new rate or channel count on the same
/// device is followed instead: AUHAL does not resample input, so the unit is
/// restarted in the new format and the recording continues, missing only the
/// few tens of milliseconds the restart takes.
///
/// `start`, `stop`, every reaction to a device change and the end of a wait run
/// on one private queue, so a change arriving during a release cannot race it.
/// Once `stop` returns, no delivery is in progress and none follows.
///
/// `@unchecked Sendable`: every stored property below `control` is read and
/// written only on that serial queue, and `keepsPrepared` and `driver` are
/// immutable `let`s.
final class HALInput: @unchecked Sendable {
    /// What a device notification means for a unit built for one input.
    enum Change: Equatable {
        /// Nothing the unit depends on changed.
        case none
        /// The same device now runs at this rate or channel count.
        case format(InputDevice)
        /// The default input is another device, the device went away, or it
        /// now reports a format that cannot be recorded.
        case route
    }

    let keepsPrepared: Bool

    private let driver: HALDriver
    private let control = DispatchQueue(label: "mouthtype.capture.hal")
    // Everything below is touched only on `control`.
    private var unit: AudioUnit?
    /// The device as the unit was built or last re-formatted for.
    private var built: InputDevice?
    /// What the unit delivers.
    private var delivering: InputDevice?
    private var context: RenderContext?
    private var watcher: DeviceWatcher?
    /// The input changed while idle; rebuild before the next start.
    private var stale = false
    private var followsDefault = true
    /// The wait keeping the unit running after a take, if one is.
    private var hold = MicReadyHold()
    /// `releaseReady` or a change of choice arrived, so the take in progress stops the unit when it ends.
    private var released = false

    init(keepsPrepared: Bool, driver: HALDriver = .coreAudio) {
        self.keepsPrepared = keepsPrepared
        self.driver = driver
    }

    deinit {
        // Nothing else holds this now, so nothing runs on `control` for it;
        // and deinit may itself run there, where a sync would deadlock.
        teardown()
    }

    func prepare(device: InputDevice, followsDefault: Bool) throws {
        try control.sync {
            guard context?.isRecording != true else { return }
            self.followsDefault = followsDefault
            try prepare(device: device)
        }
    }

    func start(device: InputDevice, followsDefault: Bool = true, sink: InputSink) throws -> InputDevice {
        try control.sync {
            self.followsDefault = followsDefault
            try prepare(device: device)
            guard let unit, let context, let delivering else { throw CaptureError.noInputDevice }

            // A unit still running from the last take is used as it is, and takes nothing captured before now.
            let running = hold.isWaiting && driver.isRunning(unit)
            hold.cancel()
            released = false
            context.gate.begin(sink, notBefore: running ? driver.now() : nil)
            if !running {
                let status = driver.start(unit)
                guard status == noErr else {
                    context.gate.end()
                    teardown()
                    throw CaptureError.engineStartFailed(Self.error(status, "AudioOutputUnitStart"))
                }
            }
            return delivering
        }
    }

    func stop() {
        control.sync {
            guard let unit, let context else { return }
            if context.isRecording {
                if !waits(unit) {
                    // Returns once the device's IO has stopped: no callback after it.
                    driver.stop(unit)
                }
                // Returns once nothing is being delivered, whether or not the unit still runs.
                context.gate.end()
            }
            if !keepsPrepared { teardown() }
        }
    }

    /// Stops a unit kept running after a take, and keeps a take in progress from leaving one. With `wait` it is done on
    /// return unless `control` is stuck for over a second; without, the caller doesn't wait for a start or stop already
    /// under way.
    func releaseReady(wait: Bool) {
        let release: @Sendable () -> Void = { [self] in
            released = true
            stopWaiting()
        }
        guard wait else { return control.async(execute: release) }
        // Bounded, because a quit waits here and `control` may be inside a Core Audio call that doesn't return.
        let done = DispatchSemaphore(value: 0)
        control.async {
            release()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 1)
    }

    /// The setting for keeping the unit running changed.
    func readySettingChanged() {
        control.async { [self] in
            guard hold.isWaiting else { return }
            if let next = hold.settingChanged(to: driver.setting(), now: driver.now()) {
                schedule(next)
            } else if let unit {
                driver.stop(unit)
            }
        }
    }

    /// Whether a unit is running with no take, waiting for the next one.
    var isKeptReady: Bool { control.sync { hold.isWaiting } }

    /// What a device notification does, run now.
    func deviceChanged() { control.sync { inputChanged() } }

    /// Whether the take ending now leaves `unit` running, starting the wait if so. On `control`.
    private func waits(_ unit: AudioUnit) -> Bool {
        // A unit whose input is failing or silent is stopped, so the next take starts it again.
        guard keepsPrepared, !stale, !released, let built, context?.gate.isDelivering(at: driver.now()) == true else { return false }
        let setting = driver.setting()
        guard setting != .off, driver.isRunning(unit), !driver.screenAway(),
            let wait = hold.takeEnded(transport: driver.transport(built.id), setting: setting, now: driver.now())
        else { return false }
        schedule(wait)
        return true
    }

    /// On `control`.
    private func schedule(_ wait: MicReadyHold.Wait) {
        driver.schedule(wait.seconds) { [weak self] in
            guard let self else { return }
            control.async { if self.hold.isCurrent(wait) { self.stopWaiting() } }
        }
    }

    /// Stops a waiting unit and leaves it built. On `control`.
    private func stopWaiting() {
        guard hold.isWaiting else { return }
        hold.cancel()
        if let unit { driver.stop(unit) }
    }

    /// Builds the unit for `device` unless it is already built for it and
    /// nothing has changed since. On `control`.
    private func prepare(device: InputDevice) throws {
        if unit != nil, !stale, built.map({ Self.sameInput($0, device) }) == true {
            return
        }
        teardown()

        let fresh = try driver.build(device)
        unit = fresh.unit
        context = fresh.context
        built = device
        delivering = InputDevice(sampleRate: fresh.format.sampleRate, channels: fresh.format.channelCount, id: device.id)
        stale = false
        let control = self.control
        watcher = DeviceWatcher(device: device.id) { [weak self] in
            guard let self else { return }
            control.async { self.inputChanged() }
        }
    }

    /// Creates, configures and initializes a unit for `device`, without starting it.
    static func build(device: InputDevice) throws -> HALBuiltUnit {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw CaptureError.engineStartFailed(Self.error(-1, "AudioComponentFindNext"))
        }
        var instance: AudioUnit?
        try Self.check(AudioComponentInstanceNew(component, &instance), "AudioComponentInstanceNew")
        guard let unit = instance else { throw CaptureError.engineStartFailed(Self.error(-1, "AudioComponentInstanceNew")) }

        do {
            let format = try Self.configure(unit, device: device)
            let context = RenderContext(unit: unit, pcm: try Self.buffer(for: unit, format: format))
            var callback = AURenderCallbackStruct(
                inputProc: halInputCallback,
                inputProcRefCon: Unmanaged.passUnretained(context).toOpaque()
            )
            try Self.check(
                AudioUnitSetProperty(
                    unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                    &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)
                ), "SetInputCallback")
            try Self.check(AudioUnitInitialize(unit), "AudioUnitInitialize")
            return HALBuiltUnit(unit: unit, context: context, format: format)
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
    }

    /// A device notification arrived. On `control`.
    private func inputChanged() {
        guard let built else { return }
        let recording = context?.isRecording == true
        switch Self.classify(built: built, current: driver.snapshot(built.id), followsDefault: followsDefault) {
        case .none:
            // A higher-priority input connecting changes the choice without changing this device.
            // Only a Bluetooth unit is ever kept, so no other input pays for the device scan.
            if recording || hold.isWaiting, driver.setting() != .off, driver.transport(built.id) == "bluetooth",
                !driver.isChosen(built.id)
            {
                released = true
                stopWaiting()
            }
        case .route:
            stale = true
            if recording { context?.routeChanged() } else { stopWaiting() }
        case .format(let now):
            if recording {
                reformat(to: now)
            } else {
                stale = true
                stopWaiting()
            }
        }
    }

    /// Restarts the running unit in the device's new format, keeping the
    /// recording. If that fails, the recording is discarded as a route
    /// change. On `control`.
    private func reformat(to device: InputDevice) {
        guard let unit, let context else { return }
        do {
            let format = try driver.reformat(unit, device, context)
            built = device
            delivering = InputDevice(sampleRate: format.sampleRate, channels: format.channelCount, id: device.id)
            Log.capture.info("input changed to \(format.sampleRate, format: .fixed(precision: 0), privacy: .public) Hz x \(format.channelCount, privacy: .public) mid-recording; continuing")
        } catch {
            Log.capture.error("could not follow the input's new format: \(String(describing: error), privacy: .public)")
            stale = true
            context.routeChanged()
        }
    }

    /// The Core Audio calls `restart` makes on a unit, so tests can run it on a unit with no device.
    struct RestartCalls: Sendable {
        var stop: @Sendable (AudioUnit) -> Void = { AudioOutputUnitStop($0) }
        var uninitialize: @Sendable (AudioUnit) -> Void = { AudioUnitUninitialize($0) }
        var configure: @Sendable (AudioUnit, InputDevice) throws -> AVAudioFormat = { try HALInput.configure($0, device: $1) }
        var initialize: @Sendable (AudioUnit) -> OSStatus = { AudioUnitInitialize($0) }
        var start: @Sendable (AudioUnit) -> OSStatus = { AudioOutputUnitStart($0) }
    }

    /// Stops `unit`, configures it for `device`'s new format with a matching buffer in `context`, and starts it again.
    /// Returns what it now delivers.
    static func restart(
        _ unit: AudioUnit, device: InputDevice, context: RenderContext, calls: RestartCalls = RestartCalls()
    ) throws -> AVAudioFormat {
        calls.stop(unit)
        calls.uninitialize(unit)
        let format = try calls.configure(unit, device)
        context.replace(try buffer(for: unit, format: format))
        try check(calls.initialize(unit), "AudioUnitInitialize")
        try check(calls.start(unit), "AudioOutputUnitStart")
        return format
    }

    /// Enables input only, binds the device, and sets the client format:
    /// Float32, non-interleaved, at the device's rate (AUHAL does not
    /// resample input), with at most two channels. Returns that format.
    private static func configure(_ unit: AudioUnit, device: InputDevice) throws -> AVAudioFormat {
        var on: UInt32 = 1
        var off: UInt32 = 0
        let flagSize = UInt32(MemoryLayout<UInt32>.size)
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, flagSize), "EnableIO input")
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, flagSize), "EnableIO output")
        var id = device.id
        try check(
            AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                &id, UInt32(MemoryLayout<AudioDeviceID>.size)
            ), "CurrentDevice")

        // What the device delivers into the unit.
        var hardware = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware, &size), "input format")
        guard let client = clientFormat(sampleRate: hardware.mSampleRate, channels: hardware.mChannelsPerFrame) else {
            throw CaptureError.invalidInputFormat(sampleRate: hardware.mSampleRate, channels: hardware.mChannelsPerFrame)
        }
        var asbd = client.streamDescription.pointee
        try check(
            AudioUnitSetProperty(
                unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                &asbd, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            ), "client format")
        return client
    }

    /// A render buffer in `format` large enough for any slice the unit asks for.
    private static func buffer(for unit: AudioUnit, format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        var maxFrames: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, &size)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(maxFrames, 8192)) else {
            throw CaptureError.invalidInputFormat(sampleRate: format.sampleRate, channels: format.channelCount)
        }
        return pcm
    }

    /// The format the unit delivers for an input at `sampleRate` with
    /// `channels`, or nil if that input cannot be recorded (0 Hz, 0 channels,
    /// not finite). Channels past the second are dropped.
    static func clientFormat(sampleRate: Double, channels: UInt32) -> AVAudioFormat? {
        guard (try? InputDevice.validate(sampleRate: sampleRate, channels: channels)) != nil else { return nil }
        return AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(min(channels, 2)),
            interleaved: false
        )
    }

    /// Whether a unit built for `built` can record `current` as is.
    static func sameInput(_ built: InputDevice, _ current: InputDevice) -> Bool {
        built.id == current.id && built.sampleRate == current.sampleRate && built.channels == current.channels
    }

    /// What `current`, a fresh read of the input, means for a unit built for
    /// `built`.
    static func classify(built: InputDevice, current: DeviceWatcher.Snapshot, followsDefault: Bool = true) -> Change {
        guard (!followsDefault || current.defaultInput == built.id), current.isAlive else { return .route }
        if sameInput(built, current.device) { return .none }
        guard (try? InputDevice.validate(sampleRate: current.device.sampleRate, channels: current.device.channels)) != nil else {
            return .route
        }
        return .format(current.device)
    }

    /// Stops and disposes of the unit. On `control`.
    private func teardown() {
        watcher = nil
        if let unit {
            if context?.isRecording == true || hold.isWaiting {
                driver.stop(unit)
                context?.gate.end()
            }
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        hold.cancel()
        unit = nil
        context = nil
        built = nil
        delivering = nil
    }

    private static func check(_ status: OSStatus, _ step: String) throws {
        guard status != noErr else { return }
        throw CaptureError.engineStartFailed(error(status, step))
    }

    private static func error(_ status: OSStatus, _ step: String) -> NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [NSLocalizedDescriptionKey: step])
    }
}

/// What the render callback needs, shared between the realtime thread and
/// the control queue.
///
/// `@unchecked Sendable`: the non-Sendable AVAudioPCMBuffer `pcm` is only
/// touched under `lock`; `unit` is an immutable handle.
final class RenderContext: @unchecked Sendable {
    /// `AudioUnitRender`, or a test's stand-in for it.
    typealias Pull =
        @Sendable (
            AudioUnit, UnsafeMutablePointer<AudioUnitRenderActionFlags>, UnsafePointer<AudioTimeStamp>, UInt32, UInt32,
            UnsafeMutablePointer<AudioBufferList>
        ) -> OSStatus

    let unit: AudioUnit
    let gate = SinkGate()
    private let lock = NSLock()
    private var pcm: AVAudioPCMBuffer
    private let pull: Pull
    private let clock: @Sendable () -> UInt64

    init(
        unit: AudioUnit, pcm: AVAudioPCMBuffer,
        pull: @escaping Pull = { AudioUnitRender($0, $1, $2, $3, $4, $5) },
        clock: @escaping @Sendable () -> UInt64 = { HostClock.now() }
    ) {
        self.unit = unit
        self.pcm = pcm
        self.pull = pull
        self.clock = clock
    }

    var isRecording: Bool { gate.current != nil }

    /// A buffer in the unit's new format. Only while the unit is stopped.
    func replace(_ pcm: AVAudioPCMBuffer) {
        // Renders in the old format say nothing about the new one.
        gate.renderFailed()
        lock.lock()
        defer { lock.unlock() }
        self.pcm = pcm
    }

    /// Discards the recording in progress, if any.
    func routeChanged() { gate.current?.routeChanged() }

    func render(
        _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        _ timestamp: UnsafePointer<AudioTimeStamp>,
        _ bus: UInt32,
        _ frames: UInt32
    ) -> OSStatus {
        let now = clock()
        lock.lock()
        let pcm = self.pcm
        lock.unlock()
        let stamp = timestamp.pointee
        let firstFrame =
            stamp.mFlags.contains(.hostTimeValid)
            ? HostClock.nanoseconds(fromHostTime: stamp.mHostTime)
            : now &- UInt64(Double(frames) / pcm.format.sampleRate * 1_000_000_000)
        // With no take, or a buffer from before it, nothing is read from the unit.
        return gate.deliver(firstFrame: firstFrame) { sink in
            guard frames <= pcm.frameCapacity else {
                gate.renderFailed()
                sink.inputFailed()
                return noErr
            }
            pcm.frameLength = frames
            let buffers = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
            for i in 0..<buffers.count {
                buffers[i].mDataByteSize = frames * UInt32(MemoryLayout<Float>.size)
            }
            let status = pull(unit, flags, timestamp, bus, frames, pcm.mutableAudioBufferList)
            // Recorded before the sink hears of it, as it may stop the take.
            guard status == noErr else {
                gate.renderFailed()
                sink.inputFailed()
                return status
            }
            gate.rendered(lasting: Double(frames) / pcm.format.sampleRate, at: now)
            sink.deliver(pcm, firstFrame, now)
            return noErr
        }
    }
}

private let halInputCallback: AURenderCallback = { refCon, flags, timestamp, bus, frames, _ in
    Unmanaged<RenderContext>.fromOpaque(refCon).takeUnretainedValue().render(flags, timestamp, bus, frames)
}

/// Listens for the changes that matter to a built unit: the default input
/// switching, the device's rate or input channels changing, or the device
/// disappearing, and calls `changed`, which re-reads and decides. Listeners
/// are removed when this is released.
final class DeviceWatcher {
    /// A fresh read of the input a unit was built for.
    struct Snapshot: Equatable {
        var defaultInput: AudioDeviceID?
        var isAlive: Bool
        var device: InputDevice
    }

    private let queue = DispatchQueue(label: "mouthtype.capture.device-watcher")
    private var registrations: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    init(device: AudioDeviceID, changed: @escaping @Sendable () -> Void) {
        let block: AudioObjectPropertyListenerBlock = { _, _ in changed() }
        let system = AudioObjectID(kAudioObjectSystemObject)
        add(system, kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, block)
        add(system, kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, block)
        add(device, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, block)
        add(device, kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeInput, block)
        add(device, kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, block)
    }

    deinit {
        for (object, address, block) in registrations {
            var address = address
            AudioObjectRemovePropertyListenerBlock(object, &address, queue, block)
        }
    }

    private func add(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope,
        _ block: @escaping AudioObjectPropertyListenerBlock
    ) {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        if AudioObjectAddPropertyListenerBlock(object, &address, queue, block) == noErr {
            registrations.append((object, address, block))
        }
    }

    /// Reads the default input and `id`'s presence, rate and channels now.
    static func snapshot(of id: AudioDeviceID) -> Snapshot {
        Snapshot(
            defaultInput: InputDevice.defaultInputID(),
            isAlive: isAlive(id),
            device: InputDevice(
                sampleRate: InputDevice.nominalSampleRate(id),
                channels: InputDevice.inputChannels(id),
                id: id
            )
        )
    }

    private static func isAlive(_ id: AudioDeviceID) -> Bool {
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &alive) == noErr else { return false }
        return alive != 0
    }
}
