import Foundation
import MouthtypeCore
import os

final class FilePhrases: Sendable {
    enum Failure: LocalizedError {
        case invalid(String)
        case changed

        var errorDescription: String? {
            switch self {
            case .invalid(let message): message
            case .changed: "This phrase changed outside the editor. Reload the library before saving or deleting it."
            }
        }
    }

    let url: URL
    private let lastGood = OSAllocatedUnfairLock(initialState: [Snippet]())

    init(url: URL = FilePhrases.defaultURL()) { self.url = url }

    static func defaultURL() -> URL {
        TranscriptStore.defaultURL().deletingLastPathComponent().appendingPathComponent("phrases.json")
    }

    func all() throws -> [Snippet] {
        try lastGood.withLock { current in
            let entries = try read()
            current = entries
            return entries
        }
    }

    private struct FileStamp: Equatable {
        var exists: Bool
        var modified: Date?
        var size: Int?
    }

    private let healthCheck = OSAllocatedUnfairLock<(stamp: FileStamp, error: String?)?>(initialState: nil)
    /// How many times `healthError()` has actually read the file. Lets a test check the gate.
    let healthReads = OSAllocatedUnfairLock(initialState: 0)

    /// The error a read of the file would give, or nil when it parses. The file is read again only when its modification
    /// time or size changed since the last check, so polling this on every menu open costs one stat.
    func healthError() -> String? {
        let stamp = currentStamp()
        if let last = healthCheck.withLock({ $0 }), last.stamp == stamp { return last.error }
        healthReads.withLock { $0 += 1 }
        let message: String?
        do { _ = try all(); message = nil } catch { message = error.localizedDescription }
        healthCheck.withLock { $0 = (stamp, message) }
        return message
    }

    private func currentStamp() -> FileStamp {
        // A fresh URL each time: a URL caches its resource values, which would hide a change.
        let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        return FileStamp(exists: values != nil, modified: values?.contentModificationDate, size: values?.fileSize)
    }

    private let snippetStamp = OSAllocatedUnfairLock<FileStamp?>(initialState: nil)
    /// How many times `snippets()` has actually read the file. Lets a test check the gate.
    let snippetReads = OSAllocatedUnfairLock(initialState: 0)

    /// The phrases for a take. The file is read again only when its modification time or size changed since the last
    /// read, so a take costs one stat. A file that fails to parse keeps the last good list.
    func snippets() -> [Snippet] {
        let stamp = currentStamp()
        if snippetStamp.withLock({ $0 }) == stamp { return lastGood.withLock { $0 } }
        snippetReads.withLock { $0 += 1 }
        defer { snippetStamp.withLock { $0 = stamp } }
        do { return try all() } catch { return lastGood.withLock { $0 } }
    }

    func save(original: Snippet?, phrase: Snippet) throws {
        try locked {
            try lastGood.withLock { current in
                var entries = try read()
                let phrase = try Self.validate([phrase])[0]
                if let original {
                    guard let index = entries.firstIndex(of: original) else { throw Failure.changed }
                    entries[index] = phrase
                } else {
                    entries.append(phrase)
                }
                entries = try Self.validate(entries)
                try write(entries)
                current = entries
            }
        }
    }

    /// Returns where the phrase was, so `insert` can put it back.
    @discardableResult
    func remove(_ phrase: Snippet) throws -> Int {
        try locked {
            try lastGood.withLock { current -> Int in
                var entries = try read()
                guard let index = entries.firstIndex(of: phrase) else { throw Failure.changed }
                entries.remove(at: index)
                try write(entries)
                current = entries
                return index
            }
        }
    }

    /// Puts a removed phrase back at `index`, or at the end when the list is now shorter. Its trigger must still be free.
    func insert(_ phrase: Snippet, at index: Int) throws {
        try locked {
            try lastGood.withLock { current in
                var entries = try read()
                entries.insert(phrase, at: min(max(index, 0), entries.count))
                entries = try Self.validate(entries)
                try write(entries)
                current = entries
            }
        }
    }

    /// Adds phrases in one write, keeping the saved ones. Throws `.changed` when the library isn't `expected` any more.
    func importPhrases(_ additions: [Snippet], expecting expected: [Snippet]) throws {
        try locked { try importPhrasesHoldingLock(additions, expecting: expected) }
    }

    /// `importPhrases` for a caller that holds the library lock.
    func importPhrasesHoldingLock(_ additions: [Snippet], expecting expected: [Snippet]) throws {
        try lastGood.withLock { current in
            var entries = try read()
            guard entries == expected else { throw Failure.changed }
            entries = try Self.validate(entries + additions)
            try write(entries)
            current = entries
        }
    }

    /// Writes the whole list, for sync, which already holds the library lock.
    func replace(with entries: [Snippet], marks: Bool) throws {
        try lastGood.withLock { current in
            try write(entries, marks: marks)
            current = entries
        }
    }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        try LibraryLock.saving(in: url.deletingLastPathComponent(), body)
    }

    static func triggerKey(_ text: String) -> String {
        PhraseKey.normalized(text)
    }

    static func validate(_ entries: [Snippet]) throws -> [Snippet] {
        var seen = Set<String>()
        return try entries.map { entry in
            let trigger = entry.trigger.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !trigger.isEmpty else { throw Failure.invalid("Enter a phrase to say.") }
            guard !entry.expansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Failure.invalid("Enter the text to insert.")
            }
            guard trigger.count <= 128 else { throw Failure.invalid("Keep the spoken phrase under 129 characters.") }
            guard entry.expansion.count <= 16_000 else { throw Failure.invalid("Keep the replacement under 16,001 characters.") }
            guard seen.insert(triggerKey(trigger)).inserted else {
                throw Failure.invalid("A phrase with this trigger already exists.")
            }
            return Snippet(trigger: trigger, expansion: entry.expansion)
        }
    }

    func read() throws -> [Snippet] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try Self.entries(in: Data(contentsOf: url))
    }

    static let sizeLimit = 1_048_576

    /// The list in a phrase file's contents, if it keeps the library's rules.
    static func entries(in data: Data) throws -> [Snippet] {
        guard data.count <= sizeLimit else { throw Failure.invalid("The phrase library is larger than 1 MB.") }
        let entries: [Snippet]
        do { entries = try JSONDecoder().decode([Snippet].self, from: data) } catch { throw Failure.invalid("The phrase library could not be read. Fix phrases.json and reload it.") }
        return try validate(entries)
    }

    /// The contents of a phrase file holding `entries`.
    static func encoded(_ entries: [Snippet]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(entries)
        data.append(0x0A)
        return data
    }

    private func write(_ entries: [Snippet], marks: Bool = true) throws {
        let data = try Self.encoded(entries)
        guard data.count <= Self.sizeLimit else { throw Failure.invalid("The phrase library is larger than 1 MB.") }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if marks { try SyncMarker.noteStart(of: url, kind: .phrase) }
        try data.write(to: url, options: .atomic)
    }
}
