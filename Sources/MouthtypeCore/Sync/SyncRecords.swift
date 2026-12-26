import Foundation

/// What a record is. A string rather than an enum, so a kind added by a newer version survives a trip through an older one.
public struct SyncKind: RawRepresentable, Hashable, Sendable, Codable, Comparable {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }

    public static let spelling = SyncKind(rawValue: "spelling")
    public static let phrase = SyncKind(rawValue: "phrase")
    public static let transform = SyncKind(rawValue: "transform")
    public static let appRule = SyncKind(rawValue: "appRule")
    public static let siteRule = SyncKind(rawValue: "siteRule")
    public static let contextStyle = SyncKind(rawValue: "contextStyle")
    public static let contextMember = SyncKind(rawValue: "contextMember")
    public static let setting = SyncKind(rawValue: "setting")

    public static func < (lhs: SyncKind, rhs: SyncKind) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// One record's name, the same on every Mac.
public struct SyncID: Hashable, Sendable, Codable, Comparable {
    public var kind: SyncKind
    public var key: String

    public init(_ kind: SyncKind, _ key: String) {
        self.kind = kind
        self.key = key
    }

    public static func < (lhs: SyncID, rhs: SyncID) -> Bool { (lhs.kind, lhs.key) < (rhs.kind, rhs.key) }
}

/// A record's content. Opaque here and compared byte for byte, so whoever makes one has to encode equal content the same way
/// every time, on every Mac and every version (sorted keys, unknown fields kept). Otherwise a record nobody touched looks edited.
public struct SyncValue: Hashable, Sendable, Codable {
    public var bytes: Data

    public init(_ bytes: Data) { self.bytes = bytes }
}

/// Which edits are in a record: for each Mac that made one, the highest of its counters. Order comes from these, never from a
/// clock, and the same version always means the same content.
public struct SyncVersion: Hashable, Sendable, Codable {
    public var counters: [String: Int64]

    public init(_ counters: [String: Int64] = [:]) { self.counters = counters }

    /// Whether this has everything `other` has. Two versions where neither covers the other are concurrent.
    public func covers(_ other: SyncVersion) -> Bool { other.counters.allSatisfy { mac, counter in counters[mac].map { $0 >= counter } == true } }

    func joined(with other: SyncVersion) -> SyncVersion { SyncVersion(counters.merging(other.counters, uniquingKeysWith: max)) }
}

/// A record as iCloud and a Mac's memory hold it. A deleted one stays, as a marker with no value.
public struct SyncRecord: Hashable, Sendable, Codable {
    /// The `editedAt` of an entry that was on its Mac before the first sync. Its age isn't known, so any real edit beats it.
    public static let distantPast = Int64.min

    /// Nil marks a delete.
    public var value: SyncValue?
    /// Milliseconds since 1970, when the Mac that made this version first noticed the change. It only settles concurrent edits.
    public var editedAt: Int64
    /// The counter of the change that made `value`, which settling a conflict keeps. Two Macs' edits that made the same value
    /// are both in it.
    public var edit: SyncVersion
    public var version: SyncVersion

    public init(_ value: SyncValue?, editedAt: Int64, edit: SyncVersion, version: SyncVersion) {
        self.value = value
        self.editedAt = editedAt
        self.edit = edit
        self.version = version
    }
}

/// What this Mac holds of one kind. `unreadable` is never the same thing as no records.
public enum SyncKindState: Sendable, Equatable {
    case records([String: SyncValue])
    case unreadable
}

/// What this Mac holds, by kind. List every kind this version knows, an empty one as `.records([:])`. A kind that isn't listed
/// counts as unknown: it's never remembered, written, sent or deleted.
public typealias SyncLocalState = [SyncKind: SyncKindState]
