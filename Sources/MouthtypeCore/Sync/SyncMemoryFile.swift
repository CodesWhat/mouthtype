import CryptoKit
import Darwin
import Foundation

/// Why sync won't run.
public enum SyncStop: Error, Equatable, LocalizedError {
    case newerMemory(Int)
    case unreadableMemory
    /// The library lock can't be made, or something kept it, so the app's saves and sync's writes could undo each other.
    case noLock
    /// A library was replaced but couldn't be flushed or read back.
    case unconfirmed
    /// A library no longer held what the run planned over by the time it came to be written.
    case changed

    public var errorDescription: String? {
        switch self {
        case .newerMemory: "Sync was last used by a newer version of Mouthtype. Update Mouthtype to sync again."
        case .unreadableMemory: "Mouthtype couldn't read what it last synced, so it left your libraries as they are."
        case .noLock: "Mouthtype couldn't lock your library files, so it left them as they are."
        case .changed: "A library changed while Mouthtype was syncing, so it will look again next time."
        case .unconfirmed: "Mouthtype couldn't check what it wrote to your libraries, so it will look again next time."
        }
    }
}

/// `sync-memory.json`, beside the libraries: the `SyncMemory`, plus what tells that this Mac is a copy or went back in time.
/// Only the runner holds one, so each read, change and save is one step that nothing interrupts.
struct SyncMemoryFile {
    static let fileName = "sync-memory.json"

    let url: URL
    /// A hash, so the file never holds the hardware ID itself.
    private let hardware: String
    /// This Mac's counter as of the last save before a send, so iCloud never holds a higher one of its counters.
    private var sent: Int64 = 0

    private struct Extra: Codable {
        var hardware: String
        var sent: Int64
    }

    /// The memory's own keys, with `Extra`'s beside them.
    private struct Saved: Encodable {
        var memory: SyncMemory
        var extra: Extra

        func encode(to encoder: any Encoder) throws {
            try memory.encode(to: encoder)
            try extra.encode(to: encoder)
        }
    }

    init(folder: URL, hardwareID: String, fileName: String = SyncMemoryFile.fileName) {
        url = folder.appendingPathComponent(fileName)
        hardware = SHA256.hash(data: Data("mouthtype-sync:\(hardwareID)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// What's saved, or new memory when there's no file. Memory from another Mac comes back with a new ID, and so does memory
    /// that `remote` shows was restored from a backup: its next counters could otherwise cover edits it never saw. Edits noticed
    /// on a restored Mac before its first fetch are still made under the old ID.
    mutating func load(remote: [SyncID: SyncRecord] = [:]) throws -> SyncMemory {
        let data: Data
        do { data = try Data(contentsOf: url) } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            sent = 0
            return SyncMemory(macID: UUID().uuidString)
        } catch { throw SyncStop.unreadableMemory }
        switch SyncMemory.decode(data) {
        case .newerVersion(let format): throw SyncStop.newerMemory(format)
        case .unreadable: throw SyncStop.unreadableMemory
        case .usable(var memory):
            guard let extra = try? JSONDecoder().decode(Extra.self, from: data) else { throw SyncStop.unreadableMemory }
            sent = extra.sent
            let isCopy = extra.hardware != hardware
            if isCopy || remote.values.contains(where: { $0.version.counters[memory.macID] ?? 0 > extra.sent }) {
                memory = memory.copied(toMac: UUID().uuidString)
                sent = 0
            }
            return memory
        }
    }

    /// Atomic, and only the user can read it.
    mutating func save(_ memory: SyncMemory, beforeSending: Bool = false) throws {
        if beforeSending { sent = memory.lastCounter }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(Saved(memory: memory, extra: Extra(hardware: hardware, sent: sent)))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let new = url.appendingPathExtension("new")
        unlink(new.path)
        let descriptor = open(new.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw Self.systemError() }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try file.write(contentsOf: data)
        guard SyncFile.flush(new), rename(new.path, url.path) == 0, SyncFile.flush(url) else { throw Self.systemError() }
    }

    func delete() throws {
        for file in [url, url.appendingPathExtension("new")] {
            do { try FileManager.default.removeItem(at: file) } catch let error as CocoaError where error.code == .fileNoSuchFile {}
        }
    }

    private static func systemError() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
}
