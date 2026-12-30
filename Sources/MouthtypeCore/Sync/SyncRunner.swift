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
    /// Why the send failed, when iCloud said.
    public var sendFailure: CloudError?
    /// There were changes to make here and the check said not now.
    public var isPutOff = false
    /// The libraries kept changing, so it's left for the next run.
    public var isStale = false
}

/// Runs sync over one area, following the order `SyncPlan` documents. Runs and notices never overlap, so nothing else saves
/// memory while one of them waits on the area. The one exception is while a run waits on iCloud: a notice is taken in then, and
/// the run waits for it before it reads memory again.
public actor SyncRunner {
    public static let retryLimit = 3

    /// Where a run has got to.
    package enum Step: Equatable, Sendable {
        /// A lost library holds what memory held again, and its marker is still there.
        case putBack(SyncKind)
        case savedBeforeWriting
        case wrote(SyncKind)
        case savedAfterWriting, sent, savedAfterSending
    }

    private var area: any SyncArea
    private let transport: any SyncTransport
    private let now: @Sendable () -> Date
    private let canApply: @Sendable () async -> Bool
    private let wrote: @Sendable (Set<SyncKind>) async -> Void
    private var file: SyncMemoryFile
    /// For tests, which stop or interfere with a run between steps.
    private var step: @Sendable (Step) throws -> Void = { _ in }
    private var approved: Set<SyncID> = []
    private var isRunning = false
    private var isAskedAgain = false
    private var isNoticeDue = false
    private var isOff = false
    /// The run is waiting on `fetch` or `send`, the only time a notice may be taken in during it.
    private var isWaiting = false
    private var waitingNotice: Task<Void, Never>?
    /// Goes up when what a run started from no longer holds, and that run ends at its next step.
    private var generation = 0

    /// `stores` are the libraries in `folder`, one per kind. `canApply` is asked before a run makes another Mac's changes to them,
    /// and says no while dictation is in progress or there are unsaved drafts. `wrote` is told the kinds a run set out to write as
    /// soon as the writing ends, however it ends, so what shows a library can read it again before anything saves over it.
    public init(
        folder: URL, stores: [any SyncStore], transport: any SyncTransport, hardwareID: String,
        now: @escaping @Sendable () -> Date = { Date() }, canApply: @escaping @Sendable () async -> Bool = { true },
        wrote: @escaping @Sendable (Set<SyncKind>) async -> Void = { _ in }
    ) {
        self.init(
            area: LibraryArea(folder: folder, stores: stores), memoryFolder: folder, transport: transport, hardwareID: hardwareID,
            now: now, canApply: canApply, wrote: wrote)
    }

    package init(
        area: any SyncArea, memoryFolder: URL, transport: any SyncTransport, hardwareID: String,
        now: @escaping @Sendable () -> Date = { Date() }, canApply: @escaping @Sendable () async -> Bool = { true },
        wrote: @escaping @Sendable (Set<SyncKind>) async -> Void = { _ in }
    ) {
        self.wrote = wrote
        self.area = area
        self.transport = transport
        self.now = now
        self.canApply = canApply
        file = SyncMemoryFile(folder: memoryFolder, hardwareID: hardwareID, fileName: area.memoryFileName)
    }

    func onStep(_ step: @escaping @Sendable (Step) throws -> Void) { self.step = step }

    func wait(forLock limit: Duration) {
        guard var libraries = area as? LibraryArea else { return }
        libraries.lockWait = limit
        area = libraries
    }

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
        isAskedAgain = true
        return try await runWhileAsked()
    }

    /// Takes in what's changed here without iCloud, so an edit keeps its time while there's no connection. It counts as a run:
    /// during one it asks for another, and a run asked for while it reads follows it. While a run waits on iCloud it's also taken
    /// in at once.
    public func notice(approved: Set<SyncID> = []) async throws { _ = try await noticeAndReport(approved: approved) }

    /// `notice`, with the report of a run that followed it, or nil when none did. A `sync()` called while this one read
    /// returned nil, and this is the only place its report goes.
    public func noticeAndReport(approved: Set<SyncID> = []) async throws -> SyncReport? {
        guard !isOff else { return nil }
        self.approved.formUnion(approved)
        isNoticeDue = true
        if isRunning {
            isAskedAgain = true
            // One already being taken in goes round again for this call, so it isn't waited for here.
            if isWaiting, waitingNotice == nil {
                takeWaitingNotice()
                await waitingNotice?.value
            }
            return nil
        }
        isRunning = true
        defer { isRunning = false }
        do { try await takeNotice() } catch { if !isAskedAgain { throw error } }
        return isAskedAgain ? try await runWhileAsked() : nil
    }

    private func runWhileAsked() async throws -> SyncReport {
        var report = SyncReport()
        while isAskedAgain {
            isAskedAgain = false
            do {
                report = try await run()
                // After iCloud fails, when to go again is the caller's to say: at once could skip a wait it means to make. A notice
                // that's due stays due.
                if report.sendFailure != nil { isAskedAgain = false }
            } catch {
                if error is CloudError { isAskedAgain = false }
                if !isAskedAgain { throw error }
            }
        }
        return report
    }

    private func takeNotice() async throws {
        guard isNoticeDue else { return }
        let started = generation
        // Cleared first, so one that comes while this one reads is still due after it.
        isNoticeDue = false
        do {
            var memory = try file.load()
            // Taken before the read, which can wait for the library lock while another Mac makes a later edit. Not taken in
            // `notice()`, or a retry would date a newer edit with an old time.
            let readAt = now()
            if let local = try await read(&memory, since: started) {
                try file.save(memory.noticing(local, now: readAt, approved: approved))
            }
        } catch {
            isNoticeDue = true
            throw error
        }
    }

    /// Takes in what's due while the run waits, so an edit made during a slow fetch or send keeps its own time. It stays due for
    /// the next trip to iCloud too, which also reports what fails here.
    private func takeWaitingNotice() {
        let started = generation
        waitingNotice = Task {
            while isWaiting, isNoticeDue {
                do { try await takeNotice() } catch { break }
            }
            if generation == started { isNoticeDue = true }
            waitingNotice = nil
        }
    }

    /// Waits on iCloud, and then for any notice taken in meanwhile, so memory is never saved over from an older copy.
    private func waitingOnCloud<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        isWaiting = true
        if isNoticeDue { takeWaitingNotice() }
        let result: Result<T, any Error>
        do { result = .success(try await body()) } catch { result = .failure(error) }
        isWaiting = false
        await waitingNotice?.value
        return try result.get()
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
        try area.discardMarkers { try file.delete() }
    }

    /// Forgets one kind, so its next sync is a first one: it only adds, and what iCloud has of it comes back. An edit of
    /// that kind which hasn't been sent can lose to iCloud's copy. The other kinds keep their memory and what's waiting in it.
    public func forget(_ kind: SyncKind) throws {
        guard !isOff, FileManager.default.fileExists(atPath: file.url.path) else { return }
        // Whatever was read before this is stale.
        generation += 1
        approved = approved.filter { $0.kind != kind }
        var memory = try file.load()
        memory.forget(kind)
        try file.save(memory)
    }

    private func endRun() {
        generation += 1
        isAskedAgain = false
        isNoticeDue = false
        approved = []
    }

    private func run() async throws -> SyncReport {
        let started = generation
        var report = SyncReport()
        for _ in 0...Self.retryLimit {
            guard !isOff, generation == started else { return report }
            // A notice that's due is taken in before every trip to iCloud, retries too, so a fetch that waits or fails can't leave
            // the edit to be timed after what happened elsewhere meanwhile.
            try await takeNotice()
            guard !isOff, generation == started else { return report }
            let remote: [SyncID: SyncRecord]
            do { remote = try await waitingOnCloud { try await transport.fetch() } } catch {
                guard generation == started else { return report }
                throw error
            }
            guard generation == started else { return report }
            let mayApply = await canApply()
            guard generation == started else { return report }

            let approved = self.approved
            var memory = try file.load(remote: remote)
            guard let local = try await read(&memory, remote: remote, since: started) else { return report }
            let plan = SyncMerge.merge(memory: memory, local: local, remote: remote, now: now(), approved: approved)
            report.held = plan.held
            if !plan.writes.isEmpty, !mayApply {
                try file.save(plan.dropped(local, now: now()))
                report.isPutOff = true
                return report
            }
            try file.save(plan.beforeWriting, beforeSending: true)
            try step(.savedBeforeWriting)
            let writing: Result<SyncWriteResult?, any Error>
            do { writing = .success(try await unlessStopped(since: started, { try await area.write(plan, step: step) })) } catch {
                writing = .failure(error)
            }
            // Even after a throw or a turn off, since a library may have been written by then.
            if !plan.writes.isEmpty { await wrote(Set(plan.writes.map(\.id.kind))) }
            guard let result = try writing.get(), generation == started else { return report }
            let verified: Set<SyncID>
            switch result {
            case .stale(let reread):
                try file.save(plan.dropped(reread, now: now()))
                continue
            case .wrote(let written): verified = written
            }
            try file.save(plan.afterWriting(verified: verified))
            try step(.savedAfterWriting)
            report.applied = verified
            report.refused = Set(plan.writes.map(\.id)).subtracting(verified)
            self.approved.subtract(approved)

            var accepted: Set<SyncID> = []
            var sendError: String?
            if !plan.sends.isEmpty {
                do { accepted = try await waitingOnCloud { try await transport.send(plan.sends) } } catch {
                    sendError = error.localizedDescription
                    report.sendFailure = error as? CloudError
                }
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

    /// What the area holds, with `memory` started over when it was about stores erased since. Nil when the run was stopped.
    private func read(_ memory: inout SyncMemory, remote: [SyncID: SyncRecord] = [:], since started: Int) async throws -> SyncLocalState? {
        while true {
            let current = memory
            guard let local = try await unlessStopped(since: started, { try await area.read(current, step: step) }) else { return nil }
            if let local { return local }
            try file.delete()
            memory = try file.load(remote: remote)
        }
    }

    /// Nil when the run was turned off or reset while `body` waited, so it saves and reports nothing more.
    private func unlessStopped<T: Sendable>(since started: Int, _ body: () async throws -> T) async throws -> T? {
        let result: T
        do { result = try await body() } catch {
            guard generation == started else { return nil }
            throw error
        }
        return generation == started ? result : nil
    }
}
