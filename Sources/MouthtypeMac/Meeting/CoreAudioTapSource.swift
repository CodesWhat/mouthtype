import AVFoundation
import CoreAudio
import Foundation
import Synchronization

enum MeetingSourceError: Error, Equatable {
    /// The named Core Audio call failed.
    case coreAudio(String, OSStatus)
    case unusableFormat
    case alreadyStarted
}

/// Frames on their way from the IOProc to the convert queue, each the average of the microphone's first two channels and
/// the average of the tap's. The tap's channels are taken to follow the sub-device's in an aggregate's input. The headers
/// don't promise that order.
///
/// `@unchecked Sendable`: one producer (the IOProc) and one consumer (the convert queue). A slot is the producer's until
/// `written` passes it and then the consumer's until `consumed` does, and both counts are atomics.
final class MeetingAudioRing: @unchecked Sendable {
    let capacity: Int
    let microphoneChannels: Int
    let computerChannels: Int
    /// Microphone and computer pairs.
    private let slots: UnsafeMutableBufferPointer<Float>
    private let written = Atomic<Int>(0)
    private let consumed = Atomic<Int>(0)
    private let dropped = Atomic<Int>(0)
    private let closed = Atomic<Bool>(false)

    init(capacity: Int, microphoneChannels: Int, computerChannels: Int) {
        self.capacity = capacity
        self.microphoneChannels = microphoneChannels
        self.computerChannels = computerChannels
        slots = .allocate(capacity: capacity * 2)
        slots.initialize(repeating: 0)
    }

    deinit { slots.deallocate() }

    /// Frames lost because the ring was full or their layout wasn't the expected one.
    var droppedFrames: Int { dropped.load(ordering: .relaxed) }
    /// Frames kept so far.
    var framesWritten: Int { written.load(ordering: .relaxed) }

    /// Nothing is written after this.
    func close() { closed.store(true, ordering: .releasing) }

    /// Frames written and not yet read. Only the consumer may ask.
    var unreadFrames: Int { written.load(ordering: .acquiring) - consumed.load(ordering: .relaxed) }

    /// Throws the unread frames away, counted as dropped. Only the consumer may call this.
    func dropUnread() {
        let end = written.load(ordering: .acquiring)
        dropped.wrappingAdd(end - consumed.load(ordering: .relaxed), ordering: .relaxed)
        consumed.store(end, ordering: .releasing)
    }

    /// Runs on the IO thread: no allocation, no lock. `list` holds interleaved Float32. A buffer that doesn't fit, or has
    /// another number of channels, is dropped whole and counted.
    func write(_ list: UnsafePointer<AudioBufferList>) {
        guard !closed.load(ordering: .acquiring) else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        var channels = 0
        var frames = Int.max
        var index = 0
        while index < buffers.count {
            let count = Int(buffers[index].mNumberChannels)
            if count > 0 {
                channels += count
                frames = min(frames, Int(buffers[index].mDataByteSize) / (count * MemoryLayout<Float>.size))
            }
            index += 1
        }
        guard channels > 0, frames > 0 else { return }
        let start = written.load(ordering: .relaxed)
        guard channels == microphoneChannels + computerChannels, capacity - (start - consumed.load(ordering: .acquiring)) >= frames
        else {
            dropped.wrappingAdd(frames, ordering: .relaxed)
            return
        }
        var frame = 0
        while frame < frames {
            let slot = (start + frame) % capacity * 2
            slots[slot] = 0
            slots[slot + 1] = 0
            frame += 1
        }
        // The microphone's later channels are left out, as in dictation.
        let used = min(microphoneChannels, 2)
        var first = 0
        index = 0
        while index < buffers.count {
            let count = Int(buffers[index].mNumberChannels)
            if let data = buffers[index].mData?.assumingMemoryBound(to: Float.self) {
                var channel = 0
                while channel < count {
                    let position = first + channel
                    if position < used || position >= microphoneChannels {
                        let side = position < used ? 0 : 1
                        let weight = 1 / Float(side == 0 ? used : computerChannels)
                        frame = 0
                        while frame < frames {
                            slots[(start + frame) % capacity * 2 + side] += data[frame * count + channel] * weight
                            frame += 1
                        }
                    }
                    channel += 1
                }
            }
            first += count
            index += 1
        }
        written.store(start + frames, ordering: .releasing)
    }

    /// Moves the oldest frames into `mixed`, microphone and computer added and clamped, and returns how many, with the
    /// loudest computer sample among them.
    func read(into mixed: UnsafeMutableBufferPointer<Float>) -> (frames: Int, computerPeak: Float) {
        let start = consumed.load(ordering: .relaxed)
        let frames = min(mixed.count, written.load(ordering: .acquiring) - start)
        var peak: Float = 0
        for frame in 0..<frames {
            let slot = (start + frame) % capacity * 2
            let computer = slots[slot + 1]
            mixed[frame] = max(-1, min(1, slots[slot] + computer))
            peak = max(peak, abs(computer))
        }
        consumed.store(start + frames, ordering: .releasing)
        return (frames, peak)
    }
}

private let meetingIOProc: AudioDeviceIOProc = { _, _, input, _, _, _, clientData in
    guard let clientData else { return noErr }
    Unmanaged<MeetingAudioRing>.fromOpaque(clientData).takeUnretainedValue().write(input)
    return noErr
}

/// What `CoreAudioTapSource` asks of Core Audio. Tests supply their own, so no tap is made and no microphone is opened.
struct CoreAudioTapDriver: Sendable {
    var authorization: @Sendable () -> AVAuthorizationStatus = { MicrophoneAccess.status }
    var microphone: @Sendable () throws -> CaptureInputSelection = { try CaptureInputSelection.current() }
    var deviceUID: @Sendable (AudioDeviceID) -> String? = { InputDevice.uid(of: $0) }
    /// This app as Core Audio knows it, nil when it has no process object.
    var ownProcess: @Sendable () throws -> AudioObjectID? = { try CoreAudioTapDriver.processObject(of: getpid()) }
    var createTap: @Sendable (CATapDescription) throws -> AudioObjectID = { description in
        var tap = AudioObjectID(kAudioObjectUnknown)
        try CoreAudioTapDriver.check(AudioHardwareCreateProcessTap(description, &tap), "AudioHardwareCreateProcessTap")
        return tap
    }
    var tapFormat: @Sendable (AudioObjectID) throws -> AudioStreamBasicDescription = { tap in
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        try CoreAudioTapDriver.check(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format), "kAudioTapPropertyFormat")
        return format
    }
    var createAggregate: @Sendable ([String: Any]) throws -> AudioObjectID = { description in
        var device = AudioObjectID(kAudioObjectUnknown)
        try CoreAudioTapDriver.check(
            AudioHardwareCreateAggregateDevice(description as CFDictionary, &device), "AudioHardwareCreateAggregateDevice")
        return device
    }
    var sampleRate: @Sendable (AudioObjectID) -> Double = { InputDevice.nominalSampleRate($0) }
    /// The format of each input stream of a device, in channel order.
    var inputStreams: @Sendable (AudioObjectID) throws -> [AudioStreamBasicDescription] = {
        try CoreAudioTapDriver.inputStreamFormats(of: $0)
    }
    /// `ConverterCache.convert`, false when the audio couldn't be converted.
    var convert: @Sendable (ConverterCache, AVAudioPCMBuffer, (UnsafeBufferPointer<Float>) -> Void) -> Bool = { $0.convert($1, $2) }
    /// The ring is not retained: the caller keeps it until the IOProc is destroyed.
    var createIOProc: @Sendable (AudioObjectID, MeetingAudioRing) throws -> AudioDeviceIOProcID = { device, ring in
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcID(device, meetingIOProc, Unmanaged.passUnretained(ring).toOpaque(), &proc)
        try CoreAudioTapDriver.check(status, "AudioDeviceCreateIOProcID")
        guard let proc else { throw MeetingSourceError.coreAudio("AudioDeviceCreateIOProcID", kAudioHardwareUnspecifiedError) }
        return proc
    }
    var start: @Sendable (AudioObjectID, AudioDeviceIOProcID) -> OSStatus = { AudioDeviceStart($0, $1) }
    var stop: @Sendable (AudioObjectID, AudioDeviceIOProcID) -> OSStatus = { AudioDeviceStop($0, $1) }
    var destroyIOProc: @Sendable (AudioObjectID, AudioDeviceIOProcID) -> OSStatus = { AudioDeviceDestroyIOProcID($0, $1) }
    var destroyAggregate: @Sendable (AudioObjectID) -> OSStatus = { AudioHardwareDestroyAggregateDevice($0) }
    var destroyTap: @Sendable (AudioObjectID) -> OSStatus = { AudioHardwareDestroyProcessTap($0) }
    /// Calls back on any change to the microphone or the default input, until the returned object is released.
    var watch: @Sendable (AudioDeviceID, @escaping @Sendable () -> Void) -> AnyObject = { DeviceWatcher(device: $0, changed: $1) }
    var snapshot: @Sendable (AudioDeviceID) -> DeviceWatcher.Snapshot = { DeviceWatcher.snapshot(of: $0) }
    var now: @Sendable () -> UInt64 = { HostClock.now() }
    /// How often the ring is converted.
    var drainInterval: DispatchTimeInterval = .milliseconds(100)

    static let coreAudio = CoreAudioTapDriver()

    private static func processObject(of pid: pid_t) throws -> AudioObjectID? {
        var pid = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        try check(status, "kAudioHardwarePropertyTranslatePIDToProcessObject")
        return object == kAudioObjectUnknown ? nil : object
    }

    private static func inputStreamFormats(of device: AudioObjectID) throws -> [AudioStreamBasicDescription] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size), "kAudioDevicePropertyStreams")
        var streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.stride)
        guard !streams.isEmpty else { return [] }
        let status = streams.withUnsafeMutableBytes { AudioObjectGetPropertyData(device, &address, 0, nil, &size, $0.baseAddress!) }
        try check(status, "kAudioDevicePropertyStreams")
        return try streams.prefix(Int(size) / MemoryLayout<AudioStreamID>.stride).map { stream in
            var format = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyVirtualFormat, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            try check(AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &format), "kAudioStreamPropertyVirtualFormat")
            return format
        }
    }

    private static func check(_ status: OSStatus, _ step: String) throws {
        guard status == noErr else { throw MeetingSourceError.coreAudio(step, status) }
    }
}

/// The chosen microphone and everything the Mac plays, through a process tap and a private aggregate device holding both.
/// The IOProc fills a `MeetingAudioRing`, and `control` converts what is there ten times a second.
///
/// `@unchecked Sendable`: every mutable stored property is read and written only on the serial `control` queue.
final class CoreAudioTapSource: MeetingAudioSource, @unchecked Sendable {
    static let stallLimit: TimeInterval = 5
    private static let ringSeconds: Double = 4
    private static let chunkFrames: AVAudioFrameCount = 4_096

    private let driver: CoreAudioTapDriver
    private let control = DispatchQueue(label: "mouthtype.meeting.tap")

    /// What exists in Core Audio, so each is destroyed once.
    private var tap: AudioObjectID?
    private var aggregate: AudioObjectID?
    private var ioProc: AudioDeviceIOProcID?
    private var feed: Feed?
    private var watcher: AnyObject?
    private var timer: DispatchSourceTimer?
    private var lost: TimeInterval = 0

    init(driver: CoreAudioTapDriver = .coreAudio) {
        self.driver = driver
    }

    deinit { destroy() }

    /// A mono mix of every process but `process`, seen by this app only and still heard by the user.
    static func tapDescription(excluding process: AudioObjectID?) -> CATapDescription {
        let description = CATapDescription(monoGlobalTapButExcludeProcesses: process.map { [$0] } ?? [])
        description.name = "Mouthtype meeting"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        return description
    }

    /// The microphone keeps the time and the tap is corrected to it. No tap auto start, which would hold the whole device,
    /// microphone included, until something played.
    static func aggregateDescription(microphoneUID: String, tapUID: String, deviceUID: String) -> [String: Any] {
        [
            kAudioAggregateDeviceNameKey: "Mouthtype meeting",
            kAudioAggregateDeviceUIDKey: deviceUID,
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceIsStackedKey: 0,
            kAudioAggregateDeviceMainSubDeviceKey: microphoneUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: microphoneUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: 1]],
        ]
    }

    func start(
        onSamples: @escaping @Sendable (_ samples: [Float], _ computerPeak: Float) -> Void,
        onFailure: @escaping @Sendable (MeetingSourceFailure) -> Void
    ) async throws {
        // On `control`, off the caller's thread, since Core Audio can wait on a permission prompt here.
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            control.async { done.resume(with: Result { try self.begin(onSamples: onSamples, onFailure: onFailure) }) }
        }
    }

    func stop() {
        control.sync {
            let feed = self.feed
            // The IOProc is gone before the last read of the ring.
            destroy()
            guard let feed else { return }
            // A change the watcher hasn't reported yet.
            if !isStillSelected(feed.microphone) { feed.microphoneChanged = true }
            feed.finish()
            lost = feed.lostSeconds
        }
    }

    var lostSeconds: TimeInterval { control.sync { lost } }

    /// Converts what has arrived and checks that audio is still arriving. The timer does this; tests call it too.
    func poll() {
        control.sync { tick() }
    }

    /// On `control`.
    private func begin(
        onSamples: @escaping @Sendable ([Float], Float) -> Void, onFailure: @escaping @Sendable (MeetingSourceFailure) -> Void
    ) throws {
        guard feed == nil else { throw MeetingSourceError.alreadyStarted }
        lost = 0
        do {
            try build(onSamples: onSamples, onFailure: onFailure)
        } catch {
            destroy()
            throw error
        }
    }

    private static func isFloat32(_ format: AudioStreamBasicDescription) -> Bool {
        format.mFormatID == kAudioFormatLinearPCM && format.mFormatFlags & kAudioFormatFlagIsFloat != 0 && format.mBitsPerChannel == 32
    }

    /// What the ring reads: Float32 in this Mac's byte order with nothing between the samples, at the device's rate.
    private static func isReadable(_ stream: AudioStreamBasicDescription, rate: Double) -> Bool {
        let samplesPerFrame = stream.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 ? 1 : stream.mChannelsPerFrame
        return isFloat32(stream) && stream.mFormatFlags & kAudioFormatFlagIsBigEndian == kAudioFormatFlagsNativeEndian
            && stream.mBytesPerFrame == 4 * samplesPerFrame && stream.mSampleRate == rate
    }

    private func isStillSelected(_ microphone: CaptureInputSelection) -> Bool {
        let current = driver.snapshot(microphone.device.id)
        return HALInput.classify(built: microphone.device, current: current, followsDefault: microphone.followsDefault) == HALInput.Change.none
    }

    /// On `control`.
    private func build(
        onSamples: @escaping @Sendable ([Float], Float) -> Void, onFailure: @escaping @Sendable (MeetingSourceFailure) -> Void
    ) throws {
        if let error = MicrophoneAccess.captureError(for: driver.authorization()) { throw error }
        let microphone = try driver.microphone()
        guard let microphoneUID = driver.deviceUID(microphone.device.id) else { throw CaptureError.noInputDevice }

        let description = Self.tapDescription(excluding: try driver.ownProcess())
        let tap = try driver.createTap(description)
        self.tap = tap
        let format = try driver.tapFormat(tap)
        guard Self.isFloat32(format), format.mChannelsPerFrame > 0 else { throw MeetingSourceError.unusableFormat }

        let aggregate = try driver.createAggregate(
            Self.aggregateDescription(
                microphoneUID: microphoneUID, tapUID: description.uuid.uuidString,
                deviceUID: "com.codeswhat.mouthtype.meeting.\(UUID().uuidString)"))
        self.aggregate = aggregate
        let rate = driver.sampleRate(aggregate)
        guard rate > 0, rate.isFinite, let mono = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
            let input = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: Self.chunkFrames)
        else { throw MeetingSourceError.unusableFormat }

        let streams = try driver.inputStreams(aggregate)
        let microphoneChannels = Int(microphone.device.channels)
        let tapChannels = Int(format.mChannelsPerFrame)
        guard streams.allSatisfy({ Self.isReadable($0, rate: rate) }),
            streams.reduce(0, { $0 + Int($1.mChannelsPerFrame) }) == microphoneChannels + tapChannels
        else { throw MeetingSourceError.unusableFormat }

        let ring = MeetingAudioRing(
            capacity: Int(rate * Self.ringSeconds), microphoneChannels: microphoneChannels, computerChannels: tapChannels)
        // Held by `feed` before the IOProc has its pointer.
        let feed = Feed(
            ring: ring, input: input, microphone: microphone, convert: driver.convert, onSamples: onSamples, onFailure: onFailure)
        self.feed = feed
        let ioProc = try driver.createIOProc(aggregate, ring)
        self.ioProc = ioProc
        // Watching before the start, then looking once, leaves no gap for a change to go unseen.
        watcher = driver.watch(microphone.device.id) { [weak self] in
            guard let self else { return }
            control.async { self.microphoneMayHaveChanged() }
        }
        let status = driver.start(aggregate, ioProc)
        guard status == noErr else { throw MeetingSourceError.coreAudio("AudioDeviceStart", status) }
        guard isStillSelected(microphone) else { throw MeetingSourceFailure.microphoneChanged }
        // Counted from here, so a slow setup isn't taken for no audio.
        feed.seenAt = driver.now()
        let timer = DispatchSource.makeTimerSource(queue: control)
        timer.schedule(deadline: .now() + driver.drainInterval, repeating: driver.drainInterval)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
        Log.capture.info("meeting capture started at \(rate, format: .fixed(precision: 0), privacy: .public) Hz")
    }

    /// Destroys whatever was made, in the order IOProc, aggregate, tap. On `control`.
    private func destroy() {
        feed?.ring.close()
        timer?.cancel()
        timer = nil
        watcher = nil
        if let aggregate, let ioProc {
            note(driver.stop(aggregate, ioProc), "AudioDeviceStop")
            let status = driver.destroyIOProc(aggregate, ioProc)
            note(status, "AudioDeviceDestroyIOProcID")
            // An IOProc that may still run keeps its ring for good.
            if status != noErr, let ring = feed?.ring { _ = Unmanaged.passRetained(ring) }
        }
        ioProc = nil
        if let aggregate { note(driver.destroyAggregate(aggregate), "AudioHardwareDestroyAggregateDevice") }
        aggregate = nil
        if let tap { note(driver.destroyTap(tap), "AudioHardwareDestroyProcessTap") }
        tap = nil
        feed = nil
    }

    private func note(_ status: OSStatus, _ step: String) {
        guard status != noErr else { return }
        Log.capture.error("meeting capture: \(step, privacy: .public) failed with \(status, privacy: .public)")
    }

    /// On `control`.
    private func tick() {
        guard let feed else { return }
        feed.drain()
        let now = driver.now()
        // Only kept frames count, so a layout that stays wrong ends the meeting too.
        let written = feed.ring.framesWritten
        if written != feed.framesWritten {
            feed.framesWritten = written
            feed.seenAt = now
        } else if HostClock.seconds(from: feed.seenAt, to: now) >= Self.stallLimit {
            feed.fail(.noAudio)
        }
    }

    /// On `control`.
    private func microphoneMayHaveChanged() {
        guard let feed, !isStillSelected(feed.microphone) else { return }
        // What is still unread may be at the new rate, so it is never converted.
        feed.microphoneChanged = true
        feed.fail(.microphoneChanged)
    }

    /// What one running capture converts with. Touched only on `control`.
    private final class Feed {
        let ring: MeetingAudioRing
        let microphone: CaptureInputSelection
        private let input: AVAudioPCMBuffer
        private let converters = ConverterCache(targetFormat: AudioCapture.targetFormat)
        private let convert: @Sendable (ConverterCache, AVAudioPCMBuffer, (UnsafeBufferPointer<Float>) -> Void) -> Bool
        private let onSamples: @Sendable ([Float], Float) -> Void
        private let onFailure: @Sendable (MeetingSourceFailure) -> Void
        var framesWritten = 0
        var seenAt: UInt64 = 0
        var microphoneChanged = false
        private var failed = false
        private var reportedDrops = 0
        private var conversionFailed = false

        init(
            ring: MeetingAudioRing, input: AVAudioPCMBuffer, microphone: CaptureInputSelection,
            convert: @escaping @Sendable (ConverterCache, AVAudioPCMBuffer, (UnsafeBufferPointer<Float>) -> Void) -> Bool,
            onSamples: @escaping @Sendable ([Float], Float) -> Void, onFailure: @escaping @Sendable (MeetingSourceFailure) -> Void
        ) {
            self.ring = ring
            self.input = input
            self.microphone = microphone
            self.convert = convert
            self.onSamples = onSamples
            self.onFailure = onFailure
        }

        func fail(_ failure: MeetingSourceFailure) {
            guard !failed else { return }
            failed = true
            onFailure(failure)
        }

        var lostSeconds: TimeInterval { Double(ring.droppedFrames) / input.format.sampleRate }

        func drain() {
            guard let channel = input.floatChannelData?[0] else { return }
            // The IOProc may still be writing, so nothing is read after the drop.
            if microphoneChanged { return ring.dropUnread() }
            // Only what is here now, so a stop can't wait behind a drain that never catches up.
            var left = ring.unreadFrames
            while left > 0, !conversionFailed {
                let count = min(left, Int(input.frameCapacity))
                let (frames, peak) = ring.read(into: UnsafeMutableBufferPointer(start: channel, count: count))
                guard frames > 0 else { break }
                left -= frames
                input.frameLength = AVAudioFrameCount(frames)
                var samples: [Float] = []
                guard convert(converters, input, { samples.append(contentsOf: $0) }) else {
                    conversionFailed = true
                    Log.capture.error("meeting audio could not be converted")
                    fail(.conversionFailed)
                    return
                }
                onSamples(samples, peak)
            }
            let dropped = ring.droppedFrames
            if dropped > reportedDrops {
                reportedDrops = dropped
                Log.capture.error("meeting audio lost: \(dropped, privacy: .public) frames dropped so far")
            }
        }

        /// Everything still in the ring and the resampler.
        func finish() {
            drain()
            guard !conversionFailed else { return }
            var tail: [Float] = []
            converters.drain { tail.append(contentsOf: $0) }
            if !tail.isEmpty { onSamples(tail, 0) }
        }
    }
}
