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

/// Runs sync over one area, following the order `SyncPlan` documents. Runs and notices never overlap, so nothing else saves
/// memory while one of them waits on the area or iCloud.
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
    private var file: SyncMemoryFile
    /// For tests, which stop or interfere with a run between steps.
    private var step: @Sendable (Step) throws -> Void = { _ in }
    private var approved: Set<SyncID> = []
    private var isRunning = false
    private var isAskedAgain = false
    private var isNoticeDue = false
    private var isOff = false
    /// Goes up when what a run started from no longer holds, and that run ends at its next step.
    private var generation = 0

    /// `stores` are the libraries in `folder`, one per kind. `canApply` is asked before a run makes another Mac's changes to them,
    /// and says no while dictation is in progress or there are unsaved drafts.
    public init(
        folder: URL, stores: [any SyncStore], transport: any SyncTransport, hardwareID: String,
        now: @escaping @Sendable () -> Date = { Date() }, canApply: @escaping @Sendable () async -> Bool = { true }
    ) {
        self.init(
            area: LibraryArea(folder: folder, stores: stores), memoryFolder: folder, transport: transport, hardwareID: hardwareID,
            now: now, canApply: canApply)
    }

    package init(
        area: any SyncArea, memoryFolder: URL, transport: any SyncTransport, hardwareID: String,
        now: @escaping @Sendable () -> Date = { Date() }, canApply: @escaping @Sendable () async -> Bool = { true }
    ) {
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
    /// during one it asks for another, and a run asked for while it reads follows it.
    public func notice(approved: Set<SyncID> = []) async throws {
        guard !isOff else { return }
        self.approved.formUnion(approved)
        isNoticeDue = true
        if isRunning {
            isAskedAgain = true
            return
        }
        isRunning = true
        defer { isRunning = false }
        do { try await takeNotice() } catch { if !isAskedAgain { throw error } }
        if isAskedAgain { _ = try await runWhileAsked() }
    }

    private func runWhileAsked() async throws -> SyncReport {
        var report = SyncReport()
        while isAskedAgain {
            isAskedAgain = false
            do { report = try await run() } catch { if !isAskedAgain { throw error } }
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
            if let local = try await read(&memory, since: started) {
                try file.save(memory.noticing(local, now: now(), approved: approved))
            }
        } catch {
            isNoticeDue = true
            throw error
        }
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
            do { remote = try await transport.fetch() } catch {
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
            guard let result = try await unlessStopped(since: started, { try await area.write(plan, step: step) }) else { return report }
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
