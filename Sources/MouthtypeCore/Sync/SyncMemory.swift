import Foundation

/// What this Mac and iCloud last agreed on, delete markers included. An empty one is a Mac that has never synced.
///
/// Read a saved one with `decode`. A newer or damaged file comes back as such and never as an empty base, which would let
/// iCloud's values replace edits made here.
public struct SyncBase: Sendable, Equatable, Codable {
    public static let currentVersion = 1

    public var entries: [SyncID: SyncRecord]
    /// The kinds whose first sync has finished. Until then, a key that both sides added takes iCloud's value.
    public var syncedKinds: Set<SyncKind>

    public init(entries: [SyncID: SyncRecord] = [:], syncedKinds: Set<SyncKind> = []) {
        self.entries = entries
        self.syncedKinds = syncedKinds
    }

    public static func decode(_ data: Data) -> SyncStored<SyncBase> { SyncStored(data) }

    public func encoded() throws -> Data { try SyncCoding.encode(self) }

    private enum CodingKeys: String, CodingKey { case version, syncedKinds, entries }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try SyncCoding.check(container.decode(Int.self, forKey: .version), Self.currentVersion)
        syncedKinds = Set(try container.decode([SyncKind].self, forKey: .syncedKinds))
        entries = try SyncCoding.records(container.decode([SyncCoding.Row].self, forKey: .entries))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentVersion, forKey: .version)
        try container.encode(syncedKinds.sorted(), forKey: .syncedKinds)
        try container.encode(SyncCoding.rows(entries), forKey: .entries)
    }
}

/// A record that differs here from the base.
public struct SyncChange: Hashable, Sendable, Codable {
    /// Nil is a deletion.
    public var value: SyncValue?
    public var noticedAt: Date
    /// First seen before the kind's first sync finished. See `SyncRecord.predatesSync`.
    public var predatesSync: Bool

    public init(_ value: SyncValue?, noticedAt: Date, predatesSync: Bool = false) {
        self.value = value
        self.noticedAt = noticedAt
        self.predatesSync = predatesSync
    }
}

/// What has changed here since the base, and since when. Saved, so an edit keeps its time across a relaunch.
///
/// It also carries what a run was about to write and send, so the next run can tell how far one that stopped early got.
public struct SyncNoticed: Sendable, Equatable, Codable {
    public static let currentVersion = 1

    public var changes: [SyncID: SyncChange]
    /// Records being written here, as iCloud holds them.
    var writing: [SyncID: SyncRecord]
    /// Records being sent to iCloud.
    var sending: [SyncID: SyncRecord]

    public init(changes: [SyncID: SyncChange] = [:]) {
        self.changes = changes
        writing = [:]
        sending = [:]
    }

    /// Unlike the base, starting empty after `unreadable` only loses edit times and the note of an unfinished run.
    public static func decode(_ data: Data) -> SyncStored<SyncNoticed> { SyncStored(data) }

    public func encoded() throws -> Data { try SyncCoding.encode(self) }

    private enum CodingKeys: String, CodingKey { case version, changes, writing, sending }

    private struct Row: Codable {
        var id: SyncID
        var change: SyncChange
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try SyncCoding.check(container.decode(Int.self, forKey: .version), Self.currentVersion)
        changes = try SyncCoding.unique(container.decode([Row].self, forKey: .changes).map { ($0.id, $0.change) })
        writing = try SyncCoding.records(container.decode([SyncCoding.Row].self, forKey: .writing))
        sending = try SyncCoding.records(container.decode([SyncCoding.Row].self, forKey: .sending))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentVersion, forKey: .version)
        try container.encode(changes.sorted { $0.key < $1.key }.map { Row(id: $0.key, change: $0.value) }, forKey: .changes)
        try container.encode(SyncCoding.rows(writing), forKey: .writing)
        try container.encode(SyncCoding.rows(sending), forKey: .sending)
    }
}

/// A saved base or set of noticed changes, as read back.
public enum SyncStored<Value: Sendable>: Sendable {
    case usable(Value)
    /// Saved by a newer version. Leave the file alone and don't sync.
    case newerVersion(Int)
    case unreadable
}

extension SyncStored: Equatable where Value: Equatable {}

extension SyncStored where Value: Decodable {
    fileprivate init(_ data: Data) {
        do {
            self = .usable(try JSONDecoder().decode(Value.self, from: data))
        } catch let error as SyncCoding.NewerVersion {
            self = .newerVersion(error.version)
        } catch {
            self = .unreadable
        }
    }
}

/// The two things a Mac saves between runs.
public struct SyncMemory: Sendable, Equatable {
    public var base: SyncBase
    public var noticed: SyncNoticed

    public init(base: SyncBase = SyncBase(), noticed: SyncNoticed = SyncNoticed()) {
        self.base = base
        self.noticed = noticed
    }
}

private enum SyncCoding {
    struct NewerVersion: Error { var version: Int }
    struct Malformed: Error {}
    struct Row: Codable {
        var id: SyncID
        var record: SyncRecord
    }

    static func rows(_ records: [SyncID: SyncRecord]) -> [Row] { records.sorted { $0.key < $1.key }.map { Row(id: $0.key, record: $0.value) } }

    static func records(_ rows: [Row]) throws -> [SyncID: SyncRecord] { try unique(rows.map { ($0.id, $0.record) }) }

    static func check(_ version: Int, _ current: Int) throws {
        if version > current { throw NewerVersion(version: version) }
        if version != current { throw Malformed() }
    }

    static func unique<Value>(_ pairs: [(SyncID, Value)]) throws -> [SyncID: Value] {
        var result: [SyncID: Value] = [:]
        for (id, value) in pairs {
            guard result.updateValue(value, forKey: id) == nil else { throw Malformed() }
        }
        return result
    }

    static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(value)
    }
}
