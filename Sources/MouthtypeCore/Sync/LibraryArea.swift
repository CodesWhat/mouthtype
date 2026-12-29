import Foundation

/// The libraries in one folder, checked and written under their lock. A lost one is given back what memory holds.
struct LibraryArea: SyncArea {
    let folder: URL
    let stores: [any SyncStore]
    var lockWait = LibraryLock.patience

    var memoryFileName: String { SyncMemoryFile.fileName }

    /// Reads the libraries again under their lock and makes the writes.
    nonisolated(nonsending) func write(_ plan: SyncPlan, step: @Sendable (SyncRunner.Step) throws -> Void) async throws -> SyncWriteResult {
        let result = try LibraryLock.required(in: folder, waiting: lockWait) { () throws -> SyncWriteResult in
            let found = stores.map { ($0.syncKind, $0.syncState()) }
            // A library lost or started again since the plan read it ends the plan, even where the records match.
            let isLostSince = found.contains { plan.read[$0] != .unreadable && isLost($0, $1, in: plan.beforeWriting) }
            let reread = Dictionary(uniqueKeysWithValues: found.map { ($0, merged($1)) })
            guard !isLostSince, plan.stillApplies(to: reread) else {
                // What was reread goes into memory, so it has to be on the disk first.
                for (store, state) in zip(stores, found.map(\.1)) {
                    if case .records = state, !SyncFile.flushLibrary(store.url) { throw SyncStop.unconfirmed }
                }
                return .stale(reread)
            }
            var verified: Set<SyncID> = []
            for store in stores {
                let writes = plan.writes.filter { $0.id.kind == store.syncKind }
                guard !writes.isEmpty, case .records(let expected) = plan.read[store.syncKind] else { continue }
                verified.formUnion(try store.syncApply(writes, over: expected, restoring: false))
                try step(.wrote(store.syncKind))
            }
            return .wrote(verified)
        }
        guard let result else { throw SyncStop.noLock }
        return result
    }

    /// What the libraries hold, under their lock, once a lost one has been given back what memory holds. One that couldn't be
    /// reads as unreadable. Putting back doesn't ask `canApply`: it only adds what the library already held, and `notice` does it too.
    nonisolated(nonsending) func read(_ memory: SyncMemory, step: @Sendable (SyncRunner.Step) throws -> Void) async throws -> SyncLocalState? {
        let result = try LibraryLock.required(in: folder, waiting: lockWait) { () throws -> SyncLocalState in
            var local: SyncLocalState = [:]
            for store in stores {
                let kind = store.syncKind
                var found = store.syncState()
                // A write whose flush failed reads like any other, so what's still pending is flushed before it's used.
                let isPending = SyncMarker.exists(kind, in: folder) || memory.writing.keys.contains { $0.kind == kind }
                if isPending, case .records = found, !SyncFile.flushLibrary(store.url) { throw SyncStop.unconfirmed }
                if isLost(kind, found, in: memory) {
                    try putBack(store, found, from: memory, step: step)
                    found = store.syncState()
                }
                local[kind] = isLost(kind, found, in: memory) ? .unreadable : merged(found)
            }
            return local
        }
        guard let result else { throw SyncStop.noLock }
        return result
    }

    func discardMarkers(after deleteMemory: () throws -> Void) throws {
        try LibraryLock.saving(in: folder, waiting: lockWait) {
            // The memory first: a marker without it does nothing.
            try deleteMemory()
            for store in stores { try SyncMarker.remove(store.syncKind, in: folder) }
        }
    }

    /// A file as the merge sees it. A missing one that memory holds nothing of is an empty library.
    private func merged(_ state: SyncFileState) -> SyncKindState {
        switch state {
        case .records(let records): .records(records)
        case .unreadable: .unreadable
        case .missing: .records([:])
        }
    }

    /// Started again from nothing, or gone while memory holds entries of its kind. Either way, what it lacks wasn't deleted.
    private func isLost(_ kind: SyncKind, _ state: SyncFileState, in memory: SyncMemory) -> Bool {
        SyncMarker.exists(kind, in: folder)
            || state == .missing && memory.entries.contains { $0.key.kind == kind && $0.value.record.value != nil }
    }

    /// Writes back every entry memory holds that a lost library lacks, keeping what the user has saved since. The marker goes once
    /// they all read back, so a stop anywhere just does this again. Pending deletes, notes and joined kinds stay as they are.
    private func putBack(
        _ store: any SyncStore, _ state: SyncFileState, from memory: SyncMemory, step: @Sendable (SyncRunner.Step) throws -> Void
    ) throws {
        let kind = store.syncKind
        let held: [String: SyncValue]
        switch state {
        case .records(let records): held = records
        case .missing: held = [:]
        case .unreadable: return
        }
        let writes = memory.entries.sorted { $0.key < $1.key }.compactMap { id, entry -> SyncWrite? in
            guard id.kind == kind, held[id.key] == nil, let value = entry.record.value else { return nil }
            return SyncWrite(id: id, value: value)
        }
        if !writes.isEmpty {
            guard try !store.syncApply(writes, over: held, restoring: true).isEmpty else { return }
            try step(.putBack(kind))
        }
        try SyncMarker.remove(kind, in: folder)
    }
}
