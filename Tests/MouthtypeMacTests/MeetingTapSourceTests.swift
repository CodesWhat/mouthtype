import CoreAudio
import Foundation
import MouthtypeCore
import MouthtypeTestSupport
import Synchronization
import Testing

@testable import MouthtypeMac

private let fakeIOProc: AudioDeviceIOProc = { _, _, _, _, _, _, _ in noErr }

/// Core Audio for `CoreAudioTapSource`: nothing is made, and what would have been is written down.
private final class FakeTapHardware: Sendable {
    enum Step: CaseIterable {
        case permission, microphone, ownProcess, createTap, tapFormat, integerFormat, createAggregate, sampleRate
        case inputStreams, missingChannel, integerStream, bigEndianStream, unpackedStream, otherRateStream
        case createIOProc, start, microphoneChanged

        /// What has to be undone when this step fails.
        var undone: [String] {
            switch self {
            case .permission, .microphone, .ownProcess, .createTap: []
            case .tapFormat, .integerFormat, .createAggregate: ["destroyTap"]
            case .sampleRate, .inputStreams, .missingChannel, .integerStream, .bigEndianStream, .unpackedStream, .otherRateStream,
                .createIOProc:
                ["destroyAggregate", "destroyTap"]
            case .start, .microphoneChanged: ["stop", "destroyIOProc", "destroyAggregate", "destroyTap"]
            }
        }

        var error: (any Error)? {
            switch self {
            case .integerFormat, .sampleRate, .missingChannel, .integerStream, .bigEndianStream, .unpackedStream, .otherRateStream:
                MeetingSourceError.unusableFormat
            case .microphoneChanged: MeetingSourceFailure.microphoneChanged
            default: nil
            }
        }
    }

    struct State {
        var failing: Step?
        var events: [String] = []
        var excluded: [AudioObjectID] = []
        var ring: MeetingAudioRing?
        var changed: (@Sendable () -> Void)?
        var defaultInput: AudioDeviceID = 7
        var now: UInt64 = 1_000_000_000
        var watchedBeforeStart = false
        var conversionFails = false
        var conversions = 0
        /// One more IO cycle arrives while the device is being stopped.
        var cycleDuringStop = false
        /// Makes `createTap` wait, as a permission prompt does.
        var holdsSetup = false
        var setupTimedOut = false
        var nonInterleaved = false
        /// How long starting the device takes, on the fake clock.
        var setupNanoseconds: UInt64 = 0
        /// More cycles that arrive one at a time while earlier ones are being converted.
        var cyclesDuringConversion = 0
        /// Left long, so only `poll` drains.
        var drainInterval = DispatchTimeInterval.seconds(3_600)
    }

    let state = Mutex(State())
    let setupHeld = AsyncStream.makeStream(of: Void.self)
    let setupReleased = DispatchSemaphore(value: 0)

    private static func format(channels: UInt32, flags: AudioFormatFlags = kAudioFormatFlagIsFloat) -> AudioStreamBasicDescription {
        var format = AudioStreamBasicDescription()
        format.mFormatID = kAudioFormatLinearPCM
        format.mFormatFlags = flags
        format.mBitsPerChannel = 32
        format.mChannelsPerFrame = channels
        format.mBytesPerFrame = 4 * (flags & kAudioFormatFlagIsNonInterleaved != 0 ? 1 : channels)
        format.mSampleRate = 48_000
        return format
    }

    private func made(_ event: String, _ step: Step) throws {
        try state.withLock {
            if $0.failing == step { throw MeetingSourceError.coreAudio(event, -1) }
            $0.events.append(event)
        }
    }

    private func destroyed(_ event: String) -> OSStatus {
        state.withLock { $0.events.append(event) }
        return noErr
    }

    var events: [String] { state.withLock { $0.events } }
    var ring: MeetingAudioRing? { state.withLock { $0.ring } }
    var failing: Step? { state.withLock { $0.failing } }

    var driver: CoreAudioTapDriver {
        CoreAudioTapDriver(
            authorization: { self.failing == .permission ? .denied : .authorized },
            microphone: {
                if self.failing == .microphone { throw CaptureError.noInputDevice }
                return CaptureInputSelection(device: InputDevice(sampleRate: 48_000, channels: 2, id: 7), followsDefault: true)
            },
            deviceUID: { _ in "mic-uid" },
            ownProcess: {
                if self.failing == .ownProcess { throw MeetingSourceError.coreAudio("ownProcess", -1) }
                return 99
            },
            createTap: { description in
                if self.state.withLock({ $0.holdsSetup }) {
                    #expect(!Thread.isMainThread)
                    self.setupHeld.continuation.yield()
                    if self.setupReleased.wait(timeout: .now() + 30) == .timedOut { self.state.withLock { $0.setupTimedOut = true } }
                }
                try self.made("createTap", .createTap)
                self.state.withLock { $0.excluded = description.processes }
                return 11
            },
            tapFormat: { _ in
                if self.failing == .tapFormat { throw MeetingSourceError.coreAudio("tapFormat", -1) }
                return Self.format(
                    channels: 1, flags: self.failing == .integerFormat ? kAudioFormatFlagIsSignedInteger : kAudioFormatFlagIsFloat)
            },
            createAggregate: { _ in
                try self.made("createAggregate", .createAggregate)
                return 22
            },
            sampleRate: { _ in self.failing == .sampleRate ? 0 : 48_000 },
            inputStreams: { _ in
                if self.failing == .inputStreams { throw MeetingSourceError.coreAudio("inputStreams", -1) }
                var flags = self.failing == .integerStream ? kAudioFormatFlagIsSignedInteger : kAudioFormatFlagIsFloat
                if self.failing == .bigEndianStream { flags |= kAudioFormatFlagIsBigEndian }
                if self.state.withLock({ $0.nonInterleaved }) { flags |= kAudioFormatFlagIsNonInterleaved }
                let microphone = Self.format(channels: 2, flags: self.failing == .integerStream ? kAudioFormatFlagIsFloat : flags)
                var tap = Self.format(channels: 1, flags: flags)
                if self.failing == .unpackedStream { tap.mBytesPerFrame = 8 }
                if self.failing == .otherRateStream { tap.mSampleRate = 44_100 }
                return self.failing == .missingChannel ? [microphone] : [microphone, tap]
            },
            convert: { converters, input, body in
                if self.state.withLock({
                    $0.conversions += 1
                    return $0.conversionFails
                }) {
                    return false
                }
                let more = self.state.withLock { state -> MeetingAudioRing? in
                    guard state.cyclesDuringConversion > 0 else { return nil }
                    state.cyclesDuringConversion -= 1
                    return state.ring
                }
                if let more { deliver(to: more, frames: 4_800, buffers: [[0.2, 0.4], [0.5]]) }
                return converters.convert(input, body)
            },
            createIOProc: { _, ring in
                try self.made("createIOProc", .createIOProc)
                self.state.withLock { $0.ring = ring }
                return fakeIOProc
            },
            start: { _, _ in
                if self.failing == .start { return -1 }
                self.state.withLock {
                    $0.watchedBeforeStart = $0.changed != nil
                    $0.now += $0.setupNanoseconds
                    if $0.failing == .microphoneChanged { $0.defaultInput = 8 }
                }
                return self.destroyed("start")
            },
            stop: { _, _ in
                if let ring = self.state.withLock({ $0.cycleDuringStop ? $0.ring : nil }) {
                    deliver(to: ring, frames: 4_800, buffers: [[0.2, 0.4], [0.5]])
                }
                return self.destroyed("stop")
            },
            destroyIOProc: { _, _ in self.destroyed("destroyIOProc") },
            destroyAggregate: { _ in self.destroyed("destroyAggregate") },
            destroyTap: { _ in self.destroyed("destroyTap") },
            watch: { _, changed in
                self.state.withLock { $0.changed = changed }
                return NSObject()
            },
            snapshot: { id in
                DeviceWatcher.Snapshot(
                    defaultInput: self.state.withLock { $0.defaultInput }, isAlive: true,
                    device: InputDevice(sampleRate: 48_000, channels: 2, id: id))
            },
            now: { self.state.withLock { $0.now } },
            drainInterval: state.withLock { $0.drainInterval })
    }
}

private final class Delivered: Sendable {
    let samples = Mutex<[Float]>([])
    let peak = Mutex<Float>(0)
    let failures = Mutex<[MeetingSourceFailure]>([])

    func start(_ source: CoreAudioTapSource) async throws {
        try await source.start(
            onSamples: { chunk, peak in
                self.samples.withLock { $0 += chunk }
                self.peak.withLock { $0 = max($0, peak) }
            }, onFailure: { failure in self.failures.withLock { $0.append(failure) } })
    }
}

/// One IO cycle: each buffer is interleaved, with one value per channel held for every frame.
private func deliver(to ring: MeetingAudioRing, frames: Int, buffers: [[Float]]) {
    let list = AudioBufferList.allocate(maximumBuffers: buffers.count)
    var storage: [UnsafeMutableBufferPointer<Float>] = []
    for (index, channels) in buffers.enumerated() {
        let data = UnsafeMutableBufferPointer<Float>.allocate(capacity: frames * channels.count)
        for sample in 0..<data.count { data[sample] = channels[sample % channels.count] }
        storage.append(data)
        list[index] = AudioBuffer(
            mNumberChannels: UInt32(channels.count), mDataByteSize: UInt32(data.count * MemoryLayout<Float>.size),
            mData: UnsafeMutableRawPointer(data.baseAddress))
    }
    ring.write(list.unsafePointer)
    storage.forEach { $0.deallocate() }
    free(list.unsafeMutablePointer)
}

private func drain(_ ring: MeetingAudioRing) -> (samples: [Float], peak: Float) {
    var mixed = [Float](repeating: -9, count: 64)
    let read = mixed.withUnsafeMutableBufferPointer { ring.read(into: $0) }
    return (Array(mixed.prefix(read.frames)), read.computerPeak)
}

@Suite
struct MeetingTapSourceTests {
    @Test func theTapLeavesThisAppOutAndStaysAudible() {
        let description = CoreAudioTapSource.tapDescription(excluding: 99)
        #expect(description.processes == [99])
        #expect(description.isExclusive)
        #expect(description.isMono)
        #expect(description.isPrivate)
        #expect(description.muteBehavior == .unmuted)
        #expect(CoreAudioTapSource.tapDescription(excluding: nil).processes == [])
    }

    @Test func theDeviceHoldsTheMicrophoneAndTheTap() {
        let description = CoreAudioTapSource.aggregateDescription(microphoneUID: "mic-uid", tapUID: "tap-uid", deviceUID: "device-uid")
        let expected: [String: Any] = [
            "name": "Mouthtype meeting", "uid": "device-uid", "private": 1, "stacked": 0, "master": "mic-uid",
            "subdevices": [["uid": "mic-uid"]], "taps": [["uid": "tap-uid", "drift": 1]],
        ]
        #expect(NSDictionary(dictionary: description).isEqual(to: expected))
    }

    @Test func averagesEachSideAndAdds() {
        let ring = MeetingAudioRing(capacity: 16, microphoneChannels: 2, computerChannels: 1)
        deliver(to: ring, frames: 3, buffers: [[0.1, 0.3], [0.5]])
        let interleaved = drain(ring)
        #expect(interleaved.samples.count == 3)
        #expect(interleaved.samples.allSatisfy { abs($0 - 0.7) < 1e-6 })
        #expect(interleaved.peak == 0.5)

        // The microphone's channels in two streams.
        deliver(to: ring, frames: 2, buffers: [[0.1], [0.3], [0.5]])
        #expect(drain(ring).samples.allSatisfy { abs($0 - 0.7) < 1e-6 })

        let twoTapChannels = MeetingAudioRing(capacity: 16, microphoneChannels: 2, computerChannels: 2)
        deliver(to: twoTapChannels, frames: 2, buffers: [[0.1], [0.3], [-0.4, -0.6]])
        let split = drain(twoTapChannels)
        #expect(split.samples.allSatisfy { abs($0 - -0.3) < 1e-6 })
        #expect(split.peak == 0.5)
    }

    @Test func usesTheMicrophonesFirstTwoChannels() {
        let ring = MeetingAudioRing(capacity: 16, microphoneChannels: 4, computerChannels: 1)
        deliver(to: ring, frames: 2, buffers: [[0.2, 0.4, 0.9, 0.9], [0.1]])
        deliver(to: ring, frames: 2, buffers: [[0.2], [0.4, 0.9], [0.9], [0.1]])
        let mixed = drain(ring)
        #expect(mixed.samples.count == 4)
        #expect(mixed.samples.allSatisfy { abs($0 - 0.4) < 1e-6 })
        #expect(mixed.peak == 0.1)
    }

    @Test func dropsAndCountsACycleWithAnotherNumberOfChannels() {
        let ring = MeetingAudioRing(capacity: 16, microphoneChannels: 2, computerChannels: 1)
        deliver(to: ring, frames: 3, buffers: [[0.1], [0.5]])
        deliver(to: ring, frames: 2, buffers: [[0.1, 0.1, 0.1], [0.5]])
        #expect(ring.droppedFrames == 5)
        #expect(ring.framesWritten == 0)
        #expect(drain(ring).samples.isEmpty)
    }

    @Test func writesNothingOnceClosed() {
        let ring = MeetingAudioRing(capacity: 16, microphoneChannels: 1, computerChannels: 1)
        deliver(to: ring, frames: 2, buffers: [[0.1], [0.2]])
        ring.close()
        deliver(to: ring, frames: 2, buffers: [[0.4], [0.4]])
        #expect(ring.framesWritten == 2)
        #expect(ring.droppedFrames == 0)
        #expect(drain(ring).samples.count == 2)
    }

    @Test func clampsAndReportsTheComputerSideAlone() {
        let ring = MeetingAudioRing(capacity: 16, microphoneChannels: 1, computerChannels: 1)
        deliver(to: ring, frames: 1, buffers: [[0.9], [0.9]])
        deliver(to: ring, frames: 1, buffers: [[-0.9], [-0.9]])
        #expect(drain(ring).samples == [1, -1])
        deliver(to: ring, frames: 4, buffers: [[0.8], [0]])
        let quiet = drain(ring)
        #expect(quiet.samples == [0.8, 0.8, 0.8, 0.8])
        #expect(quiet.peak == 0)
    }

    @Test func aFullRingDropsAndCounts() {
        let ring = MeetingAudioRing(capacity: 8, microphoneChannels: 1, computerChannels: 1)
        deliver(to: ring, frames: 6, buffers: [[0.1], [0]])
        deliver(to: ring, frames: 6, buffers: [[0.2], [0]])
        #expect(ring.droppedFrames == 6)
        #expect(ring.framesWritten == 6)
        #expect(drain(ring).samples == [Float](repeating: 0.1, count: 6))
        // Wraps around the end, keeping the order.
        deliver(to: ring, frames: 6, buffers: [[0.3], [0]])
        #expect(drain(ring).samples == [Float](repeating: 0.3, count: 6))
        #expect(ring.droppedFrames == 6)
    }

    @Test func deliversSixteenKilohertzAndDestroysInOrderOnce() async throws {
        let hardware = FakeTapHardware()
        let source = CoreAudioTapSource(driver: hardware.driver)
        let delivered = Delivered()
        try await delivered.start(source)
        #expect(hardware.state.withLock { $0.excluded } == [99])
        #expect(hardware.state.withLock { $0.watchedBeforeStart })
        await #expect(throws: MeetingSourceError.alreadyStarted) { try await delivered.start(source) }
        let ring = try #require(hardware.ring)
        for _ in 0..<10 { deliver(to: ring, frames: 4_800, buffers: [[0.2, 0.4], [0.5]]) }

        source.stop()

        let samples = delivered.samples.withLock { $0 }
        #expect(abs(samples.count - 16_000) <= 64)
        #expect(samples[1_000..<15_000].allSatisfy { abs($0 - 0.8) < 0.01 })
        #expect(delivered.peak.withLock { $0 } == 0.5)
        let events = ["createTap", "createAggregate", "createIOProc", "start", "stop", "destroyIOProc", "destroyAggregate", "destroyTap"]
        #expect(hardware.events == events)
        source.stop()
        #expect(hardware.events == events)
        #expect(delivered.samples.withLock { $0.count } == samples.count)
    }

    @Test @MainActor func releasingARunningSourceDestroysIt() async throws {
        let hardware = FakeTapHardware()
        var source: CoreAudioTapSource? = CoreAudioTapSource(driver: hardware.driver)
        try await Delivered().start(try #require(source))
        source = nil
        // The start's own reference can outlive its return by a moment.
        await pollUntil { hardware.events.suffix(4) == ["stop", "destroyIOProc", "destroyAggregate", "destroyTap"] }
    }

    @Test(arguments: FakeTapHardware.Step.allCases)
    private func aFailedStartDestroysWhatItMade(_ step: FakeTapHardware.Step) async throws {
        let hardware = FakeTapHardware()
        hardware.state.withLock { $0.failing = step }
        let source = CoreAudioTapSource(driver: hardware.driver)
        let delivered = Delivered()

        let error = await #expect(throws: (any Error).self) { try await delivered.start(source) }
        if let expected = step.error { #expect(error.map { String(reflecting: $0) } == String(reflecting: expected)) }

        let undone = hardware.events.filter { !["createTap", "createAggregate", "createIOProc", "start"].contains($0) }
        #expect(undone == step.undone)
        let count = hardware.events.count
        source.stop()
        #expect(hardware.events.count == count)
        #expect(delivered.samples.withLock { $0.isEmpty })

        hardware.state.withLock {
            $0.failing = nil
            $0.defaultInput = 7
        }
        try await delivered.start(source)
        source.stop()
    }

    @Test func stoppingClosesTheRingFirst() async throws {
        let hardware = FakeTapHardware()
        let source = CoreAudioTapSource(driver: hardware.driver)
        let delivered = Delivered()
        try await delivered.start(source)
        deliver(to: try #require(hardware.ring), frames: 4_800, buffers: [[0.2, 0.4], [0.5]])
        hardware.state.withLock { $0.cycleDuringStop = true }
        source.stop()
        #expect(abs(delivered.samples.withLock { $0.count } - 1_600) <= 64)
    }

    @Test func theTimerDrainsByItself() async throws {
        let hardware = FakeTapHardware()
        hardware.state.withLock { $0.drainInterval = .milliseconds(1) }
        let source = CoreAudioTapSource(driver: hardware.driver)
        let delivered = Delivered()
        try await delivered.start(source)
        defer { source.stop() }
        deliver(to: try #require(hardware.ring), frames: 4_800, buffers: [[0.2, 0.4], [0.5]])
        await pollUntil { delivered.samples.withLock { !$0.isEmpty } }
    }

    @Test func aDrainTakesOnlyWhatWasThereWhenItBegan() async throws {
        let hardware = FakeTapHardware()
        let source = CoreAudioTapSource(driver: hardware.driver)
        let delivered = Delivered()
        try await delivered.start(source)
        deliver(to: try #require(hardware.ring), frames: 4_800, buffers: [[0.2, 0.4], [0.5]])
        hardware.state.withLock { $0.cyclesDuringConversion = 3 }

        source.poll()
        let first = delivered.samples.withLock { $0.count }
        #expect(first > 0 && first <= 1_600)

        // The last drain takes everything: the first cycle and the two that arrived while it was converted.
        source.stop()
        #expect(abs(delivered.samples.withLock { $0.count } - 4_800) <= 64)
    }

    @Test func aSlowSetupIsNotTakenForNoAudio() async throws {
        let hardware = FakeTapHardware()
        hardware.state.withLock { $0.setupNanoseconds = 20_000_000_000 }
        let source = CoreAudioTapSource(driver: hardware.driver)
        let delivered = Delivered()
        try await delivered.start(source)
        defer { source.stop() }

        source.poll()
        hardware.state.withLock { $0.now += 4_900_000_000 }
        source.poll()
        #expect(delivered.failures.withLock { $0 } == [])
        hardware.state.withLock { $0.now += 100_000_000 }
        source.poll()
        #expect(delivered.failures.withLock { $0 } == [.noAudio])
    }

    @Test func streamsThatArentInterleavedAreAccepted() async throws {
        let hardware = FakeTapHardware()
        hardware.state.withLock { $0.nonInterleaved = true }
        let source = CoreAudioTapSource(driver: hardware.driver)
        try await Delivered().start(source)
        source.stop()
    }

    @Test func aChangedMicrophonesUnreadAudioIsDroppedAndCounted() async throws {
        let hardware = FakeTapHardware()
        let source = CoreAudioTapSource(driver: hardware.driver)
        let delivered = Delivered()
        try await delivered.start(source)
        let ring = try #require(hardware.ring)
        deliver(to: ring, frames: 48_000, buffers: [[0.2, 0.4], [0.5]])
        source.poll()
        let converted = delivered.samples.withLock { $0.count }
        #expect(converted > 15_000)

        deliver(to: ring, frames: 48_000, buffers: [[0.2, 0.4], [0.5]])
        hardware.state.withLock { $0.defaultInput = 8 }
        hardware.state.withLock { $0.changed }?()
        source.poll()
        deliver(to: ring, frames: 48_000, buffers: [[0.2, 0.4], [0.5]])
        source.stop()

        #expect(delivered.failures.withLock { $0 } == [.microphoneChanged])
        // What was converted before is kept, with the resampler's tail, and nothing after it.
        #expect(abs(delivered.samples.withLock { $0.count } - 16_000) <= 64)
        #expect(source.lostSeconds == 2)
    }

    @Test func aChangeNotYetReportedIsSeenByStop() async throws {
        let hardware = FakeTapHardware()
        let source = CoreAudioTapSource(driver: hardware.driver)
        let delivered = Delivered()
        try await delivered.start(source)
        let ring = try #require(hardware.ring)
        deliver(to: ring, frames: 48_000, buffers: [[0.2, 0.4], [0.5]])
        source.poll()
        deliver(to: ring, frames: 48_000, buffers: [[0.2, 0.4], [0.5]])
        // The watcher hasn't called.
        hardware.state.withLock { $0.defaultInput = 8 }

        source.stop()

        #expect(abs(delivered.samples.withLock { $0.count } - 16_000) <= 64)
        #expect(source.lostSeconds == 1)
    }

    @Test func nothingIsConvertedOnceTheMicrophoneHasChanged() async throws {
        let hardware = FakeTapHardware()
        let source = CoreAudioTapSource(driver: hardware.driver)
        try await Delivered().start(source)
        let ring = try #require(hardware.ring)
        hardware.state.withLock { $0.defaultInput = 8 }
        hardware.state.withLock { $0.changed }?()

        // The IO thread keeps writing, so frames land between a drain's drop and whatever it does next.
        let done = Mutex(false)
        let writer = DispatchGroup()
        DispatchQueue.global().async(group: writer) {
            while !done.withLock({ $0 }) { deliver(to: ring, frames: 16, buffers: [[0.2, 0.4], [0.5]]) }
        }
        for _ in 0..<20_000 { source.poll() }
        done.withLock { $0 = true }
        await withCheckedContinuation { stopped in writer.notify(queue: .global()) { stopped.resume() } }
        source.stop()

        #expect(hardware.state.withLock { $0.conversions } == 0)
    }

    @Test @MainActor func aConversionFailingInTheLastDrainIsTheStopReason() async throws {
        let hardware = FakeTapHardware()
        let source = CoreAudioTapSource(driver: hardware.driver)
        let recorder = makeRecorder(hardware, source, TestScratch.folder("meeting-last-drain"))
        try await recorder.start(consented: true)
        let ring = try #require(hardware.ring)
        deliver(to: ring, frames: 4_800, buffers: [[0.2, 0.4], [0.5]])
        source.poll()
        deliver(to: ring, frames: 4_800, buffers: [[0.2, 0.4], [0.5]])
        hardware.state.withLock { $0.conversionFails = true }

        recorder.stop()

        #expect(recorder.stopReason == .source(.conversionFailed))
        guard case .saved = recorder.outcome else {
            Issue.record("not saved")
            return
        }
    }

    @Test func aFailedConversionFailsTheSourceAndEndsDelivery() async throws {
        let hardware = FakeTapHardware()
        let source = CoreAudioTapSource(driver: hardware.driver)
        let delivered = Delivered()
        try await delivered.start(source)
        let ring = try #require(hardware.ring)
        deliver(to: ring, frames: 4_800, buffers: [[0.2, 0.4], [0.5]])
        source.poll()
        let before = delivered.samples.withLock { $0.count }
        #expect(before > 0)

        hardware.state.withLock { $0.conversionFails = true }
        deliver(to: ring, frames: 4_800, buffers: [[0.2, 0.4], [0.5]])
        source.poll()
        #expect(delivered.failures.withLock { $0 } == [.conversionFailed])

        hardware.state.withLock { $0.conversionFails = false }
        deliver(to: ring, frames: 4_800, buffers: [[0.2, 0.4], [0.5]])
        source.poll()
        source.stop()
        #expect(delivered.samples.withLock { $0.count } == before)
        #expect(delivered.failures.withLock { $0 } == [.conversionFailed])
    }

    @Test @MainActor func stoppingWhileSetupWaitsReturnsAtOnce() async throws {
        let hardware = FakeTapHardware()
        hardware.state.withLock { $0.holdsSetup = true }
        let folder = TestScratch.folder("meeting-held")
        let recorder = makeRecorder(hardware, CoreAudioTapSource(driver: hardware.driver), folder)
        let starting = Task { try await recorder.start(consented: true) }
        for await _ in hardware.setupHeld.stream { break }
        #expect(recorder.state == .starting)

        recorder.stop()

        #expect(hardware.events.isEmpty)
        hardware.setupReleased.signal()
        await #expect(throws: MeetingRecorder.Refusal.interrupted) { try await starting.value }
        #expect(!hardware.state.withLock { $0.setupTimedOut })
        #expect(recorder.state == .idle)
        #expect(hardware.events.suffix(4) == ["stop", "destroyIOProc", "destroyAggregate", "destroyTap"])
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test @MainActor func anOverrunIsReportedInSecondsAndTheMeetingGoesOn() async throws {
        let hardware = FakeTapHardware()
        let source = CoreAudioTapSource(driver: hardware.driver)
        let recorder = makeRecorder(hardware, source, TestScratch.folder("meeting-overrun"))
        try await recorder.start(consented: true)
        let ring = try #require(hardware.ring)
        // Five seconds in one cycle, more than the ring holds.
        deliver(to: ring, frames: 240_000, buffers: [[0.2, 0.4], [0.5]])
        deliver(to: ring, frames: 4_800, buffers: [[0.2, 0.4], [0.5]])
        source.poll()
        recorder.tick()
        #expect(recorder.state == .recording)

        recorder.stop()

        #expect(recorder.stopReason == .user)
        #expect(recorder.lostSeconds == 5)
        #expect(source.lostSeconds == 5)
        try await recorder.start(consented: true)
        recorder.stop()
        #expect(recorder.lostSeconds == 0)
    }

    @MainActor private func makeRecorder(_ hardware: FakeTapHardware, _ source: CoreAudioTapSource, _ folder: URL) -> MeetingRecorder {
        MeetingRecorder(
            source: source,
            screen: ScreenInterruptionObserver(
                workspaceCenter: NotificationCenter(), distributedCenter: NotificationCenter(), state: FakeScreenState()),
            archive: MeetingRecorder.archive(supportDirectory: folder), workspaceCenter: NotificationCenter(), tickInterval: .seconds(3_600))
    }

    @Test func reportsFiveSecondsWithoutBuffersOnce() async throws {
        let hardware = FakeTapHardware()
        let source = CoreAudioTapSource(driver: hardware.driver)
        let delivered = Delivered()
        try await delivered.start(source)
        defer { source.stop() }
        func pass(_ nanoseconds: UInt64) {
            hardware.state.withLock { $0.now += nanoseconds }
            source.poll()
        }

        pass(4_900_000_000)
        #expect(delivered.failures.withLock { $0 } == [])
        deliver(to: try #require(hardware.ring), frames: 16, buffers: [[0, 0], [0]])
        source.poll()
        pass(4_900_000_000)
        #expect(delivered.failures.withLock { $0 } == [])
        // A cycle that is dropped for its layout is not audio arriving.
        deliver(to: try #require(hardware.ring), frames: 16, buffers: [[0]])
        pass(100_000_000)
        #expect(delivered.failures.withLock { $0 } == [.noAudio])
        pass(10_000_000_000)
        #expect(delivered.failures.withLock { $0 } == [.noAudio])
    }

    @Test func reportsAChangedMicrophone() async throws {
        let hardware = FakeTapHardware()
        let source = CoreAudioTapSource(driver: hardware.driver)
        let delivered = Delivered()
        try await delivered.start(source)
        defer { source.stop() }
        let changed = try #require(hardware.state.withLock { $0.changed })

        changed()
        source.poll()
        #expect(delivered.failures.withLock { $0 } == [])
        hardware.state.withLock { $0.defaultInput = 8 }
        changed()
        source.poll()
        #expect(delivered.failures.withLock { $0 } == [.microphoneChanged])
    }

    @Test @MainActor func recordsThroughTheRecorder() async throws {
        let hardware = FakeTapHardware()
        let source = CoreAudioTapSource(driver: hardware.driver)
        let folder = TestScratch.folder("meeting-tap")
        let recorder = makeRecorder(hardware, source, folder)
        try await recorder.start(consented: true)
        deliver(to: try #require(hardware.ring), frames: 4_800, buffers: [[0.2, 0.4], [0.5]])
        source.poll()
        recorder.tick()
        #expect(MeetingRecorder.archive(supportDirectory: folder).listedFileNames()?.count == 1)
        hardware.state.withLock { $0.defaultInput = 8 }
        hardware.state.withLock { $0.changed }?()
        await pollUntil { recorder.state == .idle }

        #expect(recorder.stopReason == .source(.microphoneChanged))
        guard case .saved(let url) = recorder.outcome else {
            Issue.record("not saved")
            return
        }
        #expect(abs(try AudioArchive.read(contentsOf: url).count - 1_600) <= 64)
    }
}
