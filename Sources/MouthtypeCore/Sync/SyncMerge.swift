import Foundation

/// A change to make here.
public struct SyncWrite: Sendable, Equatable {
    public var id: SyncID
    /// Nil deletes the record.
    public var value: SyncValue?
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
    /// It would delete `SyncMerge.holdThreshold` or more records nobody approved, at least half of what it has. These are
    /// all the deletes waiting, to approve by ID.
    case manyDeletes([SyncID])
    /// It can't be read, so there's nothing to approve.
    case unreadable
}

/// What one merge decided. Carry it out in this order and stop at the first thing that fails:
///
/// 1. Save `beforeWriting`.
/// 2. Take the lock the local stores share, read them again and check `stillApplies(to:)`. If it's false, save `dropped`
///    and start over. Otherwise make `writes`, still under the lock.
/// 3. Save `afterWriting`.
/// 4. Make `sends`, each only while iCloud still holds its `expected`. A refused one is merged again next time.
/// 5. Save `afterSending(accepted:)`.
///
/// Stopping, crashing or losing a reply between any two of these is safe: start over from what was saved. Run one plan at a
/// time, and don't save the result of `noticing` before step 3 is done, since these saves would replace it.
///
/// One case is left that no order of saves can close. If the app stops between steps 1 and 3, and a record it was writing is
/// changed before the next run, putting back exactly the old value, deleting it or typing exactly the incoming value can't be
/// told apart from what the app did.
public struct SyncPlan: Sendable, Equatable {
    public var writes: [SyncWrite]
    public var sends: [SyncSend]
    public var held: [SyncKind: SyncHold]
    public var beforeWriting: SyncMemory
    public var afterWriting: SyncMemory
    /// For a plan that no longer applies. Nothing was written, so it keeps no note that would take the same value typed by
    /// hand for the app's own. A kind that hasn't joined keeps its notes: there they make another value typed by hand an
    /// edit, and not an entry for iCloud's to replace.
    public var dropped: SyncMemory
    /// What the merge read.
    var read: SyncLocalState

    /// False if anything at all has changed in a kind the plan writes to or sends from.
    public func stillApplies(to local: SyncLocalState) -> Bool {
        Set(writes.map(\.id.kind) + sends.map(\.id.kind)).allSatisfy { local[$0] == read[$0] }
    }

    /// The memory to save once iCloud has answered. `accepted` is the sends it took.
    public func afterSending(accepted: Set<SyncID>) -> SyncMemory {
        var memory = afterWriting
        for send in sends where accepted.contains(send.id) { memory.entries[send.id]?.isShared = true }
        return memory
    }
}

/// The rules for keeping one person's Macs the same through iCloud. Nothing here reads a clock, a file or iCloud.
///
/// Local changes are found by comparing the stores with memory, so a record changed and then changed back before anything
/// notices is unchanged. A store restored from a backup without its memory is a set of new edits.
public enum SyncMerge {
    /// Fewer unapproved deletes than this in one kind are never held.
    public static let holdThreshold = 10

    /// Decides what to write here and what to send. `remote` is every record iCloud has, markers included.
    ///
    /// The version that covers the other replaces it. Of two concurrent ones, the one whose Mac had seen the other's value
    /// wins. Between changes that didn't see each other, an edit beats a delete, then the later `editedAt` wins, then the
    /// value whose bytes sort last. A record missing from iCloud is sent again and never deletes anything, so an iCloud that
    /// was reset or rolled back fills up again.
    ///
    /// Until a kind has joined, iCloud wins a key both have and everything else here is added. A held kind has nothing written
    /// or sent. `approved` lets those deletes through; keep passing them until a plan finishes. Deletes that arrive are applied
    /// however many there are.
    public static func merge(
        memory: SyncMemory, local: SyncLocalState, remote: [SyncID: SyncRecord], now: Date, approved: Set<SyncID> = []
    ) -> SyncPlan {
        var run = SyncRun(memory, remote: remote, now: now)
        let held = run.notice(local, approved: approved)

        var writes: [SyncWrite] = []
        var sends: [SyncSend] = []
        var incoming: [SyncID: SyncIncoming] = [:]
        for (kind, state) in local.sorted(by: { $0.key < $1.key }) {
            guard held[kind] == nil, case .records(let records) = state else { continue }
            var ids = Set(remote.keys.filter { $0.kind == kind })
            ids.formUnion(run.memory.entries.keys.filter { $0.kind == kind })
            for id in ids.sorted() {
                let mine = run.memory.entries[id]?.record
                guard let theirs = remote[id] else {
                    if let mine { sends.append(SyncSend(id: id, record: mine, expected: nil)) }
                    continue
                }
                var entry = SyncEntry(theirs, isShared: true)
                if let mine {
                    let isSameVersion = mine.version == theirs.version
                    if isSameVersion && mine.value == theirs.value { continue }
                    if !isSameVersion && mine.version.covers(theirs.version) {
                        sends.append(SyncSend(id: id, record: mine, expected: theirs))
                        continue
                    }
                    // Concurrent. The same version with different content shouldn't happen, and is treated the same.
                    if isSameVersion || !theirs.version.covers(mine.version) {
                        // Whichever is kept, its version takes in both, so what this Mac had seen isn't forgotten.
                        var record = mine.value == theirs.value || mine.beats(theirs) ? mine : theirs
                        if mine.value == theirs.value {
                            record.editedAt = max(mine.editedAt, theirs.editedAt)
                            record.edit = mine.edit.joined(with: theirs.edit)
                        }
                        record.version = run.version(after: mine.version.joined(with: theirs.version))
                        entry = SyncEntry(record, isShared: false)
                        sends.append(SyncSend(id: id, record: record, expected: theirs))
                    }
                }
                if records[id.key] == entry.record.value {
                    run.memory.entries[id] = entry
                } else {
                    writes.append(SyncWrite(id: id, value: entry.record.value))
                    incoming[id] = SyncIncoming(entry: entry, replacing: records[id.key])
                }
            }
        }

        var beforeWriting = run.memory
        beforeWriting.writing.merge(incoming) { $1 }
        var afterWriting = beforeWriting
        for (id, note) in incoming {
            afterWriting.entries[id] = note.entry
            afterWriting.writing[id] = nil
        }
        afterWriting.joinedKinds.formUnion(local.keys.filter { held[$0] == nil })
        var dropped = run.memory
        dropped.writing.merge(incoming.filter { !run.memory.joinedKinds.contains($0.key.kind) }) { $1 }
        return SyncPlan(
            writes: writes, sends: sends, held: held, beforeWriting: beforeWriting, afterWriting: afterWriting, dropped: dropped, read: local)
    }
}

extension SyncMemory {
    /// Takes in what's changed in the stores, without iCloud, so an edit keeps its time while there's no connection. Save the
    /// result. New entries in a kind that hasn't joined wait for a merge, and so do the deletes of a kind that would be held.
    public func noticing(_ local: SyncLocalState, now: Date, approved: Set<SyncID> = []) -> SyncMemory {
        var run = SyncRun(self, remote: nil, now: now)
        _ = run.notice(local, approved: approved)
        return run.memory
    }
}

extension SyncRecord {
    /// Which of two concurrent records with different values is kept.
    fileprivate func beats(_ other: SyncRecord) -> Bool {
        // Settling a conflict gives a value a new version, so a change made after seeing the value may not cover it. It
        // still replaces the value, whatever the clocks say.
        let sawTheirs = version.covers(other.edit)
        if sawTheirs != other.version.covers(edit) { return sawTheirs }
        guard let value else { return false }
        guard let otherValue = other.value else { return true }
        if editedAt != other.editedAt { return editedAt > other.editedAt }
        return otherValue.bytes.lexicographicallyPrecedes(value.bytes)
    }
}

/// Memory while it takes in one run's changes.
private struct SyncRun {
    var memory: SyncMemory
    /// Nil when iCloud wasn't asked.
    let remote: [SyncID: SyncRecord]?
    let time: Int64
    /// New counters start above this: the time, and every counter of this Mac's that can be seen. A Mac restored from a backup
    /// then doesn't use one twice.
    let floor: Int64

    init(_ memory: SyncMemory, remote: [SyncID: SyncRecord]?, now: Date) {
        self.memory = memory
        self.remote = remote
        time = Int64((now.timeIntervalSince1970 * 1000).rounded(.down))
        var floor = time
        let held = memory.entries.values.map(\.record) + memory.writing.values.map(\.entry.record)
        for record in held + (remote.map { Array($0.values) } ?? []) { floor = max(floor, record.version.counters[memory.macID] ?? floor) }
        self.floor = floor
    }

    /// A version after `older` that this Mac has never used.
    mutating func version(after older: SyncVersion) -> SyncVersion {
        memory.lastCounter = max(memory.lastCounter, floor) + 1
        var version = older
        version.counters[memory.macID] = memory.lastCounter
        return version
    }

    private mutating func change(_ id: SyncID, to value: SyncValue?, editedAt: Int64, after older: SyncVersion?) {
        let version = version(after: older ?? memory.entries[id]?.record.version ?? SyncVersion())
        let edit = SyncVersion([memory.macID: memory.lastCounter])
        memory.entries[id] = SyncEntry(SyncRecord(value, editedAt: editedAt, edit: edit, version: version), isShared: false)
    }

    /// Returns the kinds to leave alone.
    mutating func notice(_ local: SyncLocalState, approved: Set<SyncID>) -> [SyncKind: SyncHold] {
        var held: [SyncKind: SyncHold] = [:]
        for (kind, state) in local.sorted(by: { $0.key < $1.key }) {
            guard case .records(let records) = state else {
                held[kind] = .unreadable
                continue
            }
            // What a run that stopped early got as far as writing. A third value there was typed by hand.
            var typed: Set<SyncID> = []
            for (id, note) in memory.writing where id.kind == kind {
                if records[id.key] == note.entry.record.value {
                    memory.entries[id] = note.entry
                } else if records[id.key] != note.replacing {
                    typed.insert(id)
                }
                memory.writing[id] = nil
            }

            for (key, value) in records.sorted(by: { $0.key < $1.key }) {
                let id = SyncID(kind, key)
                if memory.entries[id]?.record.value == value { continue }
                if memory.entries[id] == nil, !memory.joinedKinds.contains(kind), !typed.contains(id) {
                    // First sync: iCloud wins a key it has. Anything else is added, over a delete too.
                    guard let remote, remote[id]?.value == nil else { continue }
                    change(id, to: value, editedAt: SyncRecord.distantPast, after: remote[id]?.version)
                } else {
                    change(id, to: value, editedAt: time, after: nil)
                }
            }

            var live = 0
            var missing: [SyncID] = []
            var unshared: [SyncID] = []
            for (id, entry) in memory.entries where id.kind == kind {
                // A send whose reply was lost still counts as shared.
                let isShared = entry.isShared || remote?[id]?.version.covers(entry.record.version) == true
                memory.entries[id]?.isShared = isShared
                if entry.record.value != nil {
                    if records[id.key] == nil { missing.append(id) }
                    // What's new since the last send doesn't count, or adding entries would end a hold.
                    if isShared || records[id.key] == nil { live += 1 }
                } else if !isShared {
                    unshared.append(id)
                }
            }
            let deletes = missing + unshared
            if deletes.count(where: { !approved.contains($0) }) >= SyncMerge.holdThreshold, deletes.count * 2 >= live + unshared.count {
                held[kind] = .manyDeletes(deletes.sorted())
            } else {
                for id in missing.sorted() { change(id, to: nil, editedAt: time, after: nil) }
            }
        }
        return held
    }
}
