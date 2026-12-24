import AVFoundation
import Foundation
import Testing
import MouthtypeCore
@testable import MouthtypeMac

@Suite struct AudioFileDecoderTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-file-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func tone(_ url: URL, compressed: Bool = false, seconds: Double = 0.25, activeChannel: Int? = nil) throws {
        let rate = 44_100.0
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate * seconds)))
        buffer.frameLength = buffer.frameCapacity
        for channel in 0..<2 {
            let data = try #require(buffer.floatChannelData?[channel])
            for frame in 0..<Int(buffer.frameLength) {
                data[frame] =
                    activeChannel == nil || activeChannel == channel
                    ? Float(sin(2 * Double.pi * 440 * Double(frame) / rate)) * 0.5 : 0
            }
        }
        let settings: [String: Any] =
            compressed
            ? [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000]
            : [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        try file.write(from: buffer)
    }

    @Test(arguments: ["wav", "aiff", "m4a"])
    func importsSupportedFormatsWithResamplingAndPreservesOriginal(ext: String) async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("recording.\(ext)")
        try tone(source, compressed: ext == "m4a")
        let metadata = try AVAudioFile(forReading: source)
        #expect(metadata.fileFormat.streamDescription.pointee.mFormatID == (ext == "m4a" ? kAudioFormatMPEG4AAC : kAudioFormatLinearPCM))
        let before = try Data(contentsOf: source)
        let result = try await MacAudioFileDecoder().decode(source, limits: .standard)
        #expect(abs(result.durationSeconds - 0.25) < 0.1)
        #expect(abs(result.samples.count - 4_000) < 1_024)
        let allFinite = result.samples.allSatisfy { $0.isFinite }
        #expect(allFinite)
        #expect((result.samples.map { abs($0) }.max() ?? 0) > 0.2)
        #expect(try Data(contentsOf: source) == before)
    }

    @Test(arguments: ["mp3", "caf", "flac"])
    func decodesFixtureFormatsToTheExpectedSampleCount(ext: String) async throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/tone.\(ext)")
        let before = try Data(contentsOf: source)
        let result = try await MacAudioFileDecoder().decode(source, limits: .standard)
        // 0.5 s at 16 kHz is 8,000 samples. All three fixtures decode to exactly that today, MP3 included because its
        // encoder padding is trimmed by the file's metadata. The tolerance covers resampler rounding only.
        let expected = ["mp3": 8_000, "caf": 8_000, "flac": 8_000]
        #expect(abs(result.samples.count - expected[ext, default: 0]) <= 64)
        #expect(abs(result.durationSeconds - 0.5) < 0.1)
        let allFinite = result.samples.allSatisfy { $0.isFinite }
        #expect(allFinite)
        #expect((result.samples.map { abs($0) }.max() ?? 0) > 0.03)
        #expect(try Data(contentsOf: source) == before)
    }

    @Test(arguments: ["wav", "aiff", "m4a"])
    func retainsRightChannelAudioWhenLeftIsSilent(ext: String) async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("right-only.\(ext)")
        try tone(source, compressed: ext == "m4a", activeChannel: 1)
        let before = try Data(contentsOf: source)
        let result = try await MacAudioFileDecoder().decode(source, limits: .standard)
        let peak = result.samples.map { abs($0) }.max() ?? 0
        let crossings = zip(result.samples, result.samples.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
        #expect(peak > 0.15)
        #expect((95...120).contains(crossings))
        #expect(try Data(contentsOf: source) == before)
    }

    @Test func multichunkConversionKeepsDurationAndWaveformContinuous() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("longer.wav")
        try tone(source, seconds: 2)
        let result = try await MacAudioFileDecoder().decode(source, limits: .standard)
        #expect(abs(result.samples.count - 32_000) < 32)
        #expect(result.durationSeconds == 2)
        for start in stride(from: 1_000, to: 30_000, by: 4_096) {
            let window = result.samples[start..<(start + 500)]
            let crossings = zip(window, window.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
            #expect((12...15).contains(crossings))
        }
    }

    @Test func floatingPointAudioIsBoundedForTheTranscriberWithoutChangingSource() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("loud.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        do {
            let file = try AVAudioFile(forWriting: source, settings: format.settings)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_000))
            buffer.frameLength = 4_000
            let samples = try #require(buffer.floatChannelData?[0])
            for i in 0..<4_000 { samples[i] = i % 2 == 0 ? 2 : -2 }
            try file.write(from: buffer)
        }
        let before = try Data(contentsOf: source)
        let result = try await MacAudioFileDecoder().decode(source, limits: .standard)
        let inRange = result.samples.allSatisfy { $0.isFinite && (-1...1).contains($0) }
        #expect(inRange)
        #expect(result.samples.contains(1) && result.samples.contains(-1))
        #expect(try Data(contentsOf: source) == before)
    }

    @Test func preflightRejectsOversizedSparseWavBeforeDecoding() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("too-long.wav")
        try silentWAV(source, seconds: 7_201)
        let metadata = try AVAudioFile(forReading: source)
        #expect(Double(metadata.length) / metadata.processingFormat.sampleRate > 7_200)
        await #expect(throws: AudioFileError.tooLong) { try await MacAudioFileDecoder().decode(source, limits: .standard) }
        #expect((try source.resourceValues(forKeys: [.fileSizeKey]).fileSize) == 44 + 16_000 * 2 * 7_201)
    }

    /// A sparse 16 kHz mono WAV of silence, so a long file costs neither disk nor memory to make.
    private func silentWAV(_ url: URL, seconds: Int) throws {
        let byteCount = 16_000 * seconds * 2
        func little<T: FixedWidthInteger>(_ number: T) -> Data {
            var value = number.littleEndian
            return withUnsafeBytes(of: &value) { Data($0) }
        }
        var header = Data("RIFF".utf8) + little(UInt32(36 + byteCount)) + Data("WAVEfmt ".utf8)
        header += little(UInt32(16)) + little(UInt16(1)) + little(UInt16(1))
        header += little(UInt32(16_000)) + little(UInt32(32_000)) + little(UInt16(2)) + little(UInt16(16))
        header += Data("data".utf8) + little(UInt32(byteCount))
        try header.write(to: url)
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: UInt64(44 + byteCount))
        try file.close()
    }

    @Test(.timeLimit(.minutes(1))) func aFileJustUnderTwoHoursStartsDecodingAndCancelsPartWay() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("almost.wav")
        try silentWAV(source, seconds: 7_199)
        let task = Task { try await MacAudioFileDecoder().decode(source, limits: .standard) }
        try await Task.sleep(for: .milliseconds(200))
        let cancelled = ContinuousClock.now
        task.cancel()
        // A limit refusal or a finished decode would fail here: only a decode still running throws the cancellation.
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - cancelled < .seconds(1))
    }

    @Test func theDurationLimitHoldsJustUnderAndJustOver() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("two-seconds.wav")
        try silentWAV(source, seconds: 2)
        let under = try await MacAudioFileDecoder().decode(source, limits: AudioFileLimits(maximumSeconds: 2.001))
        #expect(under.samples.count == 32_000)
        await #expect(throws: AudioFileError.tooLong) {
            try await MacAudioFileDecoder().decode(source, limits: AudioFileLimits(maximumSeconds: 1.999))
        }
    }

    @Test(arguments: ["ogg", "opus"])
    func decodesOggOpusToTheExpectedSampleCount(ext: String) async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        // Fixtures/tone.ogg is half a second of 440 Hz mono made with ffmpeg 8: -f lavfi -i
        // "sine=frequency=440:sample_rate=48000:duration=0.5" -c:a libopus -b:a 24k -map_metadata -1 -fflags +bitexact.
        let source = root.appendingPathComponent("voice.\(ext)")
        try FileManager.default.copyItem(
            at: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/tone.ogg"), to: source)
        let result = try await MacAudioFileDecoder().decode(source, limits: .standard)
        #expect(abs(result.samples.count - 8_000) <= 512)
        #expect(abs(result.durationSeconds - 0.5) < 0.05)
        #expect((result.samples.map { abs($0) }.max() ?? 0) > 0.05)
    }

    /// Black H.264 frames with no sound, one second long.
    private func silentVideo(_ url: URL, type: AVFileType) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: type)
        let input = AVAssetWriterInput(
            mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<10 {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixels = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            memset(CVPixelBufferGetBaseAddress(pixels), 0, CVPixelBufferGetDataSize(pixels))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            try #require(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 10)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 1))
        await writer.finishWriting()
        try #require(writer.status == .completed)
    }

    @Test(arguments: ["mp4", "m4v", "mov"])
    func decodesTheSoundOfAVideo(ext: String) async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let picture = root.appendingPathComponent("picture.mov")
        try await silentVideo(picture, type: .mov)
        let sound = root.appendingPathComponent("sound.m4a")
        try tone(sound, compressed: true, seconds: 1)

        let composition = AVMutableComposition()
        for (url, kind) in [(picture, AVMediaType.video), (sound, AVMediaType.audio)] {
            let asset = AVURLAsset(url: url)
            let track = try #require(try await asset.loadTracks(withMediaType: kind).first)
            let target = try #require(composition.addMutableTrack(withMediaType: kind, preferredTrackID: kCMPersistentTrackID_Invalid))
            try target.insertTimeRange(try await track.load(.timeRange), of: track, at: .zero)
        }
        let source = root.appendingPathComponent("clip.\(ext)")
        let export = try #require(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        try await export.export(to: source, as: ext == "mov" ? .mov : ext == "mp4" ? .mp4 : .m4v)

        let before = try Data(contentsOf: source)
        let result = try await MacAudioFileDecoder().decode(source, limits: .standard)
        #expect(abs(result.durationSeconds - 1) < 0.1)
        #expect(abs(result.samples.count - 16_000) < 1_600)
        #expect((result.samples.map { abs($0) }.max() ?? 0) > 0.2)
        #expect(try Data(contentsOf: source) == before)
    }

    @Test(arguments: ["mp4", "m4v", "mov"])
    func aVideoWithoutAudioSaysSo(ext: String) async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("silent.\(ext)")
        try await silentVideo(source, type: ext == "mov" ? .mov : ext == "mp4" ? .mp4 : .m4v)
        await #expect(throws: AudioFileError.videoWithoutAudio) { try await MacAudioFileDecoder().decode(source, limits: .standard) }
        #expect(AudioFileError.videoWithoutAudio.errorDescription == "This video has no audio.")
    }

    @Test func webMIsRefused() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("clip.webm")
        try Data([0x1A, 0x45, 0xDF, 0xA3]).write(to: source)
        await #expect(throws: AudioFileError.unsupportedFormat) { try await MacAudioFileDecoder().decode(source, limits: .standard) }
    }

    @Test func invalidAndCanceledInputsNeverProduceTextOrMutateFiles() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("bad.wav")
        let bytes = Data("not audio".utf8)
        try bytes.write(to: source)
        await #expect(throws: AudioFileError.self) { try await MacAudioFileDecoder().decode(source, limits: .standard) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await MacAudioFileDecoder().decode(source, limits: .standard)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try Data(contentsOf: source) == bytes)
    }
    @Test func oversizedSourceIsRejectedBeforeOpeningDecoder() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("large.wav")
        try Data().write(to: source)
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: UInt64(AudioFileLimits.standard.maximumSourceBytes) + 1)
        try handle.close()
        await #expect(throws: AudioFileError.tooLarge) { try await MacAudioFileDecoder().decode(source, limits: .standard) }
        // At the limit the size passes, and the file is then refused for what is in it.
        let atLimit = try FileHandle(forWritingTo: source)
        try atLimit.truncate(atOffset: UInt64(AudioFileLimits.standard.maximumSourceBytes))
        try atLimit.close()
        let resized = URL(fileURLWithPath: source.path)  // A URL remembers the size it read.
        await #expect(throws: AudioFileError.invalidAudio) { try await MacAudioFileDecoder().decode(resized, limits: .standard) }
    }

}
