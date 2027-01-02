import Foundation

/// One record as iCloud keeps it, in plain types so Core never has to know CloudKit.
public struct CloudItem: Sendable, Equatable {
    public var name: String
    /// The only thing about an item that isn't encrypted, so it says nothing about what's inside.
    public var format: Int64
    public var payload: Data
    /// The record's encoded system fields, which a save must still match. Nil is a new record that must not exist yet.
    public var tag: Data?

    public init(name: String, format: Int64, payload: Data, tag: Data? = nil) {
        self.name = name
        self.format = format
        self.payload = payload
        self.tag = tag
    }
}

/// One page of what has changed in the zone.
public struct CloudPage: Sendable, Equatable {
    public var changed: [CloudItem]
    public var removed: [String]
    /// Where to read from next.
    public var token: Data
    public var moreComing: Bool

    public init(changed: [CloudItem], removed: [String], token: Data, moreComing: Bool) {
        self.changed = changed
        self.removed = removed
        self.token = token
        self.moreComing = moreComing
    }
}

/// What the transport needs from iCloud. Failures are thrown as `CloudError`.
public protocol CloudStore: Sendable {
    /// An ID for the signed-in iCloud account.
    func account() async throws -> String
    func makeZone() async throws
    /// `account` is what `account()` returned. It never deletes another account's zone, whoever is signed in by then.
    func deleteZone(of account: String) async throws
    /// Everything since `token`, or everything there is when it's nil. It throws rather than leave out an item it couldn't read.
    func changes(since token: Data?) async throws -> CloudPage
    /// One atomic request: every item goes in or none does. Returns them with their new tags.
    func save(_ items: [CloudItem]) async throws -> [CloudItem]
}

/// Why iCloud didn't do what was asked.
public enum CloudError: Error, Equatable, LocalizedError {
    case noAccount
    case accountChanged
    case offline
    case busy(retryAfter: Double?)
    /// The user's iCloud storage.
    case full
    case zoneMissing
    case zoneDeletedByUser
    case encryptionReset
    case expiredToken
    case tooManyAtOnce
    case conflict
    case newerFormat
    case unreadable
    case deletedElsewhere
    /// This build has no iCloud.
    case unavailable
    case other(String)

    public var errorDescription: String? {
        switch self {
        case .noAccount: "Sign in to iCloud on this Mac to sync."
        case .accountChanged: "This Mac is signed in to a different iCloud account. Turn sync off and on again to use this one."
        case .offline: "Mouthtype couldn't reach iCloud, so it will try again later."
        case .busy: "iCloud is busy, so Mouthtype will try again later."
        case .full: "Your iCloud storage is full, so Mouthtype couldn't save its changes there."
        case .zoneMissing: "Mouthtype couldn't find its data in iCloud."
        case .zoneDeletedByUser: "Mouthtype's data was deleted in iCloud settings."
        case .encryptionReset: "Your encrypted iCloud data was reset, so Mouthtype has to send its data again."
        case .expiredToken: "Mouthtype has to read everything in iCloud again."
        case .tooManyAtOnce: "There was too much to send to iCloud at once."
        case .conflict: "Something changed in iCloud during the sync, so Mouthtype will look again next time."
        case .newerFormat: "Your iCloud data is from a newer version of Mouthtype. Update Mouthtype to sync again."
        case .unreadable: "Mouthtype couldn't read its sync data, so it changed nothing on this Mac."
        case .deletedElsewhere: "Mouthtype's data was deleted from iCloud, so this Mac didn't send its copy back."
        case .unavailable: "This build of Mouthtype doesn't have iCloud sync."
        case .other(let message): "iCloud couldn't sync. \(message)"
        }
    }
}
