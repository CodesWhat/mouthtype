import Foundation

/// iCloud, as sync sees it.
public protocol SyncTransport: Sendable {
    /// Every record there, delete markers included.
    func fetch() async throws -> [SyncID: SyncRecord]
    /// Saves each record only while iCloud still holds its `expected`, and returns the ones it took.
    func send(_ sends: [SyncSend]) async throws -> Set<SyncID>
}

/// What a run did.
public struct SyncReport: Sendable, Equatable {
    public var held: [SyncKind: SyncHold] = [:]
    /// Changes made to the libraries here.
    public var applied: Set<SyncID> = []
    /// Changes a library wouldn't take.
    public var refused: Set<SyncID> = []
    /// Sends iCloud didn't take, or that got no reply. They're merged again next run.
    public var unsent: Set<SyncID> = []
    public var sendError: String?
    /// There were changes to make here and the check said not now.
    public var isPutOff = false
    /// The libraries kept changing, so it's left for the next run.
    public var isStale = false
}

/// Runs sync over the libraries in one folder, following the order `SyncPlan` documents. Nothing that reads memory, changes
/// it and saves it has an `await` in it, so the actor keeps each of those whole.
public actor SyncRunner {
    public static let retryLimit = 3

    /// Where a run has got to.
    enum Step: Equatable, Sendable {
        /// A lost library holds what memory held again, and its marker is still there.
        case putBack(SyncKind)
        case savedBeforeWriting
        case wrote(SyncKind)
        case savedAfterWriting, sent, savedAfterSending
    }

    private let folder: URL
    private let stores: [any SyncStore]
    private let transport: any SyncTransport
    private let now: @Sendable () -> Date
    private let canApply: @Sendable () async -> Bool
    private var file: SyncMemoryFile
    /// For tests, which stop or interfere with a run between steps.
    private var step: @Sendable (Step) throws -> Void = { _ in }
    private var lockWait = LibraryLock.patience
    private var approved: Set<SyncID> = []
    private var isRunning = false
    private var isAskedAgain = false
    private var isOff = false
    /// Goes up when what a run started from no longer holds, and that run ends at its next step.
    private var generation = 0

    /// `stores` are the libraries in `folder`, one per kind. `canApply` is asked before a run makes another Mac's changes to them,
    /// and says no while dictation is in progress or there are unsaved drafts.
    public init(
        folder: URL, stores: [any SyncStore], transport: any SyncTransport, hardwareID: String,
        now: @escaping @Sendable () -> Date = { Date() }, canApply: @escaping @Sendable () async -> Bool = { true }
    ) {
        self.folder = folder
        self.stores = stores
        self.transport = transport
        self.now = now
        self.canApply = canApply
        file = SyncMemoryFile(folder: folder, hardwareID: hardwareID)
    }

    func onStep(_ step: @escaping @Sendable (Step) throws -> Void) { self.step = step }

    func wait(forLock limit: Duration) { lockWait = limit }

    /// One sync. A call during a run asks for one more after it and returns nil, and the last one's report is returned. While off
    /// it does nothing and returns nil. `approved` are held deletes to let through.
    @discardableResult
    public func sync(approved: Set<SyncID> = []) async throws -> SyncReport? {
        guard !isOff else { return nil }
        self.approved.formUnion(approved)
        if isRunning {
            isAskedAgain = true
            return nil
        }
        isRunning = true
        defer { isRunning = false }
        var report = SyncReport()
        repeat {
            isAskedAgain = false
            do { report = try await run() } catch { if !isAskedAgain { throw error } }
        } while isAskedAgain
        return report
    }

    /// Takes in what's changed here without iCloud, so an edit keeps its time while there's no connection.
    public func notice(approved: Set<SyncID> = []) throws {
        guard !isOff else { return }
        self.approved.formUnion(approved)
        let memory = try file.load()
        let local = try readLibraries(memory)
        try file.save(memory.noticing(local, now: now(), approved: self.approved))
    }

    /// Nothing runs until `turnOn()`, and a run in progress ends at its next step. The memory stays, so what's deleted while
    /// off is still deleted on the other Macs afterwards.
    public func turnOff() {
        isOff = true
        endRun()
    }

    public func turnOn() { isOff = false }

    /// Deletes the memory and the markers, for when what's in iCloud is deleted or belongs to another account. A run in
    /// progress ends at its next step, and the next one is a first sync.
    public func reset() throws {
        endRun()
        try LibraryLock.saving(in: folder, waiting: lockWait) {
            // The memory first: a marker without it does nothing.
            try file.delete()
            for store in stores { try SyncMarker.remove(store.syncKind, in: folder) }
        }
    }

    private func endRun() {
        generation += 1
        isAskedAgain = false
        approved = []
    }

    private func run() async throws -> SyncReport {
        let started = generation
        var report = SyncReport()
        for _ in 0...Self.retryLimit {
            guard !isOff, generation == started else { return report }
            let remote: [SyncID: SyncRecord]
            do { remote = try await transport.fetch() } catch {
                guard generation == started else { return report }
                throw error
            }
            guard generation == started else { return report }
            let mayApply = await canApply()
            guard generation == started else { return report }

            let approved = self.approved
            let memory = try file.load(remote: remote)
            let local = try readLibraries(memory)
            let plan = SyncMerge.merge(memory: memory, local: local, remote: remote, now: now(), approved: approved)
            report.held = plan.held
            if !plan.writes.isEmpty, !mayApply {
                try file.save(plan.dropped(local, now: now()))
                report.isPutOff = true
                return report
            }
            try file.save(plan.beforeWriting, beforeSending: true)
            try step(.savedBeforeWriting)
            guard let verified = try apply(plan) else { continue }
            try file.save(plan.afterWriting(verified: verified))
            try step(.savedAfterWriting)
            report.applied = verified
            report.refused = Set(plan.writes.map(\.id)).subtracting(verified)
            self.approved.subtract(approved)

            var accepted: Set<SyncID> = []
            var sendError: String?
            if !plan.sends.isEmpty {
                do { accepted = try await transport.send(plan.sends) } catch { sendError = error.localizedDescription }
            }
            // Turned off or reset while sending. Not saving is as safe as a lost reply.
            guard generation == started else { return report }
            report.sendError = sendError
            report.unsent = Set(plan.sends.map(\.id)).subtracting(accepted)
            try step(.sent)
            try file.save(plan.afterSending(accepted: accepted, to: file.load()))
            try step(.savedAfterSending)
            return report
        }
        report.isStale = true
        return report
    }

    /// Reads the libraries again under their lock and makes the writes. Nil when something changed since the plan was made,
    /// with the memory for that saved.
    private func apply(_ plan: SyncPlan) throws -> Set<SyncID>? {
        let result = try LibraryLock.required(in: folder, waiting: lockWait) { () throws -> Set<SyncID>? in
            let found = stores.map { ($0.syncKind, $0.syncState()) }
            // A library lost or started again since the plan read it ends the plan, even where the records match.
            let isLostSince = found.contains { plan.read[$0] != .unreadable && isLost($0, $1, in: plan.beforeWriting) }
            let reread = Dictionary(uniqueKeysWithValues: found.map { ($0, merged($1)) })
            guard !isLostSince, plan.stillApplies(to: reread) else {
                try file.save(plan.dropped(reread, now: now()))
                return nil
            }
            var verified: Set<SyncID> = []
            for store in stores {
                let writes = plan.writes.filter { $0.id.kind == store.syncKind }
                if writes.isEmpty { continue }
                verified.formUnion(try store.syncApply(writes))
                try step(.wrote(store.syncKind))
            }
            return verified
        }
        guard let result else { throw SyncStop.noLock }
        return result
    }

    /// What the libraries hold, under their lock, once a lost one has been given back what memory holds. One that couldn't be
    /// reads as unreadable. Putting back doesn't ask `canApply`: it only adds what the library already held, and `notice` does it too.
    private func readLibraries(_ memory: SyncMemory) throws -> SyncLocalState {
        let result = try LibraryLock.required(in: folder, waiting: lockWait) { () throws -> SyncLocalState in
            var local: SyncLocalState = [:]
            for store in stores {
                let kind = store.syncKind
                var found = store.syncState()
                // A write whose flush failed reads like any other, so what's still pending is flushed before it's used.
                let isPending = SyncMarker.exists(kind, in: folder) || memory.writing.keys.contains { $0.kind == kind }
                if isPending, case .records = found, !SyncFile.flushLibrary(store.url) { throw SyncStop.unconfirmed }
                if isLost(kind, found, in: memory) {
                    try putBack(store, found, from: memory)
                    found = store.syncState()
                }
                local[kind] = isLost(kind, found, in: memory) ? .unreadable : merged(found)
            }
            return local
        }
        guard let result else { throw SyncStop.noLock }
        return result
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
    private func putBack(_ store: any SyncStore, _ state: SyncFileState, from memory: SyncMemory) throws {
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
            guard try !store.syncApply(writes, restoring: true).isEmpty else { return }
            try step(.putBack(kind))
        }
        try SyncMarker.remove(kind, in: folder)
    }
}
