import Foundation
import MouthtypeCore
import Observation

/// What Settings needs of `SyncOwner`.
@MainActor protocol SyncControlling: AnyObject {
    var status: SyncOwner.Status { get }
    var held: [SyncKind: SyncHold] { get }
    var isOn: Bool { get }
    var isSwitching: Bool { get }
    var isHeld: Bool { get }
    var chosen: Set<SyncKind> { get }
    var lastSynced: Date? { get }
    var hasCloudData: Bool { get }
    func turnOn() async
    func turnOff() async
    func deleteFromCloud() async throws
    func trigger()
    func approve(_ ids: [SyncID])
    func putBack(_ kind: SyncKind)
}

extension SyncOwner: SyncControlling {}

/// The words and actions of Settings > Mac, iCloud sync. Only a build with the iCloud entitlement has one.
@MainActor @Observable final class SyncSettings {
    enum Deletion: Equatable {
        case none, deleting, deleted
        case failed(String)
    }

    /// One held kind. With no `ids` it can't be read, so there's nothing to choose.
    struct Hold: Identifiable, Equatable {
        /// What the page calls it.
        let noun: String
        let kind: SyncKind
        var ids: [SyncID]?
        var id: String { ids == nil ? noun : kind.rawValue }

        var text: String {
            guard let ids else { return "Mouthtype can\u{2019}t read your \(noun), so they aren\u{2019}t syncing." }
            return "\(ids.count) \(noun) are gone from this Mac. Delete them from iCloud and your other Macs too?"
        }
    }

    static let detail =
        "Keeps your dictionary, phrases, transforms, Style rules and settings the same on your Macs. History and audio stay on this Mac."
    static let deleteTitle = "Delete Mouthtype\u{2019}s data from iCloud?"
    static let deleteMessage = "Sync turns off on all your Macs. Nothing on this Mac is deleted."
    static let deletedNote = "Deleted from iCloud."

    let owner: any SyncControlling
    private(set) var deletion = Deletion.none
    var isConfirmingDelete = false

    init(owner: any SyncControlling) { self.owner = owner }

    var isBusy: Bool { owner.isSwitching || deletion == .deleting }

    func setOn(_ isOn: Bool) {
        clearResult()
        Task { if isOn { await owner.turnOn() } else { await owner.turnOff() } }
    }

    var canSyncNow: Bool { !isBusy && !owner.isHeld && owner.status != .syncing && owner.status != .unavailable }

    /// The status row's line. `now` is what "ago" counts from.
    func statusText(at now: Date) -> String {
        switch owner.status {
        case .off, .waiting: "Waiting to sync"
        case .syncing: "Syncing\u{2026}"
        case .synced(let date): "Last synced \(Self.ago(date, at: now))"
        case .failed(let message), .stopped(let message): message
        case .unavailable: "iCloud sync isn\u{2019}t available on this Mac."
        }
    }

    /// Goes under a failure, which the status line holds by itself.
    func lastSyncedText(at now: Date) -> String? {
        switch owner.status {
        case .failed, .stopped: owner.lastSynced.map { "Last synced \(Self.ago($0, at: now))." }
        case .off, .waiting, .syncing, .synced, .unavailable: nil
        }
    }

    var isFailing: Bool {
        switch owner.status {
        case .failed, .stopped, .unavailable: true
        case .off, .waiting, .syncing, .synced: false
        }
    }

    /// Why sync turned itself off.
    var stoppedNote: String? {
        guard !owner.isOn else { return nil }
        switch owner.status {
        case .stopped(let message), .failed(let message): return message
        default: return nil
        }
    }

    var holds: [Hold] {
        let nouns: [(SyncKind, String)] = [
            (.spelling, "spellings"), (.phrase, "phrases"), (.transform, "transforms"), (.appRule, "app rules"),
            (.siteRule, "website rules"), (.contextMember, "listed apps and websites"), (.contextStyle, "tones and cleanup levels"),
            (.setting, "settings"),
        ]
        var holds: [Hold] = []
        for (kind, noun) in nouns {
            switch owner.held[kind] {
            case .manyDeletes(let ids): holds.append(Hold(noun: noun, kind: kind, ids: ids))
            case .unreadable:
                // The Style kinds are one document, so they're said once.
                let word = StyleSync.kinds.contains(kind) ? "Style rules" : noun
                if !holds.contains(where: { $0.noun == word }) { holds.append(Hold(noun: word, kind: kind)) }
            case nil: break
            }
        }
        return holds
    }

    var showsDelete: Bool { owner.isOn || deletion == .deleting || deletionFailure != nil || owner.hasCloudData }

    var deletionFailure: String? {
        if case .failed(let message) = deletion { message } else { nil }
    }

    /// Why a delete failed and what's known about the data. A sync's own words would promise another try, and a delete gets none.
    static func deletionMessage(_ error: any Error) -> String {
        let why =
            switch error as? CloudError {
            case .offline: "Mouthtype couldn't reach iCloud."
            case .busy: "iCloud is busy. Try again in a few minutes."
            case .conflict: "Something changed in iCloud during the delete."
            case .encryptionReset: "Your encrypted iCloud data was reset."
            case .accountChanged: "This Mac is signed in to a different iCloud account, so nothing was deleted."
            default: error.localizedDescription
            }
        switch error as? CloudError {
        // The request, or a file after it, can fail once iCloud has already deleted.
        case .offline, .conflict, .encryptionReset, .other, nil: return "\(why) Your data may still be in iCloud. Try again to be sure."
        default: return "\(why) Your data is still in iCloud."
        }
    }

    func delete() {
        guard deletion != .deleting else { return }
        deletion = .deleting
        Task {
            do {
                try await owner.deleteFromCloud()
                deletion = .deleted
            } catch {
                deletion = .failed(Self.deletionMessage(error))
            }
        }
    }

    /// What the last delete said goes when the section does.
    func clearResult() {
        if deletion != .deleting { deletion = .none }
    }

    static func ago(_ date: Date, at now: Date) -> String {
        guard now.timeIntervalSince(date) >= 60 else { return "just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: now)
    }
}
