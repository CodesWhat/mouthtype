import Foundation

/// A change to make here.
public struct SyncWrite: Sendable, Equatable {
    public var id: SyncID
    /// Nil deletes the record.
    public var value: SyncValue?
    /// What this Mac held when the merge read it.
    public var expected: SyncValue?
}

/// A record to save in iCloud. It may only go through while iCloud still holds `expected`. Nothing is ever removed: a delete
/// is a record with no value.
public struct SyncSend: Sendable, Equatable {
    public var id: SyncID
    public var record: SyncRecord
    /// What iCloud held when the merge read it. Nil is no record, so the save may only create one.
    public var expected: SyncRecord?
}

/// Why a kind was left alone.
public enum SyncHold: Sendable, Equatable {
    /// It would delete `SyncMerge.holdThreshold` records or more, at least half of those in the base. The user can confirm that.
    case manyDeletes
    /// It can't be read, so there's nothing to confirm.
    case unreadable
}

/// What one merge decided. Carry it out in this order and stop at the first thing that fails:
///
/// 1. Save `beforeWriting`.
/// 2. Take the lock the local stores share, read them again and check `stillApplies(to:)`. If it's false, drop the plan and
///    start over. Otherwise make `writes` on top of what was just read, still under the lock.
/// 3. Save `afterWriting`.
/// 4. Make `sends`, each only while iCloud still holds its `expected`.
/// 5. Save `afterSending`.
///
/// A save is the base first, then the noticed changes. Stopping, crashing or losing a reply between any two of these is safe:
/// start over from what was saved. Run one plan at a time, and don't save the result of `notice` while one is under way, since
/// these saves would replace it. Notice again when it ends.
///
/// One case is left that no order of saves can close. If the app stops between a write and step 3, and the record is deleted
/// or put back by hand before the next run, it looks the same as a write that never happened, so iCloud's version is written
/// again.
public struct SyncPlan: Sendable, Equatable {
    public var writes: [SyncWrite]
    public var sends: [SyncSend]
    public var held: [SyncKind: SyncHold]
    public var beforeWriting: SyncMemory
    public var afterWriting: SyncMemory
    /// Holds the next base.
    public var afterSending: SyncMemory
    /// The keys each kind with writes held when the merge read it.
    var present: [SyncKind: Set<String>]

    /// False if a record the plan would overwrite or delete has changed since the merge read it, or a kind it writes to has
    /// lost a record. Writing into a kind that's just lost records would raise what its deletes are measured against.
    public func stillApplies(to local: SyncLocalState) -> Bool {
        writes.allSatisfy { write in
            guard case .records(let records) = local[write.id.kind] else { return false }
            return records[write.id.key] == write.expected
        }
            && present.allSatisfy { kind, keys in
                guard case .records(let records) = local[kind] else { return false }
                return keys.allSatisfy { records[$0] != nil }
            }
    }
}

/// The rules for keeping one person's Macs the same through iCloud. Nothing here reads a clock, a file or iCloud.
///
/// Changes are found by comparing with the base, which has two consequences. A record changed and then changed back before a
/// run is unchanged, so the other side's edit is taken even if it's older than the change back. A file restored from a backup
/// is a set of new edits.
public enum SyncMerge {
    /// Fewer deletes than this in one kind are never held.
    public static let holdThreshold = 10

    /// The changes this Mac holds now. A change keeps its time while its value stays the same, and drops out once the record
    /// matches the base again. A kind that's unreadable or unknown keeps what was noticed before. A time later than `now` is
    /// brought back to `now`.
    public static func notice(base: SyncBase, local: SyncLocalState, earlier: SyncNoticed, now: Date) -> SyncNoticed {
        var noticed = earlier
        for (kind, state) in local {
            guard case .records(let records) = state else { continue }
            noticed.changes = noticed.changes.filter { $0.key.kind != kind }
            var keys = Set(records.keys)
            for id in base.entries.keys where id.kind == kind { keys.insert(id.key) }
            for key in keys {
                let id = SyncID(kind, key)
                let value = records[key]
                if value == base.entries[id]?.value { continue }
                // Our own write, made by a run that stopped before saving the base.
                if let written = earlier.writing[id], written.value == value { continue }
                let same = earlier.changes[id].flatMap { $0.value == value ? $0 : nil }
                noticed.changes[id] = SyncChange(
                    value, noticedAt: same.map { min($0.noticedAt, now) } ?? now,
                    predatesSync: same?.predatesSync == true || !base.syncedKinds.contains(kind))
            }
        }
        return noticed
    }

    /// Decides what to write here and what to send.
    ///
    /// `remote` is every record iCloud has, markers included. A change on one side is taken, and the same change on both is
    /// agreement. An edit beats a delete. Two different edits go to the newer one, where a time later than `now` counts as
    /// `now` and a tie goes to the value whose bytes sort last. A version in iCloud that was made from the one here replaces
    /// it, delete or not.
    ///
    /// What was here before a kind's first sync finished has no known age. It's added, even over a marker, but where iCloud has
    /// the key, iCloud wins. On the other Macs it likewise gives way to whatever they've agreed or edited.
    ///
    /// Only a marker deletes. A record that's in the base and missing from iCloud, or there in a version the base's one
    /// replaced, means iCloud was reset: nothing here changes and this Mac sends its copy again, a delete as a marker. A version
    /// there that neither came from the base's nor led to it is weighed against it like two edits. A partial fetch therefore
    /// deletes nothing, though the sends for what it left out are refused.
    ///
    /// A held kind is left completely alone: nothing written, sent or agreed. What the other Macs do to it waits in iCloud.
    /// The hold ends once the user confirms the kind or enough records are back. `confirmedDeletes` lets a kind's deletes
    /// through; keep passing it until a plan finishes. Markers that arrive are applied however many there are.
    public static func merge(
        base: SyncBase, local: SyncLocalState, noticed: SyncNoticed, remote: [SyncID: SyncRecord], now: Date, confirmedDeletes: Set<SyncKind> = []
    ) -> SyncPlan {
        // What an earlier run got done without saving it: a send that iCloud shows or has since built on, or a write that's here.
        var known = base
        for (id, record) in noticed.sending where remote[id]?.follows(record) == true { known.entries[id] = record }
        for (id, record) in noticed.writing {
            if case .records(let records) = local[id.kind], records[id.key] == record.value { known.entries[id] = record }
        }
        var changes = notice(base: known, local: local, earlier: noticed, now: now).changes

        var held: [SyncKind: SyncHold] = [:]
        var writes: [SyncWrite] = []
        var sends: [SyncSend] = []
        var present: [SyncKind: Set<String>] = [:]
        var agreed = known
        for (kind, state) in local.sorted(by: { $0.key < $1.key }) {
            guard case .records(let records) = state else {
                held[kind] = .unreadable
                continue
            }
            let baseIDs = known.entries.keys.filter { $0.kind == kind }
            var ids = Set(baseIDs)
            ids.formUnion(remote.keys.filter { $0.kind == kind })
            ids.formUnion(records.keys.map { SyncID(kind, $0) })

            var same: [SyncID: SyncRecord] = [:]
            var incoming: [SyncWrite] = []
            var outgoing: [SyncSend] = []
            for id in ids.sorted() {
                let mine = records[id.key]
                let theirs = remote[id]
                let last = known.entries[id]
                // Nothing there, or a version from before the agreed one. Either way iCloud has lost what was agreed.
                let isBehind = theirs.map { last?.history.contains($0.editedAt) == true } ?? true
                if !isBehind, let theirs, mine == theirs.value {
                    same[id] = theirs
                } else if !isBehind, let theirs, takesRemote(theirs, over: mine, change: changes[id], last: last, now: now) {
                    incoming.append(SyncWrite(id: id, value: theirs.value, expected: mine))
                } else if let time = changes[id]?.noticedAt ?? last?.editedAt {
                    var record = SyncRecord(mine, editedAt: time, replacing: [last, theirs])
                    record.predatesSync = changes[id].map { last == nil && $0.predatesSync } ?? (last?.predatesSync == true)
                    outgoing.append(SyncSend(id: id, record: record, expected: theirs))
                }
            }

            // A marker sent again after a reset isn't a new delete.
            let deletes = outgoing.count { $0.record.value == nil && known.entries[$0.id]?.value != nil }
            let had = baseIDs.count { known.entries[$0]?.value != nil }
            if deletes >= holdThreshold, deletes * 2 >= had, !confirmedDeletes.contains(kind) {
                held[kind] = .manyDeletes
                continue
            }
            for (id, record) in same {
                agreed.entries[id] = record
                changes[id] = nil
            }
            if !incoming.isEmpty { present[kind] = Set(records.keys) }
            writes += incoming
            sends += outgoing
        }

        // A write to a kind left alone this time stays noted until the kind is merged again.
        let unchecked = noticed.writing.filter { local[$0.key.kind] == nil || held[$0.key.kind] != nil }
        var beforeWriting = SyncMemory(base: agreed, noticed: SyncNoticed(changes: changes))
        beforeWriting.noticed.writing = unchecked
        for write in writes { beforeWriting.noticed.writing[write.id] = remote[write.id] }
        for send in sends { beforeWriting.noticed.sending[send.id] = send.record }

        var afterWriting = beforeWriting
        afterWriting.noticed.writing = unchecked
        for write in writes {
            afterWriting.base.entries[write.id] = remote[write.id]
            afterWriting.noticed.changes[write.id] = nil
        }
        afterWriting.base.syncedKinds.formUnion(local.keys.filter { held[$0] == nil })

        var afterSending = afterWriting
        afterSending.noticed.sending = [:]
        for send in sends {
            afterSending.base.entries[send.id] = send.record
            afterSending.noticed.changes[send.id] = nil
        }

        return SyncPlan(
            writes: writes, sends: sends, held: held, beforeWriting: beforeWriting, afterWriting: afterWriting, afterSending: afterSending, present: present)
    }

    /// Whether iCloud's version wins over a record that differs here. `change` is nil when nothing changed here.
    private static func takesRemote(_ theirs: SyncRecord, over mine: SyncValue?, change: SyncChange?, last: SyncRecord?, now: Date) -> Bool {
        if let change {
            if let last, theirs.isSameEdit(as: last) { return false }
            // iCloud's version was made from the one here, so this one got there and was replaced, whether or not the note of
            // sending it survived.
            if theirs.history.contains(change.noticedAt) { return true }
        } else if last.map(theirs.follows) ?? true {
            return true
        }
        // Two edits made without seeing each other, or histories that split when iCloud was reset. An edit beats a delete.
        guard let mine else { return true }
        guard let value = theirs.value else { return false }
        // First sync: iCloud wins a key both have.
        if last == nil, change?.predatesSync == true { return true }
        // Theirs was never an edit, so what's been agreed or edited here wins.
        if theirs.predatesSync { return false }
        guard let myTime = change?.noticedAt ?? last?.editedAt else { return true }
        let theirTime = min(theirs.editedAt, now)
        if theirTime != min(myTime, now) { return theirTime > min(myTime, now) }
        return mine.bytes.lexicographicallyPrecedes(value.bytes)
    }
}

extension SyncRecord {
    /// The version that comes after `older`.
    fileprivate init(_ value: SyncValue?, editedAt: Date, replacing older: [SyncRecord?]) {
        var times: Set<Date> = []
        for record in older.compactMap({ $0 }) {
            times.formUnion(record.history)
            times.insert(record.editedAt)
        }
        times.remove(editedAt)
        self.init(value, editedAt: editedAt, history: Array(times.sorted().suffix(Self.historyLimit)))
    }

    fileprivate func isSameEdit(as other: SyncRecord) -> Bool { editedAt == other.editedAt && value == other.value }

    /// Whether this is `older`, or was made from it.
    fileprivate func follows(_ older: SyncRecord) -> Bool { isSameEdit(as: older) || history.contains(older.editedAt) }
}
