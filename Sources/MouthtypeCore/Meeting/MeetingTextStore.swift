import Foundation
import os

/// What is kept of a meeting's transcript and notes.
public struct MeetingText: Sendable, Codable, Equatable {
    public static let currentVersion = 1
    public var version = MeetingText.currentVersion
    /// The transcript with no speaker labels.
    public var transcript: String
    public var words: [WordTiming]
    public var speakerTurns: [SpeakerTurn]
    public var speakerNotice: String?
    public var speakerStepFailed: Bool
    public var duration: Double?
    public var notes: MeetingNotes?
    /// Why the recording stopped, or what is missing from it.
    public var note: String?

    public init(
        transcript: String, words: [WordTiming], speakerTurns: [SpeakerTurn], speakerNotice: String?, speakerStepFailed: Bool,
        duration: Double?, notes: MeetingNotes?, note: String? = nil
    ) {
        self.transcript = transcript
        self.words = words
        self.speakerTurns = speakerTurns
        self.speakerNotice = speakerNotice
        self.speakerStepFailed = speakerStepFailed
        self.duration = duration
        self.notes = notes
        self.note = note
    }
}

/// The saved transcripts and notes of meetings, one JSON file each in `text/` beside the recordings' `audio/`. Every read,
/// write and delete of them runs on one queue, so saves land in the order they are asked for and none lands after a delete.
public final class MeetingTextStore: Sendable {
    public let recordings: AudioArchive
    public let directory: URL
    let queue = DispatchQueue(label: "com.codeswhat.mouthtype.meeting-text", qos: .userInitiated)
    private static let log = Logger(subsystem: "com.codeswhat.mouthtype", category: "meeting-text")

    public init(recordings: AudioArchive) {
        self.recordings = recordings
        directory = recordings.directory.deletingLastPathComponent().appendingPathComponent("text", isDirectory: true)
    }

    public func url(for id: String) -> URL {
        directory.appendingPathComponent("\(id).json", isDirectory: false)
    }

    /// The id of the recording at `url`, nil unless that is a finished recording directly in the recordings folder.
    public func id(for url: URL) -> String? {
        let name = url.lastPathComponent
        func path(_ folder: URL) -> String { folder.standardizedFileURL.resolvingSymlinksInPath().path }
        guard url.isFileURL, name.hasSuffix(".wav"), !name.hasSuffix(".partial.wav"),
            path(url.deletingLastPathComponent()) == path(recordings.directory)
        else { return nil }
        let id = String(name.dropLast(".wav".count))
        return Self.isFileName(id) ? id : nil
    }

    /// An id that is one file name, so a path made from it stays in its folder.
    private static func isFileName(_ id: String) -> Bool {
        !id.isEmpty && !id.hasPrefix(".") && !id.contains("/") && !id.contains("\0")
    }

    /// Nil when nothing is saved, when the recording is gone, or when the file is damaged or from another version.
    public func load(id: String) async -> MeetingText? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.read(id: id)) }
        }
    }

    /// Queued at once. `completion` hears false when nothing was written: the recording is gone, the file already there
    /// can't be read by this version, or the write failed.
    public func save(_ text: MeetingText, id: String, completion: @escaping @Sendable (Bool) -> Void = { _ in }) {
        queue.async { completion(self.write(text, id: id)) }
    }

    /// The recording, then its text. The text stays when the recording can't be removed.
    public func delete(id: String) throws {
        try queue.sync {
            guard Self.isFileName(id) else { throw CocoaError(.fileWriteInvalidFileName) }
            try recordings.removeStrict(id: id)
            try AudioArchive.removeStrict([url(for: id)])
        }
    }

    /// Every recording and every saved text, with the failure rules of `AudioArchive.removeAll`. Anything else in the text
    /// folder is left.
    public func removeAll() throws {
        try queue.sync {
            var saved: [URL] = []
            if FileManager.default.fileExists(atPath: directory.path) {
                saved = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])
                    .filter(isSavedText)
            }
            try recordings.removeAll(also: saved)
        }
    }

    /// A regular JSON file that is a meeting's: named as the recorder names one or for a recording that is there, or holding
    /// what a saved text holds, so a renamed recording's words don't outlast it.
    private func isSavedText(_ url: URL) -> Bool {
        guard url.pathExtension == "json", (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return false }
        let name = url.deletingPathExtension().lastPathComponent
        if name.range(of: #"^Meeting \d{4}-\d{2}-\d{2} at \d{2}\.\d{2}\.\d{2}( \d+)?$"#, options: .regularExpression) != nil { return true }
        if FileManager.default.fileExists(atPath: recordings.url(for: name).path) { return true }
        guard let data = try? Data(contentsOf: url) else { return false }
        return (try? JSONDecoder().decode(MeetingText.self, from: data)) != nil
    }

    /// Returns once everything queued is done.
    public func flush() {
        queue.sync {}
    }

    private func read(id: String) -> MeetingText? {
        guard Self.isFileName(id), FileManager.default.fileExists(atPath: recordings.url(for: id).path),
            let data = try? Data(contentsOf: url(for: id)), let text = try? JSONDecoder().decode(MeetingText.self, from: data),
            text.version == MeetingText.currentVersion
        else { return nil }
        return text
    }

    private func write(_ text: MeetingText, id: String) -> Bool {
        guard Self.isFileName(id), FileManager.default.fileExists(atPath: recordings.url(for: id).path) else { return false }
        let url = url(for: id)
        // What this version can't read isn't its to replace.
        guard !FileManager.default.fileExists(atPath: url.path) || read(id: id) != nil else { return false }
        do {
            try AudioArchive.writeAtomically(JSONEncoder().encode(text), to: url)
            return true
        } catch {
            // The domain and code only: the description can name files.
            let error = error as NSError
            Self.log.error("could not save a meeting's text: \(error.domain, privacy: .public) \(error.code, privacy: .public)")
            return false
        }
    }
}
