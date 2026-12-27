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
        /// The memory that forgot a started-again library is saved and its marker is still there.
        case forgot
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

    /// `stores` are the libraries in `folder`, one per kind. `canApply` is asked before a run changes them, and says no while
    /// dictation is in progress or there are unsaved drafts.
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

    /// One sync. A call during a run asks for one more after it and returns nil. `approved` are held deletes to let through.
    @discardableResult
    public func sync(approved: Set<SyncID> = []) async throws -> SyncReport? {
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
            do { try await run(&report) } catch { if !isAskedAgain { throw error } }
        } while isAskedAgain
        return report
    }

    /// Takes in what's changed here without iCloud, so an edit keeps its time while there's no connection.
    public func notice(approved: Set<SyncID> = []) throws {
        guard !isOff else { return }
        self.approved.formUnion(approved)
        var memory = try file.load()
        let local = try readLibraries(&memory)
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

    private func run(_ report: inout SyncReport) async throws {
        let started = generation
        for _ in 0...Self.retryLimit {
            guard !isOff, generation == started else { return }
            report.isPutOff = false
            report.isStale = false
            report.sendError = nil
            let remote = try await transport.fetch()
            let mayApply = await canApply()
            guard generation == started else { return }

            let approved = self.approved
            var memory = try file.load(remote: remote)
            let local = try readLibraries(&memory)
            let plan = SyncMerge.merge(memory: memory, local: local, remote: remote, now: now(), approved: approved)
            report.held = plan.held
            if !plan.writes.isEmpty, !mayApply {
                try file.save(plan.dropped(local, now: now()))
                report.isPutOff = true
                return
            }
            try file.save(plan.beforeWriting, beforeSending: true)
            try step(.savedBeforeWriting)
            guard let verified = try apply(plan) else { continue }
            try file.save(plan.afterWriting(verified: verified))
            try step(.savedAfterWriting)
            report.applied.formUnion(verified)
            report.refused.formUnion(Set(plan.writes.map(\.id)).subtracting(verified))
            self.approved.subtract(approved)

            var accepted: Set<SyncID> = []
            if !plan.sends.isEmpty {
                do { accepted = try await transport.send(plan.sends) } catch { report.sendError = error.localizedDescription }
            }
            report.unsent = Set(plan.sends.map(\.id)).subtracting(accepted)
            try step(.sent)
            // Turned off or reset while sending. Not saving is as safe as a lost reply.
            guard generation == started else { return }
            try file.save(plan.afterSending(accepted: accepted, to: file.load()))
            try step(.savedAfterSending)
            return
        }
        report.isStale = true
    }

    /// Reads the libraries again under their lock and makes the writes. Nil when something changed since the plan was made,
    /// with the memory for that saved.
    private func apply(_ plan: SyncPlan) throws -> Set<SyncID>? {
        let result = try LibraryLock.required(in: folder, waiting: lockWait) { () throws -> Set<SyncID>? in
            var unused = plan.beforeWriting
            let reread = read(forgettingLost: &unused)
            guard plan.stillApplies(to: reread) else {
                try file.save(plan.dropped(reread, now: now()))
                return nil
            }
            var verified: Set<SyncID> = []
            for store in stores {
                let writes = plan.writes.filter { $0.id.kind == store.syncKind }
                if writes.isEmpty { continue }
                verified.formUnion(store.syncApply(writes))
                try step(.wrote(store.syncKind))
            }
            return verified
        }
        guard let result else { throw SyncStop.noLock }
        return result
    }

    /// Reads the libraries under their lock, so a file can't be started from nothing between looking for its marker and
    /// reading it. A marked kind is forgotten and that's saved before the marker goes, so a stop leaves one or the other.
    private func readLibraries(_ memory: inout SyncMemory) throws -> SyncLocalState {
        let result = try LibraryLock.required(in: folder, waiting: lockWait) { () throws -> SyncLocalState in
            let marked = stores.map(\.syncKind).filter { SyncMarker.exists($0, in: folder) }
            for kind in marked { memory.forget(kind) }
            let local = read(forgettingLost: &memory)
            if !marked.isEmpty {
                try file.save(memory)
                try step(.forgot)
                for kind in marked { try SyncMarker.remove(kind, in: folder) }
            }
            return local
        }
        guard let result else { throw SyncStop.noLock }
        return result
    }

    /// What the libraries hold. A lost file is read as empty once memory has forgotten what was in it.
    private func read(forgettingLost memory: inout SyncMemory) -> SyncLocalState {
        var local: SyncLocalState = [:]
        for store in stores {
            let kind = store.syncKind
            switch store.syncState() {
            case .records(let records): local[kind] = .records(records)
            case .unreadable: local[kind] = .unreadable
            case .missing:
                if memory.entries.contains(where: { $0.key.kind == kind && $0.value.record.value != nil }) { memory.forget(kind) }
                local[kind] = .records([:])
            }
        }
        return local
    }
}
