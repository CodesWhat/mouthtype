import Foundation

/// A change to make here.
public struct SyncWrite: Sendable, Equatable {
    public var id: SyncID
    /// Nil deletes the record.
    public var value: SyncValue?

    public init(id: SyncID, value: SyncValue?) {
        self.id = id
        self.value = value
    }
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
    /// It would delete `SyncMerge.holdThreshold` or more records, at least half of those it has shared, and not all of them
    /// are approved. These are all the deletes waiting, to approve by ID.
    case manyDeletes([SyncID])
    /// It can't be read, so there's nothing to approve.
    case unreadable
}

/// What one merge decided. Carry it out in this order and stop at the first thing that fails:
///
/// 1. Save `beforeWriting`.
/// 2. Take the lock the local stores share, read them again and check `stillApplies(to:)`. This is where a batch is settled:
///    what goes and what was approved are as of here, and a later change belongs to the next run. If it's false, save
///    `dropped(_:now:)` of what was just read and start over. Otherwise make `writes`, still under the lock.
/// 3. Once a write is durable and reads back as exactly the bytes expected, it's verified. Save `afterWriting(verified:)`,
///    leaving out what a store refused. A store mustn't keep a capped or changed value: noticing would take it for the user's,
///    and a dropped one for a delete. Check every value first and replace the store in one atomic step, or keep what's needed
///    to undo it and recover that before noticing. Putting a value back after a lossy write isn't enough, because a crash can
///    come between.
/// 4. Make `sends`, each only while iCloud still holds its `expected`. A refused one is merged again next time.
/// 5. Read the saved memory again and save `afterSending(accepted:to:)` of it.
///
/// Reading memory, changing it and saving it must happen as one step that nothing else interrupts, for `noticing` and
/// `afterSending` alike.
///
/// Stopping, crashing or losing a reply between any two of these is safe: start over from what was saved. Run one plan at a
/// time, and don't save the result of `noticing` before step 3 is done, since that save would replace it. After step 3 it's
/// safe at any time.
///
/// One case is left that no order of saves can close. If the app stops between steps 1 and 3, and a record it was writing is
/// changed before the next run, putting back exactly the old value, deleting it or typing exactly the incoming value can't be
/// told apart from what the app did.
public struct SyncPlan: Sendable, Equatable {
    public var writes: [SyncWrite]
    public var sends: [SyncSend]
    public var held: [SyncKind: SyncHold]
    public var beforeWriting: SyncMemory
    /// Entries for what the store already holds. Taken only after step 3, so a refused plan leaves nothing seen that wasn't.
    var settled: [SyncID: SyncEntry]
    /// What the merge read.
    package var read: SyncLocalState

    /// False if anything at all has changed in a kind the plan writes to or sends from.
    public func stillApplies(to local: SyncLocalState) -> Bool {
        Set(writes.map(\.id.kind) + sends.map(\.id.kind)).allSatisfy { local[$0] == read[$0] }
    }

    /// The memory to save for a plan that no longer applies. Nothing was written, so it keeps no note of a write to mistake
    /// for the user's. In a kind that hasn't joined, what has changed since the merge read it was typed by the user, so it's an
    /// edit and not a first-sync entry for iCloud's to replace.
    public func dropped(_ local: SyncLocalState, now: Date) -> SyncMemory {
        var run = SyncRun(beforeWriting, remote: nil, now: now)
        for write in writes { run.memory.writing[write.id] = nil }
        for (kind, state) in local.sorted(by: { $0.key < $1.key }) where !run.memory.joinedKinds.contains(kind) {
            guard case .records(let records) = state, case .records(let before) = read[kind] else { continue }
            for (key, value) in records.sorted(by: { $0.key < $1.key }) where before[key] != value {
                run.change(SyncID(kind, key), to: value, editedAt: run.time)
            }
        }
        return run.memory
    }

    /// The memory to save after writing. Only the `verified` writes are taken as made. Where one that wasn't would have been
    /// the ID's first entry, what the store held is remembered, and iCloud still wins the ID while it holds that.
    public func afterWriting(verified: Set<SyncID>) -> SyncMemory {
        var memory = beforeWriting
        memory.entries.merge(settled) { $1 }
        for write in writes {
            let note = memory.writing.removeValue(forKey: write.id)
            if verified.contains(write.id) {
                memory.entries[write.id] = note?.entry
            } else if memory.entries[write.id] == nil {
                memory.refused[write.id] = note
            }
        }
        memory.refused = memory.refused.filter { memory.entries[$0.key] == nil }
        memory.joinedKinds.formUnion(read.keys.filter { held[$0] == nil })
        return memory
    }

    /// The memory to save once iCloud has answered, made from the one saved now, which may have noticed more since step 3.
    /// `accepted` is the sends iCloud took.
    public func afterSending(accepted: Set<SyncID>, to saved: SyncMemory) -> SyncMemory {
        var memory = saved
        for send in sends where accepted.contains(send.id) {
            memory.entries[send.id]?.sharedLive = send.record.value != nil
            if let version = memory.entries[send.id]?.record.version, send.record.version.covers(version) { memory.entries[send.id]?.isShared = true }
        }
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
    /// or sent. It's let through only when `approved` has every delete waiting; keep passing them until a plan finishes.
    /// Deletes that arrive are applied however many there are.
    public static func merge(
        memory: SyncMemory, local: SyncLocalState, remote: [SyncID: SyncRecord], now: Date, approved: Set<SyncID> = []
    ) -> SyncPlan {
        var run = SyncRun(memory, remote: remote, now: now)
        let held = run.notice(local, approved: approved)

        var writes: [SyncWrite] = []
        var sends: [SyncSend] = []
        var incoming: [SyncID: SyncIncoming] = [:]
        var settled: [SyncID: SyncEntry] = [:]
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
                        entry = SyncEntry(record, isShared: false, sharedLive: theirs.value != nil)
                        sends.append(SyncSend(id: id, record: record, expected: theirs))
                    }
                }
                if records[id.key] == entry.record.value {
                    settled[id] = entry
                } else {
                    writes.append(SyncWrite(id: id, value: entry.record.value))
                    incoming[id] = SyncIncoming(entry: entry, replacing: records[id.key])
                }
            }
        }

        var beforeWriting = run.memory
        beforeWriting.writing.merge(incoming) { $1 }
        return SyncPlan(writes: writes, sends: sends, held: held, beforeWriting: beforeWriting, settled: settled, read: local)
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

    /// A change the user made, after whatever memory had and after `older`.
    mutating func change(_ id: SyncID, to value: SyncValue?, editedAt: Int64, after other: SyncEntry? = nil) {
        let entry = memory.entries[id]
        let version = version(after: (other?.record.version ?? SyncVersion()).joined(with: entry?.record.version ?? SyncVersion()))
        let edit = SyncVersion([memory.macID: memory.lastCounter])
        let record = SyncRecord(value, editedAt: editedAt, edit: edit, version: version)
        memory.entries[id] = SyncEntry(record, isShared: false, sharedLive: (other ?? entry)?.sharedLive == true)
    }

    /// Returns the kinds to leave alone.
    mutating func notice(_ local: SyncLocalState, approved: Set<SyncID>) -> [SyncKind: SyncHold] {
        var held: [SyncKind: SyncHold] = [:]
        for (kind, state) in local.sorted(by: { $0.key < $1.key }) {
            guard case .records(let records) = state else {
                held[kind] = .unreadable
                continue
            }
            // What a run that stopped early got as far as writing. A third value there was typed by hand, perhaps over the
            // incoming one, so it comes after that too.
            var typedOver: [SyncID: SyncEntry] = [:]
            for (id, note) in memory.writing where id.kind == kind {
                if records[id.key] == note.entry.record.value {
                    memory.entries[id] = note.entry
                } else if records[id.key] != note.replacing {
                    typedOver[id] = note.entry
                }
                memory.writing[id] = nil
            }
            // A refused first-sync value that has changed is the user's from here on.
            for (id, note) in memory.refused where id.kind == kind && records[id.key] != note.replacing { memory.refused[id] = nil }

            for (key, value) in records.sorted(by: { $0.key < $1.key }) {
                let id = SyncID(kind, key)
                if memory.entries[id]?.record.value == value { continue }
                if memory.entries[id] == nil, !memory.joinedKinds.contains(kind) || memory.refused[id] != nil, typedOver[id] == nil {
                    // First sync: iCloud wins a key it has. Anything else is added, over a delete too.
                    guard let remote, remote[id]?.value == nil else { continue }
                    change(id, to: value, editedAt: SyncRecord.distantPast, after: remote[id].map { SyncEntry($0, isShared: true) })
                } else {
                    change(id, to: value, editedAt: time, after: typedOver[id])
                }
            }

            var live = 0
            var missing: [SyncID] = []
            var unshared: [SyncID] = []
            for (id, entry) in memory.entries where id.kind == kind {
                // A send whose reply was lost still counts as shared.
                let isShared = entry.isShared || remote?[id]?.version.covers(entry.record.version) == true
                let sharedLive = remote?[id].map { $0.value != nil } ?? entry.sharedLive
                memory.entries[id]?.isShared = isShared
                memory.entries[id]?.sharedLive = sharedLive
                if entry.record.value != nil {
                    if records[id.key] == nil { missing.append(id) }
                    // What's new since the last send doesn't count, or adding entries would end a hold.
                    if sharedLive || records[id.key] == nil { live += 1 }
                } else if !isShared {
                    unshared.append(id)
                }
            }
            let deletes = missing + unshared
            let isMany = deletes.count >= SyncMerge.holdThreshold && deletes.count * 2 >= live + unshared.count
            if isMany, !deletes.allSatisfy(approved.contains) {
                held[kind] = .manyDeletes(deletes.sorted())
            } else {
                for id in missing.sorted() { change(id, to: nil, editedAt: time) }
            }
        }
        return held
    }
}
