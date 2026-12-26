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

/// A record as iCloud holds it. A deleted one stays, as a marker with no value.
public struct SyncRecord: Hashable, Sendable, Codable {
    /// Nil marks a delete.
    public var value: SyncValue?
    /// When the Mac that sent it first noticed the edit or the delete. With the value it names this version, so the transport
    /// has to hand it back unchanged.
    public var editedAt: Date
    /// The `editedAt` of the versions this one replaced, at most `historyLimit` of them, earliest first. It tells a version
    /// made from another apart from one made without seeing it, whatever the Macs' clocks say.
    public var history: [Date]
    /// It was on its Mac before that Mac first synced the kind, so `editedAt` doesn't say how old it is.
    public var predatesSync: Bool

    public static let historyLimit = 32

    public init(_ value: SyncValue?, editedAt: Date, history: [Date] = [], predatesSync: Bool = false) {
        self.value = value
        self.editedAt = editedAt
        self.history = history
        self.predatesSync = predatesSync
    }
}

/// What this Mac holds of one kind. `unreadable` is never the same thing as no records.
public enum SyncKindState: Sendable, Equatable {
    case records([String: SyncValue])
    case unreadable
}

/// What this Mac holds, by kind. List every kind this version knows, an empty one as `.records([:])`. A kind that isn't listed
/// counts as unknown: it's never written, sent or deleted.
public typealias SyncLocalState = [SyncKind: SyncKindState]
