import CloudKit
import Foundation
import Testing
@testable import MouthtypeCore
@testable import MouthtypeMac

/// What can be checked without iCloud. Nothing here may make a `CKContainer`, which traps without the entitlement.
@Suite struct CloudKitStoreTests {
    private func error(_ code: CKError.Code, _ info: [String: Any] = [:]) -> CKError {
        CKError(_nsError: NSError(domain: CKErrorDomain, code: code.rawValue, userInfo: info))
    }

    private func partial(_ errors: [CKError]) -> CKError {
        let byID = Dictionary(uniqueKeysWithValues: errors.enumerated().map { (CKRecord.ID(recordName: "\($0.offset)"), $0.element as any Error) })
        return error(.partialFailure, [CKPartialErrorsByItemIDKey: byID])
    }

    @Test func theTestProcessHasNoICloud() {
        #expect(CloudKitStore.make() == nil)
    }

    @Test(arguments: [
        (CKError.Code.networkUnavailable, CloudError.offline), (.networkFailure, .offline), (.serverResponseLost, .offline),
        (.serviceUnavailable, .busy(retryAfter: nil)), (.requestRateLimited, .busy(retryAfter: nil)), (.zoneBusy, .busy(retryAfter: nil)),
        (.accountTemporarilyUnavailable, .busy(retryAfter: nil)), (.notAuthenticated, .noAccount), (.managedAccountRestricted, .noAccount),
        (.quotaExceeded, .full), (.zoneNotFound, .zoneMissing), (.userDeletedZone, .zoneDeletedByUser),
        (.changeTokenExpired, .expiredToken), (.limitExceeded, .tooManyAtOnce), (.serverRecordChanged, .conflict),
        (.unknownItem, .conflict), (.missingEntitlement, .unavailable), (.badContainer, .unavailable),
    ])
    func errorsAreNamed(code: CKError.Code, expected: CloudError) {
        #expect(CloudKitStore.error(for: error(code)) == expected)
    }

    @Test func theRestKeepTheirMessage() {
        guard case .other = CloudKitStore.error(for: error(.internalError)) else { Issue.record("internal"); return }
        guard case .other = CloudKitStore.error(for: CocoaError(.fileNoSuchFile)) else { Issue.record("cocoa"); return }
        #expect(CloudKitStore.error(for: CloudError.unreadable) == .unreadable)
    }

    @Test func busyKeepsHowLongToWait() {
        #expect(CloudKitStore.error(for: error(.requestRateLimited, [CKErrorRetryAfterKey: 7.5])) == .busy(retryAfter: 7.5))
    }

    @Test func aResetOfEncryptedDataIsNotAMissingZone() {
        #expect(CloudKitStore.error(for: error(.zoneNotFound, [CKErrorUserDidResetEncryptedDataKey: true])) == .encryptionReset)
        #expect(CloudKitStore.error(for: error(.zoneNotFound, [CKErrorUserDidResetEncryptedDataKey: false])) == .zoneMissing)
    }

    @Test func theCauseIsFoundInsideAPartialFailure() {
        let failed = error(.batchRequestFailed)
        // Dictionary order isn't fixed, so there are enough of the others for the first one to be one of them.
        let errors = Array(repeating: failed, count: 20) + [error(.serverRecordChanged)]
        #expect(CloudKitStore.error(for: partial(errors)) == .conflict)
        #expect(CloudKitStore.error(for: partial([failed, error(.zoneNotFound)])) == .zoneMissing)
        guard case .other = CloudKitStore.error(for: partial([failed])) else { Issue.record("batch alone"); return }
        guard case .other = CloudKitStore.error(for: partial([])) else { Issue.record("empty"); return }
    }

    @Test func aCancelledOperationStaysACancel() {
        #expect(CloudKitStore.failure(for: error(.operationCancelled)) is CancellationError)
        #expect(CloudKitStore.failure(for: partial([error(.batchRequestFailed), error(.operationCancelled)])) is CancellationError)
        #expect(CloudKitStore.failure(for: CancellationError()) is CancellationError)
        #expect(CloudKitStore.failure(for: error(.networkFailure)) as? CloudError == .offline)
        #expect(CloudKitStore.failure(for: partial([error(.batchRequestFailed), error(.serverRecordChanged)])) as? CloudError == .conflict)
    }

    @Test func oneFailedRecordRefusesThePage() throws {
        let good = try CloudKitStore.record(CloudItem(name: "abc", format: 1, payload: Data()))
        #expect(try CloudKitStore.items([.success(good)]).map(\.name) == ["abc"])
        // It stays what it was, so that a cancelled one is still a cancel.
        #expect(throws: CKError.self) { try CloudKitStore.items([.success(good), .failure(error(.operationCancelled))]) }
    }

    @Test func anItemBecomesARecordAndBack() throws {
        let item = CloudItem(name: "abc", format: 1, payload: Data("secret".utf8))
        let record = try CloudKitStore.record(item)
        #expect(record.recordType == "Entry")
        #expect(record.recordID.zoneID.zoneName == "Mouthtype")
        #expect(record["format"] as? Int64 == 1)
        #expect(record.encryptedValues["payload"] as? Data == item.payload)
        // The payload is only ever in the encrypted values.
        #expect(!record.allKeys().contains("payload") || record["payload"] == nil)
        let back = try CloudKitStore.item(record)
        #expect((back.name, back.format, back.payload) == ("abc", 1, item.payload))
        // The system fields open as the same record, which is what a later save starts from.
        var changed = back
        changed.payload = Data("new".utf8)
        let again = try CloudKitStore.record(changed)
        #expect(again.recordID == record.recordID)
        #expect(again.recordType == record.recordType)
        #expect(again.encryptedValues["payload"] as? Data == changed.payload)
    }

    @Test func aTagThatIsNotThisRecordsIsRefused() throws {
        let tag = try CloudKitStore.item(CloudKitStore.record(CloudItem(name: "abc", format: 1, payload: Data()))).tag
        #expect(throws: CloudError.unreadable) { try CloudKitStore.record(CloudItem(name: "other", format: 1, payload: Data(), tag: tag)) }
        #expect(throws: (any Error).self) { try CloudKitStore.record(CloudItem(name: "abc", format: 1, payload: Data(), tag: Data([1, 2]))) }
    }

    @Test func aRecordThatIsNotOursIsUnreadable() throws {
        let id = CKRecord.ID(recordName: "abc", zoneID: CloudKitStore.zoneID)
        let other = CKRecord(recordType: "Other", recordID: id)
        other["format"] = Int64(1)
        #expect(throws: CloudError.unreadable) { try CloudKitStore.item(other) }
        #expect(throws: CloudError.unreadable) { try CloudKitStore.item(CKRecord(recordType: "Entry", recordID: id)) }
        // A format with no payload still comes through, to be refused as newer where it is.
        let newer = CKRecord(recordType: "Entry", recordID: id)
        newer["format"] = Int64(2)
        #expect(try CloudKitStore.item(newer).format == 2)
    }
}
