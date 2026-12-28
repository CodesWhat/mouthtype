import Foundation
import MouthtypeCore
import Testing
@testable import MouthtypeMac

private struct CommandTestDecoder: AudioFileDecoding {
    func decode(_ url: URL, limits: AudioFileLimits) async throws -> DecodedAudioFile {
        DecodedAudioFile(samples: [0.1], durationSeconds: 1)
    }
}

private struct CommandTestEngine: Transcriber {
    let id = "test"
    let displayName = "Test"

    func prepare() async throws {}

    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(
            text: "Hello.", words: [WordTiming(word: "Hello.", start: 0.25, end: 0.75, confidence: 1)],
            processingSeconds: 0, engineID: id)
    }
}

private struct CommandTestSpeakers: SpeakerDiarizing {
    func prepare(report: @escaping @Sendable (EnginePreparation) async -> Void) async throws {}
    func spans(in samples: [Float]) async throws -> [SpeakerSpan] {
        [SpeakerSpan(speaker: "voice", start: 0, end: 1)]
    }
}

@Suite struct FileTranscriptionCommandTests {
    typealias Command = FileTranscriptionCommand

    @Test func parsesDefaultsOptionsAndDashPath() throws {
        let defaults = try Command.Options(["take.wav"])
        #expect(defaults.path == "take.wav")
        #expect(defaults.format == .txt)
        #expect(!defaults.speakers)
        let options = try Command.Options(["--speakers", "--format", "json", "--", "-take.wav"])
        #expect(options.path == "-take.wav")
        #expect(options.format == .json)
        #expect(options.speakers)
    }

    @Test(arguments: [[], ["a.wav", "b.wav"], ["--format"], ["a.wav", "--format", "csv"], ["--unknown", "a.wav"]])
    func rejectsInvalidArguments(_ arguments: [String]) {
        #expect(throws: Command.UsageError.self) { _ = try Command.Options(arguments) }
    }

    @Test func rendersAllFourFormats() async throws {
        let result = try await makeJob().run(URL(filePath: "/example.wav"))
        #expect(try Command.render(result, format: .txt) == "Hello.\n")
        #expect(try Command.render(result, format: .srt).contains("00:00:00,250 --> 00:00:00,750\nHello."))
        #expect(try Command.render(result, format: .vtt).hasPrefix("WEBVTT\n\n00:00:00.250 --> 00:00:00.750\nHello."))
        let json = try decodeJSON(Command.render(result, format: .json))
        let transcription = try #require(json["transcription"] as? [String: Any])
        #expect(transcription["text"] as? String == "Hello.")
        #expect(json["durationSeconds"] as? Double == 1)
    }

    @Test func includesSpeakerLabels() async throws {
        let result = try await makeJob().run(URL(filePath: "/example.wav"), speakers: CommandTestSpeakers())
        #expect(try Command.render(result, format: .txt) == "Speaker 1: Hello.\n")
        #expect(try Command.render(result, format: .srt).contains("Speaker 1: Hello."))
        #expect(try Command.render(result, format: .vtt).contains("<v Speaker 1>Hello."))
        let json = try decodeJSON(Command.render(result, format: .json))
        let turns = try #require(json["speakerTurns"] as? [[String: Any]])
        #expect(turns.first?["speaker"] as? Int == 1)
        #expect(turns.first?["text"] as? String == "Hello.")
    }

    @Test func rejectsMissingInput() throws {
        let path = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).wav").path
        let options = try Command.Options([path])
        #expect(throws: Command.InputError("Can't open \(path): no such file")) { _ = try options.inputURL() }
    }

    @Test func saysWhenInputCannotBeReadForLackOfPermission() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data().write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        let options = try Command.Options([url.path])
        #expect(throws: Command.InputError("Can't open \(url.path): permission denied")) { _ = try options.inputURL() }
    }

    @Test func rejectsOversizedInputBeforePreparingEngine() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data().write(to: url)
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: UInt64(AudioFileLimits.standard.maximumSourceBytes) + 1)
        try file.close()

        let options = try Command.Options([url.path])
        let source = try options.inputURL()
        let job = AudioFileTranscription(
            decoder: MacAudioFileDecoder(), engine: CommandTestEngine(),
            beforeTranscribing: { Issue.record("Prepared an engine for an oversized input") })
        await #expect(throws: AudioFileError.tooLarge) { try await job.run(source) }
    }

    private func makeJob() -> AudioFileTranscription {
        AudioFileTranscription(decoder: CommandTestDecoder(), engine: CommandTestEngine())
    }

    private func decodeJSON(_ text: String) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }
}
