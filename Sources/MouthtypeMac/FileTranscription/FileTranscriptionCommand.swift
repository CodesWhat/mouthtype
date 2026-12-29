import Darwin
import Foundation
import MouthtypeCore

public enum FileTranscriptionCommand {
    static let usage = "Usage: mouthtype transcribe <file> [--format txt|srt|vtt|json] [--speakers]"

    enum Format: String {
        case txt, srt, vtt, json
    }

    struct Options: Equatable {
        var path: String
        var format: Format
        var speakers: Bool

        init(_ arguments: [String]) throws {
            var path: String?
            var format: Format?
            var flagsEnded = false
            var remaining = arguments[...]
            speakers = false
            while let argument = remaining.popFirst() {
                switch (flagsEnded, argument) {
                case (false, "--"):
                    flagsEnded = true
                case (false, "--format"):
                    guard format == nil, let name = remaining.popFirst(), let value = Format(rawValue: name) else {
                        throw UsageError("Choose one format: txt, srt, vtt or json.")
                    }
                    format = value
                case (false, "--speakers"):
                    guard !speakers else { throw UsageError("Specify --speakers once.") }
                    speakers = true
                default:
                    if !flagsEnded && argument.hasPrefix("-") { throw UsageError("Unknown option \(argument).") }
                    guard path == nil, !argument.isEmpty else { throw UsageError("Choose one audio or video file.") }
                    path = argument
                }
            }
            guard let path else { throw UsageError("Choose an audio or video file.") }
            self.path = path
            self.format = format ?? .txt
        }

        func inputURL() throws -> URL {
            let url = URL(filePath: path, directoryHint: .notDirectory)
            guard access(url.path, R_OK) == 0 else {
                let reason = errno == EACCES || errno == EPERM ? "permission denied" : "no such file"
                throw InputError("Can't open \(path): \(reason)")
            }
            return url
        }
    }

    struct InputError: Error, LocalizedError, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    struct UsageError: Error, LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    public static func run(_ arguments: [String]) async -> Int32 {
        if arguments == ["--help"] || arguments == ["-h"] {
            print(usage)
            return 0
        }
        do {
            let options = try Options(arguments)
            let url = try options.inputURL()
            // Keep engine and model download messages out of the transcript stream.
            let descriptor = dup(STDOUT_FILENO)
            guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
            let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            guard dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else { throw CocoaError(.fileWriteUnknown) }
            let result = try await transcribe(url, speakers: options.speakers)
            if let notice = result.speakerNotice { writeError(notice) }
            try output.write(contentsOf: Data(render(result, format: options.format).utf8))
            return 0
        } catch let error as UsageError {
            writeError(error.localizedDescription + "\n" + usage)
            return EX_USAGE
        } catch {
            writeError(error.localizedDescription)
            return 1
        }
    }

    static func transcribe(_ url: URL, speakers: Bool) async throws -> AudioFileTranscript {
        let language = DictationLanguageSetting.load().request()
        let engine = try EngineCatalog.make(id: language.speechEngineID)
        return try await transcribe(url, speakers: speakers, language: language, engine: engine)
    }

    static func transcribe(
        _ url: URL, speakers: Bool, language: DictationLanguageRequest, engine: any Transcriber
    ) async throws -> AudioFileTranscript {
        let job = AudioFileTranscription(
            decoder: MacAudioFileDecoder(), engine: engine,
            beforeTranscribing: { try await engine.prepare() }, language: { language })
        let diarizer = speakers ? FluidSpeakerDiarizer() : nil
        return try await job.run(url, speakers: diarizer)
    }

    static func render(_ result: AudioFileTranscript, format: Format) throws -> String {
        let transcript = result.transcription
        let turns = result.speakerTurns
        switch format {
        case .txt:
            let text = turns.isEmpty ? transcript.text : SpeakerLabeling.text(turns)
            return text.isEmpty ? "" : text + "\n"
        case .srt, .vtt:
            let cues = turns.isEmpty ? SubtitleFormatter.cues(from: transcript.words) : SubtitleFormatter.cues(from: turns)
            guard !cues.isEmpty else { throw AudioFileError.noWordTimings }
            return format == .srt ? SubtitleFormatter.srt(cues) : SubtitleFormatter.vtt(cues)
        case .json:
            let output = JSONTranscript(
                transcription: transcript, durationSeconds: result.durationSeconds,
                speakerTurns: turns.map { JSONTranscript.Turn(speaker: $0.speaker, text: $0.text, words: $0.words) },
                speakerNotice: result.speakerNotice)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return String(decoding: try encoder.encode(output), as: UTF8.self) + "\n"
        }
    }

    private struct JSONTranscript: Encodable {
        struct Turn: Encodable {
            let speaker: Int
            let text: String
            let words: [WordTiming]
        }
        let transcription: Transcription
        let durationSeconds: Double
        let speakerTurns: [Turn]
        let speakerNotice: String?
    }

    private static func writeError(_ message: String) {
        FileHandle.standardError.write(Data(("mouthtype: " + message + "\n").utf8))
    }
}
