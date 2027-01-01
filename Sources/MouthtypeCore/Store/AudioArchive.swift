import Foundation

/// 16 kHz mono 16-bit PCM WAV files at `<support dir>/audio/<dictation id>.wav`.
public struct AudioArchive: Sendable {
    public struct Entry: Equatable, Sendable {
        public var url: URL
        public var byteSize: Int
    }

    public enum ArchiveError: Error, Equatable {
        case notWav
    }

    /// Balanced preset: 90 days or 2 GB, whichever hits first.
    public static let defaultRetention: TimeInterval = 90 * 24 * 3600
    public static let defaultMaxTotalBytes = 2 * 1024 * 1024 * 1024
    public static let sampleRate = 16_000
    /// How long a failed or never-finished take's audio, and any in-progress copy, is kept for recovery before
    /// retention treats it like any other audio: after this grace it follows the age and size limit. Well past `DictationRecovery.window`, which is only how far back a
    /// launch offers a recovery.
    public static let recoveryGrace: TimeInterval = 30 * 24 * 3600

    public let directory: URL

    public init(supportDirectory: URL) {
        directory = supportDirectory.appendingPathComponent("audio", isDirectory: true)
    }

    public func url(for id: String) -> URL {
        directory.appendingPathComponent("\(id).wav")
    }

    /// The in-progress copy of a recording that has not ended yet.
    public func partialURL(for id: String) -> URL {
        directory.appendingPathComponent("\(id).partial.wav")
    }

    /// Writes the finished recording, then drops its in-progress copy.
    @discardableResult
    public func write(samples: [Float], id: String) throws -> Entry {
        let data = Self.wavData(samples: samples)
        let url = url(for: id)
        try Self.writeAtomically(data, to: url)
        discardPartial(id: id)
        return Entry(url: url, byteSize: data.count)
    }

    /// Writes `data` whole or not at all, making the folder it goes in.
    static func writeAtomically(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    /// Adds the next stretch of a recording in progress to `<id>.partial.wav`. The header claims the largest size a
    /// WAV can, so the file reads back as far as it got if the app dies mid-recording.
    public func appendPartial(samples: [Float], id: String) throws {
        guard !samples.isEmpty else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = partialURL(for: id)
        if !FileManager.default.fileExists(atPath: url.path) {
            try Self.header(riffSize: .max, dataSize: .max).write(to: url, options: .atomic)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Self.pcm(samples))
    }

    /// The ids with an in-progress copy, left by a crash or a failed save. A missing directory has none.
    public func partialIDs() throws -> [String] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .map(\.lastPathComponent)
            .filter { $0.hasSuffix(".partial.wav") }
            .map { String($0.dropLast(".partial.wav".count)) }
            .sorted()
    }

    /// Ends an in-progress copy where it is: writes its true sizes into the header and renames it to the finished name.
    /// Nil when there is no copy or it holds no audio, and an empty one is removed. On a throw the copy stays.
    @discardableResult
    public func finishPartial(id: String) throws -> Entry? {
        let partial = partialURL(for: id)
        guard FileManager.default.fileExists(atPath: partial.path) else { return nil }
        let handle = try FileHandle(forUpdating: partial)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        var dataSize: UInt32 = 0
        // Shorter than a header, it holds no audio.
        if length >= 44 {
            try handle.seek(toOffset: 0)
            let head = [UInt8](try handle.read(upToCount: 44) ?? Data())
            guard head.count == 44, head[0..<4] == Array("RIFF".utf8)[...], head[8..<12] == Array("WAVE".utf8)[...],
                head[36..<40] == Array("data".utf8)[...]
            else { throw ArchiveError.notWav }
            // A write cut short can leave half a sample.
            dataSize = UInt32(min(length - 44, UInt64(UInt32.max - 36))) & ~1
        }
        guard dataSize > 0 else {
            try FileManager.default.removeItem(at: partial)
            return nil
        }
        try handle.truncate(atOffset: 44 + UInt64(dataSize))
        try handle.seek(toOffset: 4)
        try handle.write(contentsOf: Self.le32(36 + dataSize))
        try handle.seek(toOffset: 40)
        try handle.write(contentsOf: Self.le32(dataSize))
        let finished = url(for: id)
        try FileManager.default.moveItem(at: partial, to: finished)
        return Entry(url: finished, byteSize: 44 + Int(dataSize))
    }

    /// Removes a take's archived WAV and in-progress copy.
    public func remove(id: String) {
        try? FileManager.default.removeItem(at: url(for: id))
        discardPartial(id: id)
    }

    /// Like `remove(id:)`, but a file that exists and can't be removed throws, and a missing one is fine. `extra` are other
    /// files the caller knows belong to this take.
    public func removeStrict(id: String, also extra: [URL] = []) throws {
        try Self.removeStrict([url(for: id), partialURL(for: id)] + extra)
    }

    /// Removes every one of `urls`. A file that exists and can't be removed throws after the rest have been tried.
    static func removeStrict(_ urls: [URL]) throws {
        let manager = FileManager.default
        var firstError: Error?
        for url in urls {
            do {
                try manager.removeItem(at: url)
            } catch {
                if manager.fileExists(atPath: url.path) { firstError = firstError ?? error }
            }
        }
        if let firstError { throw firstError }
    }

    /// Removes every WAV in the archive, finished or in progress, with or without a row, plus `extra` files the caller knows
    /// belong to takes. A file that exists and can't be removed throws after the rest have been tried, and so does an
    /// archive directory that exists but can't be listed. A missing directory is an empty archive.
    public func removeAll(also extra: [URL] = []) throws {
        let manager = FileManager.default
        var listed: [URL] = []
        if manager.fileExists(atPath: directory.path) {
            listed = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        }
        var firstError: Error?
        for url in listed.filter({ $0.pathExtension == "wav" }) + extra {
            do {
                try manager.removeItem(at: url)
            } catch {
                if manager.fileExists(atPath: url.path) { firstError = firstError ?? error }
            }
        }
        if let firstError { throw firstError }
    }

    public func discardPartial(id: String) {
        try? FileManager.default.removeItem(at: partialURL(for: id))
    }

    /// The samples of a WAV at `url`, cut at the end of the file when its header claims more.
    public static func read(contentsOf url: URL) throws -> [Float] {
        try samples(fromWAV: Data(contentsOf: url))
    }

    public func read(id: String) throws -> [Float] {
        try Self.samples(fromWAV: Data(contentsOf: url(for: id)))
    }

    /// The file names in the archive directory, or nil when it is missing or can't be listed. Callers deciding that audio
    /// is gone must treat nil as "unknown", never as "everything is gone".
    public func listedFileNames() -> Set<String>? {
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return nil }
        return Set(urls.map(\.lastPathComponent))
    }

    /// Deletes files older than `cutoff`, then the oldest of the rest until the total fits `maxTotalBytes`.
    /// When supplied, only `eligibleIDs` are counted or removed. `recoveryIDs` (failed and unfinished takes) and crash
    /// partials join them only once their file is older than `recoveryCutoff`. A file with no matching row (an id missing from `knownIDs`), finished or in progress, counts like a failed take: kept until
    /// `recoveryCutoff`, then subject to the age and size limit. Without `knownIDs` such files are left alone. A delete that fails leaves its file for the next sweep, and the rest still run. Returns the ids of rows
    /// whose WAV was actually removed so the caller can null `audio_path` (partials are not reported); throws only when a
    /// delete failed and none succeeded.
    public func purge(
        olderThan cutoff: Date, maxTotalBytes: Int = defaultMaxTotalBytes, eligibleIDs: Set<String>? = nil,
        recoveryIDs: Set<String> = [], recoveryCutoff: Date? = nil, knownIDs: Set<String>? = nil
    ) throws -> [String] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return [] }
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        var files: [(id: String, url: URL, date: Date, size: Int, isPartial: Bool)] = []
        for url in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) where url.pathExtension == "wav" {
            let values = try url.resourceValues(forKeys: Set(keys))
            let date = values.contentModificationDate ?? .distantPast
            let isPartial = url.lastPathComponent.hasSuffix(".partial.wav")
            var id = url.deletingPathExtension().lastPathComponent
            if isPartial {
                id = String(id.dropLast(".partial".count))
                guard let recoveryCutoff, date < recoveryCutoff else { continue }
            } else if let eligibleIDs, !eligibleIDs.contains(id) {
                // A WAV with no row (the store was missing, `begin` failed, or the database was replaced) is held for the same
                // grace as a failed take, then follows the age and size limit instead of living forever.
                let isOrphan = knownIDs.map { !$0.contains(id) } ?? false
                guard recoveryIDs.contains(id) || isOrphan, let recoveryCutoff, date < recoveryCutoff else { continue }
            }
            files.append((id, url, date, values.fileSize ?? 0, isPartial))
        }
        files.sort { $0.date < $1.date }

        var removed: [String] = []
        var firstError: Error?
        var total = files.reduce(0) { $0 + $1.size }
        for file in files where file.date < cutoff || total > maxTotalBytes {
            do {
                try manager.removeItem(at: file.url)
            } catch {
                // Still on disk: skip it and retry next sweep. Already gone counts as removed.
                if manager.fileExists(atPath: file.url.path) {
                    firstError = firstError ?? error
                    continue
                }
            }
            if !file.isPartial { removed.append(file.id) }
            total -= file.size
        }
        if removed.isEmpty, let firstError { throw firstError }
        return removed
    }

    static func wavData(samples: [Float]) -> Data {
        let dataSize = UInt32(samples.count * 2)
        let head = header(riffSize: 36 + dataSize, dataSize: dataSize)
        var data = Data(count: head.count + samples.count * 2)
        data.replaceSubrange(0..<head.count, with: head)
        data.withUnsafeMutableBytes { raw in
            let out = raw.baseAddress!.advanced(by: head.count).assumingMemoryBound(to: Int16.self)
            for index in 0..<samples.count { out[index] = pcm16(samples[index]).littleEndian }
        }
        return data
    }

    private static func header(riffSize: UInt32, dataSize: UInt32) -> Data {
        var data = Data(capacity: 44)
        data.append(contentsOf: Array("RIFF".utf8))
        data.append(le32(riffSize))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        data.append(le32(16))
        data.append(le16(1))  // PCM
        data.append(le16(1))  // mono
        data.append(le32(UInt32(sampleRate)))
        data.append(le32(UInt32(sampleRate * 2)))  // byte rate
        data.append(le16(2))  // block align
        data.append(le16(16))  // bits per sample
        data.append(contentsOf: Array("data".utf8))
        data.append(le32(dataSize))
        return data
    }

    private static func pcm(_ samples: [Float]) -> Data {
        var data = Data(count: samples.count * 2)
        data.withUnsafeMutableBytes { raw in
            let out = raw.baseAddress!.assumingMemoryBound(to: Int16.self)
            for index in 0..<samples.count { out[index] = pcm16(samples[index]).littleEndian }
        }
        return data
    }

    @inline(__always) private static func pcm16(_ s: Float) -> Int16 {
        Int16(max(-1, min(1, s)) * 32767)
    }

    static func samples(fromWAV data: Data) throws -> [Float] {
        let bytes = [UInt8](data)
        guard bytes.count >= 12, bytes[0..<4] == Array("RIFF".utf8)[...], bytes[8..<12] == Array("WAVE".utf8)[...] else {
            throw ArchiveError.notWav
        }
        var offset = 12
        while offset + 8 <= bytes.count {
            let size = Int(bytes[offset + 4]) | Int(bytes[offset + 5]) << 8 | Int(bytes[offset + 6]) << 16 | Int(bytes[offset + 7]) << 24
            let body = offset + 8
            if bytes[offset..<offset + 4] == Array("data".utf8)[...] {
                let end = min(bytes.count, body + size)
                var out: [Float] = []
                out.reserveCapacity((end - body) / 2)
                var i = body
                while i + 1 < end {
                    out.append(Float(Int16(bitPattern: UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8)) / 32767)
                    i += 2
                }
                return out
            }
            offset = body + size + (size & 1)
        }
        throw ArchiveError.notWav
    }

    private static func le32(_ v: UInt32) -> Data {
        var x = v.littleEndian
        return Data(bytes: &x, count: 4)
    }

    private static func le16(_ v: UInt16) -> Data {
        var x = v.littleEndian
        return Data(bytes: &x, count: 2)
    }
}
