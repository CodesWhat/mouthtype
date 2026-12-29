import Darwin
import Foundation

/// What a library file holds, in sync's terms.
public enum SyncFileState: Sendable, Equatable {
    /// No file. The app writes an empty list when the last entry goes, so this isn't an empty library.
    case missing
    case records([String: SyncValue])
    /// It doesn't parse, breaks its store's rules or can't be opened. Never the same as empty.
    case unreadable
}

/// A library file that sync can read and change.
public protocol SyncStore: Sendable {
    var syncKind: SyncKind { get }
    /// The library file.
    var url: URL { get }
    /// A plain read, which doesn't need the lock.
    func syncState() -> SyncFileState
    /// Makes the writes it can in one atomic replacement of the file, and returns their IDs once they read back as asked. `expected`
    /// is what the writes were planned over (none for a missing file): when the contents the new file would be built from hold
    /// anything else, it throws `SyncStop.changed` without writing, or a file gone since would come back with these entries alone. A value
    /// it would refuse or change is left out on its own. `restoring` puts back what the file held before: the limits on what's
    /// typed don't apply, it's all of them or none, and a file started this way is marked until it's done. Throws
    /// `SyncStop.unconfirmed` once the file may have changed. Call with the library lock held.
    func syncApply(_ writes: [SyncWrite], over expected: [String: SyncValue], restoring: Bool) throws -> Set<SyncID>
}

/// A note beside a library that its file was started from nothing while sync had memory. The file before it was lost, so what
/// memory holds is put back into the new one.
public enum SyncMarker {
    public struct Failed: Error, Equatable, LocalizedError {
        public var errorDescription: String? { "Mouthtype couldn't write to your library folder, so nothing was saved." }
    }

    static func url(_ kind: SyncKind, in folder: URL) -> URL { folder.appendingPathComponent("sync-started-\(kind.rawValue)") }

    /// Call under the library lock, before a change writes `file`. It does nothing when the file is there or sync has no
    /// memory. A marker that can't be written stops the save, since sync would later take what the new file lacks as deleted.
    public static func noteStart(of file: URL, kind: SyncKind) throws {
        let folder = file.deletingLastPathComponent()
        guard !FileManager.default.fileExists(atPath: file.path),
            FileManager.default.fileExists(atPath: folder.appendingPathComponent(SyncMemoryFile.fileName).path)
        else { return }
        let marker = url(kind, in: folder)
        // One left from before says the same, even where it can't be written over.
        let isThere = (try? FileManager.default.attributesOfItem(atPath: marker.path))?[.type] as? FileAttributeType == .typeRegular
        guard isThere || (try? Data().write(to: marker)) != nil else { throw Failed() }
        _ = SyncFile.flush(marker)
    }

    static func exists(_ kind: SyncKind, in folder: URL) -> Bool { FileManager.default.fileExists(atPath: url(kind, in: folder).path) }

    static func remove(_ kind: SyncKind, in folder: URL) throws {
        do { try FileManager.default.removeItem(at: url(kind, in: folder)) } catch let error as CocoaError where error.code == .fileNoSuchFile {}
    }
}

/// What the stores share.
public enum SyncFile {
    public static func read(_ url: URL, records: (Data) -> [String: SyncValue]?) -> SyncFileState {
        do {
            guard let records = records(try Data(contentsOf: url)) else { return .unreadable }
            return .records(records)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .missing
        } catch {
            return .unreadable
        }
    }

    /// The same value gives the same bytes on every Mac.
    public static func encode(_ value: some Encodable) -> SyncValue? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map(SyncValue.init)
    }

    /// Gets a file and its folder's entry for it onto the disk, so memory is never saved as having made a write, and a marker never
    /// goes, when a power cut could then take the write back.
    public static func flush(_ url: URL) -> Bool { synchronize(url) && synchronize(url.deletingLastPathComponent()) }

    private static func synchronize(_ url: URL) -> Bool {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        // Some volumes can't do the full flush.
        return fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0
    }

    /// Run before a library is flushed. False stands in for a flush that failed. For tests.
    @TaskLocal static var onLibraryFlush: (@Sendable (URL) -> Bool)?

    public static func flushLibrary(_ url: URL) -> Bool { onLibraryFlush?(url) != false && flush(url) }

    /// Gets a replaced file onto the disk and reads it back. The file has changed by now, so a failure isn't a refusal.
    public static func confirm(_ writes: [SyncWrite], at url: URL, state: () -> SyncFileState) throws -> Set<SyncID> {
        guard flushLibrary(url), case .records(let records) = state(),
            writes.allSatisfy({ records[$0.id.key] == $0.value })
        else { throw SyncStop.unconfirmed }
        return Set(writes.map(\.id))
    }
}
