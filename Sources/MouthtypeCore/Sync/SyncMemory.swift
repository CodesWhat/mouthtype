import Foundation

/// What this Mac's store is believed to hold under one ID.
public struct SyncEntry: Hashable, Sendable, Codable {
    public var record: SyncRecord
    /// iCloud is known to have had this version or a later one. A delete that isn't shared is still waiting.
    public var isShared: Bool
    /// The last thing iCloud is known to have had under this ID was a value, not a delete marker. The hold on mass deletes
    /// counts these.
    public var sharedLive: Bool

    public init(_ record: SyncRecord, isShared: Bool, sharedLive: Bool = false) {
        self.record = record
        self.isShared = isShared
        self.sharedLive = isShared ? record.value != nil : sharedLive
    }
}

/// A record about to be written here, and what the store held in its place. Kept so the next run can tell how far one that
/// stopped early got.
struct SyncIncoming: Hashable, Sendable, Codable {
    var entry: SyncEntry
    var replacing: SyncValue?
}

/// Everything a Mac saves between runs, in one file that has to be saved atomically.
///
/// Read a saved one with `decode`. A newer or damaged file comes back as such and never as an empty one. After `unreadable`,
/// or a lost file, start again with new memory and a new Mac ID: that's a first sync, which only adds.
public struct SyncMemory: Sendable, Equatable, Codable {
    public static let currentFormat = 1

    /// Names this Mac in the versions it makes. Never shared by two Macs.
    public private(set) var macID: String
    /// The last counter this Mac used in a version.
    var lastCounter: Int64 = 0
    /// Delete markers included.
    public var entries: [SyncID: SyncEntry] = [:]
    /// The kinds whose first sync has finished.
    public var joinedKinds: Set<SyncKind> = []
    var writing: [SyncID: SyncIncoming] = [:]
    /// What has a write, refused or unconfirmed, that would have replaced a value saved here.
    package var replacing: [SyncID] { (Array(writing) + Array(refused)).filter { $0.value.replacing != nil }.map(\.key) }
    /// What the stores are believed to have held: the entry under each ID, or where there's none, what a write that wasn't seen
    /// through would have replaced. A delete marker holds nothing.
    package var held: [SyncID: SyncValue] {
        var held = refused.merging(writing) { $1 }.compactMapValues(\.replacing)
        for (id, entry) in entries { held[id] = entry.record.value }
        return held
    }
    /// First entries a store refused to take. While it still holds `replacing`, iCloud wins the ID.
    var refused: [SyncID: SyncIncoming] = [:]

    public init(macID: String) { self.macID = macID }

    mutating func forget(_ kind: SyncKind) {
        entries = entries.filter { $0.key.kind != kind }
        writing = writing.filter { $0.key.kind != kind }
        refused = refused.filter { $0.key.kind != kind }
        joinedKinds.remove(kind)
    }

    /// For a Mac that's a copy of another, as Migration Assistant makes. It keeps everything it knows and makes its own
    /// versions from here on.
    public func copied(toMac macID: String) -> SyncMemory {
        var copy = self
        copy.macID = macID
        return copy
    }

    public static func decode(_ data: Data) -> SyncStored<SyncMemory> {
        do {
            return .usable(try JSONDecoder().decode(SyncMemory.self, from: data))
        } catch let newer as NewerFormat {
            return .newerVersion(newer.format)
        } catch {
            return .unreadable
        }
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(self)
    }

    private struct NewerFormat: Error { var format: Int }
    private struct Malformed: Error {}

    private enum CodingKeys: String, CodingKey { case format, macID, lastCounter, joinedKinds, entries, writing, refused }

    private struct Row<Value: Codable>: Codable {
        var id: SyncID
        var value: Value
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let format = try container.decode(Int.self, forKey: .format)
        if format > Self.currentFormat { throw NewerFormat(format: format) }
        if format != Self.currentFormat { throw Malformed() }
        macID = try container.decode(String.self, forKey: .macID)
        lastCounter = try container.decode(Int64.self, forKey: .lastCounter)
        joinedKinds = Set(try container.decode([SyncKind].self, forKey: .joinedKinds))
        entries = try Self.dictionary(container.decode([Row<SyncEntry>].self, forKey: .entries))
        writing = try Self.dictionary(container.decode([Row<SyncIncoming>].self, forKey: .writing))
        refused = try Self.dictionary(container.decode([Row<SyncIncoming>].self, forKey: .refused))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentFormat, forKey: .format)
        try container.encode(macID, forKey: .macID)
        try container.encode(lastCounter, forKey: .lastCounter)
        try container.encode(joinedKinds.sorted(), forKey: .joinedKinds)
        try container.encode(Self.rows(entries), forKey: .entries)
        try container.encode(Self.rows(writing), forKey: .writing)
        try container.encode(Self.rows(refused), forKey: .refused)
    }

    private static func rows<Value>(_ values: [SyncID: Value]) -> [Row<Value>] { values.sorted { $0.key < $1.key }.map { Row(id: $0.key, value: $0.value) } }

    private static func dictionary<Value>(_ rows: [Row<Value>]) throws -> [SyncID: Value] {
        var result: [SyncID: Value] = [:]
        for row in rows {
            guard result.updateValue(row.value, forKey: row.id) == nil else { throw Malformed() }
        }
        return result
    }
}

/// A saved memory, as read back.
public enum SyncStored<Value: Sendable>: Sendable {
    case usable(Value)
    /// Saved by a newer version. Leave the file alone and don't sync.
    case newerVersion(Int)
    case unreadable
}

extension SyncStored: Equatable where Value: Equatable {}
