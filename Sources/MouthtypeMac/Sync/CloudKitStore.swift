import CloudKit
import Foundation
import MouthtypeCore
import Security

/// `CloudStore` over the user's private iCloud database. It only carries records back and forth and names the failures;
/// what they mean is `CloudTransport`'s to say.
struct CloudKitStore: CloudStore {
    static let containerID = "iCloud.com.codeswhat.mouthtype"
    static let zoneID = CKRecordZone.ID(zoneName: "Mouthtype", ownerName: CKCurrentUserDefaultName)
    static let recordType = "Entry"
    private static let formatField = "format"
    private static let payloadField = "payload"

    private let container: CKContainer

    private var database: CKDatabase { container.privateCloudDatabase }

    /// Whether this build has the iCloud entitlement. Makes no container.
    static var isEntitled: Bool {
        guard let task = SecTaskCreateFromSelf(nil),
            let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil)
        else { return false }
        return (value as? [String])?.contains(containerID) == true
    }

    /// Nil in a build without the iCloud entitlement, where making the container would crash the app.
    static func make() -> CloudKitStore? {
        isEntitled ? CloudKitStore(container: CKContainer(identifier: containerID)) : nil
    }

    func account() async throws -> String {
        try await mapped {
            switch try await container.accountStatus() {
            case .available: return try await container.userRecordID().recordName
            case .noAccount, .restricted: throw CloudError.noAccount
            case .temporarilyUnavailable: throw CloudError.busy(retryAfter: nil)
            default: throw CloudError.offline
            }
        }
    }

    func makeZone() async throws {
        _ = try await mapped { try await database.save(CKRecordZone(zoneID: Self.zoneID)) }
    }

    func deleteZone(of account: String) async throws {
        let zone = CKRecordZone.ID(zoneName: Self.zoneID.zoneName, ownerName: account)
        _ = try await mapped { try await database.deleteRecordZone(withID: zone) }
    }

    func changes(since token: Data?) async throws -> CloudPage {
        // A token that won't open is as good as expired: read everything again.
        var since: CKServerChangeToken?
        if let token {
            since = try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: token)
            if since == nil { throw CloudError.expiredToken }
        }
        return try await mapped {
            let result = try await database.recordZoneChanges(inZoneWith: Self.zoneID, since: since)
            let changed = try Self.items(result.modificationResultsByID.values.map { $0.map(\.record) })
            return CloudPage(
                changed: changed, removed: result.deletions.map(\.recordID.recordName),
                token: try NSKeyedArchiver.archivedData(withRootObject: result.changeToken, requiringSecureCoding: true),
                moreComing: result.moreComing)
        }
    }

    func save(_ items: [CloudItem]) async throws -> [CloudItem] {
        let records = try items.map(Self.record)
        return try await mapped {
            let results = try await database.modifyRecords(
                saving: records, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true
            ).saveResults
            let failures = results.values.compactMap { result -> (any Error)? in
                if case .failure(let error) = result { error } else { nil }
            }
            if !failures.isEmpty { throw Self.cause(of: failures) }
            return try records.map { record in
                guard case .success(let saved) = results[record.recordID] else { throw CloudError.other("iCloud didn't say what it saved.") }
                return try Self.item(saved)
            }
        }
    }

    /// The record to save for an item: the one its tag was taken from, or a new one.
    static func record(_ item: CloudItem) throws -> CKRecord {
        let record: CKRecord
        if let tag = item.tag {
            let coder = try NSKeyedUnarchiver(forReadingFrom: tag)
            coder.requiresSecureCoding = true
            defer { coder.finishDecoding() }
            guard let held = CKRecord(coder: coder), held.recordID.recordName == item.name else { throw CloudError.unreadable }
            record = held
        } else {
            record = CKRecord(recordType: recordType, recordID: CKRecord.ID(recordName: item.name, zoneID: zoneID))
        }
        record[formatField] = item.format
        record.encryptedValues[payloadField] = item.payload
        return record
    }

    /// Every record of a page, or none: the first one that failed is thrown as it is.
    static func items(_ results: [Result<CKRecord, any Error>]) throws -> [CloudItem] { try results.map { try item($0.get()) } }

    static func item(_ record: CKRecord) throws -> CloudItem {
        guard record.recordType == recordType, let format = record[formatField] as? Int64 else { throw CloudError.unreadable }
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        // No payload is left for the transport to refuse, since a newer format may keep its own elsewhere.
        return CloudItem(
            name: record.recordID.recordName, format: format, payload: record.encryptedValues[payloadField] as? Data ?? Data(),
            tag: coder.encodedData)
    }

    /// What a failure is thrown as. A cancelled operation stays a cancel, and everything else is named.
    static func failure(for error: any Error) -> any Error {
        var cause = error
        if let causes = (error as? CKError)?.partialErrorsByItemID, !causes.isEmpty { cause = Self.cause(of: Array(causes.values)) }
        if cause is CancellationError || (cause as? CKError)?.code == .operationCancelled { return CancellationError() }
        return Self.error(for: error)
    }

    static func error(for error: any Error) -> CloudError {
        if let error = error as? CloudError { return error }
        guard let error = error as? CKError else { return .other(error.localizedDescription) }
        switch error.code {
        case .partialFailure:
            let causes = error.partialErrorsByItemID.map { Array($0.values) } ?? []
            return causes.isEmpty ? .other(error.localizedDescription) : Self.error(for: cause(of: causes))
        case .networkUnavailable, .networkFailure, .serverResponseLost: return .offline
        case .serviceUnavailable, .requestRateLimited, .zoneBusy, .accountTemporarilyUnavailable:
            return .busy(retryAfter: error.retryAfterSeconds)
        case .notAuthenticated, .managedAccountRestricted: return .noAccount
        case .quotaExceeded: return .full
        case .zoneNotFound:
            let isReset = (error.userInfo[CKErrorUserDidResetEncryptedDataKey] as? NSNumber)?.boolValue == true
            return isReset ? .encryptionReset : .zoneMissing
        case .userDeletedZone: return .zoneDeletedByUser
        case .changeTokenExpired: return .expiredToken
        case .limitExceeded: return .tooManyAtOnce
        // Unknown is a record that was there when read and isn't now.
        case .serverRecordChanged, .unknownItem: return .conflict
        case .missingEntitlement, .badContainer: return .unavailable
        default: return .other(error.localizedDescription)
        }
    }

    /// In an atomic request the items that did nothing wrong fail too, so what's wrong is whatever else there is.
    private static func cause(of errors: [any Error]) -> any Error {
        errors.first { ($0 as? CKError)?.code != .batchRequestFailed } ?? errors[0]
    }

    private nonisolated(nonsending) func mapped<T>(_ body: nonisolated(nonsending) () async throws -> T) async throws -> T {
        do { return try await body() } catch { throw Self.failure(for: error) }
    }
}
