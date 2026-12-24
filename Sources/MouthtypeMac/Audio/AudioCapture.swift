// Adapted from Parrot (https://github.com/humanitas-labs/parrot, 0eb4708), MIT License, Copyright (c) 2026 Humanitas Labs.
import AVFoundation
import Foundation

/// Captures microphone audio between `start` and `stop` and returns 16 kHz
/// mono Float32. The AUHAL unit is built by `prepare()` at launch and runs
/// while recording, so there is no microphone indicator while idle. With Keep
/// Bluetooth mic ready on (off by default), a Bluetooth input's unit keeps
/// running for a while after a take and the indicator stays on for that time.
///
/// An actor so `HALInput`'s blocking start and stop stay off the main thread.
/// The render callback never touches actor state: it works on the `CaptureBuffer`,
/// `ConverterCache` and `LevelMeter`, which are lock- or atomic-based and
/// reachable only through the closures built in `start`.
actor AudioCapture {
    static let targetSampleRate: Double = 16_000

    static let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: targetSampleRate,
        channels: 1,
        interleaved: false
    )!

    /// The input level in dBFS, safe to read from any thread (the overlay reads it at 60 Hz).
    nonisolated var reading: LevelReading { meter.reading }

    private let meter = LevelMeter()
    private let input: any CaptureInputDriving
    private let resolveInput: @Sendable () throws -> CaptureInputSelection
    /// Drops a cached input selection. A start that fails or loses its route says the selection may be stale.
    private let invalidateInput: @Sendable () -> Void
    private let authorization: @Sendable () -> AVAuthorizationStatus
    private let requestPermission: @Sendable () -> Void
    private let converters = ConverterCache(targetFormat: AudioCapture.targetFormat)
    private let buffer = CaptureBuffer()
    /// The lease recording now, nil when idle.
    private var holder: CaptureLease?
    private var recording: Bool { holder != nil }
    private var device = InputDevice(sampleRate: 0, channels: 0)
    private var delivered = InputDevice(sampleRate: 0, channels: 0)
    private var startDelay: TimeInterval = 0
    private var interruption: (@Sendable () -> Void)?

    /// Failed input buffers in one recording before the input counts as lost.
    static let inputFailureLimit = 20

    init() {
        input = HALInput(keepsPrepared: true)
        let selections = CaptureInputSelectionCache()
        resolveInput = { try selections.current() }
        invalidateInput = { selections.invalidate() }
        authorization = { MicrophoneAccess.status }
        requestPermission = { Task { await MicrophoneAccess.requestIfUndetermined() } }
    }

    init(
        input: any CaptureInputDriving, resolveInput: @escaping @Sendable () throws -> CaptureInputSelection,
        invalidateInput: @escaping @Sendable () -> Void = {},
        authorization: @escaping @Sendable () -> AVAuthorizationStatus = { .authorized }
    ) {
        self.input = input
        self.resolveInput = resolveInput
        self.invalidateInput = invalidateInput
        self.authorization = authorization
        requestPermission = {}
    }

    /// Called once from the input's own thread when a recording's input is lost: the device went away, the default
    /// input moved, or the input stopped delivering. Build the handler with `CaptureInterruption.hop`.
    func setInterruptionHandler(_ handler: (@Sendable () -> Void)?) {
        interruption = handler
    }

    /// Stops a microphone kept running after a take. With `wait` it is done on return.
    nonisolated func releaseReadyInput(wait: Bool = false) { input.releaseReady(wait: wait) }

    /// The Keep Bluetooth mic ready setting changed.
    nonisolated func readySettingChanged() { input.readySettingChanged() }

    /// Builds the audio unit without starting it. Call at launch once microphone access is granted.
    @discardableResult func prepare() throws -> Bool {
        guard !recording else { return false }
        if let error = MicrophoneAccess.captureError(for: authorization()) { throw error }
        let selected = try resolveInput()
        let device = selected.device
        try input.prepare(device: device, followsDefault: selected.followsDefault)
        Log.capture.info(
            "prepared \(InputDevice.name(of: device.id) ?? "unknown input", privacy: .public) \(device.sampleRate, format: .fixed(precision: 0), privacy: .public) Hz x \(device.channels, privacy: .public), not started"
        )
        return true
    }

    /// `keyDownAtNanos` is host nanoseconds (`HostClock.now()` units, which is what `CGEvent.timestamp` reports).
    /// Throws `CaptureError`; on a throw nothing is left running. A start while another lease records throws `.busy`
    /// and leaves that recording alone.
    func start(keyDownAtNanos: UInt64, lease: CaptureLease) throws {
        if let holder { throw CaptureError.busy(holder.owner) }
        let startedAt = keyDownAtNanos

        if let error = MicrophoneAccess.captureError(for: authorization()) {
            // A press is the one moment the user is looking; ask again if the system never has.
            requestPermission()
            throw error
        }

        let selected = try resolveInput()
        let device = selected.device
        converters.resetAll()
        buffer.reset(startedAt: startedAt, lease: lease)
        meter.reset()
        let buffer = self.buffer
        let meter = self.meter
        let interrupted = interruption
        let failureLimit = Self.inputFailureLimit
        let invalidateInput = invalidateInput
        let sink = InputSink(
            deliver: Self.inputHandler(buffer: buffer, converters: converters, onLevel: { meter.update(samples: $0) }),
            routeChanged: {
                if buffer.markRouteChanged() {
                    invalidateInput()
                    interrupted?()
                }
            },
            inputFailed: {
                if buffer.recordInputFailure() == failureLimit {
                    invalidateInput()
                    interrupted?()
                }
            }
        )
        do {
            delivered = try input.start(device: device, followsDefault: selected.followsDefault, sink: sink)
        } catch {
            _ = try? buffer.finish()
            invalidateInput()
            throw error
        }
        holder = lease
        self.device = device
        startDelay = HostClock.seconds(from: startedAt, to: HostClock.now())
    }

    /// Stops recording and returns the captured samples. Throws `CaptureError.routeChanged` instead of returning a
    /// partial capture if the input route changed mid-recording, and `.notRecording` if `lease` is not the one
    /// recording. With `salvaging` the partial capture is returned instead.
    func stop(_ lease: CaptureLease, salvaging: Bool = false) throws -> CapturedAudio {
        guard holder == lease else { throw CaptureError.notRecording }
        holder = nil
        input.stop()
        meter.reset()

        // The input has stopped; flush what the resampler still holds.
        converters.drain { buffer.appendTail($0) }
        let stats = buffer.currentStats
        logStats(stats)
        var interrupted = false
        let samples: [Float]
        if salvaging {
            let salvaged = buffer.finishSalvaging()
            samples = salvaged.samples
            interrupted = salvaged.routeChanged || stats.inputFailures > 0
        } else {
            samples = try buffer.finish()
        }

        func ms(_ seconds: TimeInterval?) -> Double? { seconds.map { $0 * 1000 } }
        return CapturedAudio(
            samples: samples,
            sampleRate: Self.targetSampleRate,
            deviceUID: InputDevice.uid(of: device.id),
            deviceName: InputDevice.name(of: device.id),
            deviceTransport: InputDevice.transport(of: device.id),
            firstSampleMs: ms(stats.firstSampleDelay),
            firstNonzeroMs: ms(stats.firstSoundDelay),
            captureStartMs: startDelay * 1000,
            audioMs: Double(samples.count) * 1000 / Self.targetSampleRate,
            wasInterrupted: interrupted
        )
    }

    nonisolated func setPaused(_ paused: Bool, lease: CaptureLease) {
        converters.captureBoundary(
            {
                guard buffer.setPaused(paused, lease: lease, at: HostClock.now()) else { return false }
                if paused { meter.reset() }
                return paused
            }, tail: { buffer.appendTail($0) })
    }

    /// What `lease`'s recording in progress has captured from sample `offset` on. Empty when it is not recording.
    func partialSamples(from offset: Int, maxCount: Int = .max, lease: CaptureLease) -> [Float] {
        holder == lease ? buffer.samples(from: offset, maxCount: maxCount) : []
    }

    func previewSnapshot(maxSamples: Int, lease: CaptureLease) -> PreviewAudio {
        holder == lease ? buffer.previewSnapshot(maxSamples: min(maxSamples, 128_000)) : PreviewAudio(samples: [], capturedSampleCount: 0)
    }

    /// Discards `lease`'s recording in progress and says whether there was one. Safe when idle; another lease's
    /// recording is left running.
    @discardableResult func cancel(_ lease: CaptureLease) -> Bool {
        guard let holder else {
            meter.reset()
            return false
        }
        guard holder == lease else { return false }
        self.holder = nil
        input.stop()
        converters.drain { _ in }
        _ = try? buffer.finish()
        meter.reset()
        return true
    }

    /// The body of an input callback: note when the buffer's first sample,
    /// and its first non-zero sample, were captured, then convert to 16 kHz
    /// and append. `firstFrame` and `now` are `HostClock` nanoseconds. A
    /// buffer outside a recording is counted and dropped.
    static func inputHandler(
        buffer: CaptureBuffer,
        converters: ConverterCache,
        onLevel: (@Sendable (UnsafeBufferPointer<Float>) -> Void)?
    ) -> @Sendable (_ pcm: AVAudioPCMBuffer, _ firstFrame: UInt64, _ now: UInt64) -> Void {
        return { pcm, firstFrame, now in
            // Check admission under the conversion lock so a pause cannot split this callback.
            let converted = converters.convert(
                pcm,
                admitting: {
                    guard buffer.admit(firstFrameAt: firstFrame) else { return false }
                    var firstSound: UInt64?
                    if buffer.awaitingSound, pcm.format.sampleRate > 0, let frame = firstNonZeroFrame(pcm) {
                        firstSound = firstFrame &+ UInt64(Double(frame) / pcm.format.sampleRate * 1_000_000_000)
                    }
                    buffer.noteInput(firstFrameAt: firstFrame, firstSoundAt: firstSound)
                    return true
                }, tail: { buffer.appendTail($0) }
            ) { chunk in
                buffer.append(chunk, inputFrames: Int(pcm.frameLength), at: now)
                onLevel?(chunk)
            }
            if !converted { buffer.recordConversionFailure() }
        }
    }

    /// The first frame in which any channel is not exactly zero, or nil.
    static func firstNonZeroFrame(_ pcm: AVAudioPCMBuffer) -> Int? {
        guard let channels = pcm.floatChannelData else { return nil }
        let interleaved = pcm.format.isInterleaved
        let stride = pcm.stride
        var first: Int?
        for c in 0..<Int(pcm.format.channelCount) {
            let data = channels[interleaved ? 0 : c]
            let offset = interleaved ? c : 0
            var i = 0
            let limit = first ?? Int(pcm.frameLength)
            while i < limit {
                if data[i * stride + offset] != 0 {
                    first = i
                    break
                }
                i += 1
            }
        }
        return first
    }

    /// One line per recording: counts and timings, never audio.
    private func logStats(_ stats: CaptureBuffer.Stats) {
        func ms(_ delay: TimeInterval?) -> String { delay.map { String(format: "%.0f ms", $0 * 1000) } ?? "none" }
        var line = String(
            format: "input %.0f Hz x %u, delivered %.0f Hz x %u, start %.0f ms",
            device.sampleRate, device.channels, delivered.sampleRate, delivered.channels, startDelay * 1000
        )
        line += ", press to first sample \(ms(stats.firstSampleDelay)), first sound \(ms(stats.firstSoundDelay))"
        line += ", first buffer \(ms(stats.firstBufferDelay)), \(stats.buffers) buffers, \(stats.inputFrames) frames"
        if stats.conversionFailures > 0 { line += ", \(stats.conversionFailures) conversion failures" }
        if stats.inputFailures > 0 { line += ", \(stats.inputFailures) input failures" }
        Log.capture.info("\(line, privacy: .public)")
    }
}
