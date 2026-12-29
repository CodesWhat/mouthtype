import AppKit
import Darwin
import Foundation
import IOKit
import MouthtypeCore
import Observation

/// Whether iCloud sync is on. Off when nothing is saved.
enum SyncPreference {
    static let key = "iCloudSync"

    static func isOn(_ defaults: UserDefaults) -> Bool { defaults.bool(forKey: key) }
    static func set(_ isOn: Bool, in defaults: UserDefaults) { defaults.set(isOn, forKey: key) }
}

/// Runs iCloud sync while it's on: builds the transport and the runners, decides when they run and what a failure means.
/// Each start is a `Session` of its own, and whatever wakes up for an ended one does nothing.
@MainActor @Observable final class SyncOwner {
    enum Status: Equatable {
        case off, unavailable, waiting, syncing
        case synced(Date)
        case failed(String)
        case stopped(String)
    }

    private(set) var status = Status.off
    /// From each runner's last report.
    private(set) var held: [SyncKind: SyncHold] = [:]

    static let startDelay = Duration.seconds(5)
    static let interval = Duration.seconds(30 * 60)
    /// After a file or preference event, before looking at what changed.
    static let quietDelay = Duration.seconds(1)
    /// From there to the pass, so it comes 5 s after the last edit.
    static let editDelay = Duration.seconds(4)
    static let putOffDelay = Duration.seconds(30)
    static let retryDelays: [Double] = [30, 120, 600]
    static let busyDelay = 60.0
    static let deletedDelay = 60.0

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let folder: URL
    @ObservationIgnored private let stores: [any SyncStore]
    @ObservationIgnored private let makeStore: @MainActor () -> (any CloudStore)?
    @ObservationIgnored private let hardwareID: @MainActor () -> String?
    @ObservationIgnored private let settings: @MainActor () -> SettingsModel
    @ObservationIgnored private let isFileQueueBusy: @MainActor () -> Bool
    @ObservationIgnored private let appVersion: String
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let librariesChanged: @MainActor (Set<SyncKind>) -> Void
    /// Where wake is posted.
    @ObservationIgnored private let workspaceNotifications: NotificationCenter
    /// For tests, which hold the settings area's reads.
    @ObservationIgnored private let settingsArea: @MainActor (SettingsSync) -> any SyncArea
    @ObservationIgnored private var session: Session?
    /// The last of the calls that turn sync on or off, which never overlap.
    @ObservationIgnored private var lastTurn: Task<Void, Never>?
    @ObservationIgnored private var hasQuit = false

    init(
        defaults: UserDefaults = .standard, folder: URL, stores: [any SyncStore],
        makeStore: @escaping @MainActor () -> (any CloudStore)?, hardwareID: @escaping @MainActor () -> String?,
        settings: @escaping @MainActor () -> SettingsModel, isFileQueueBusy: @escaping @MainActor () -> Bool,
        appVersion: String = AppInfo.version, now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        workspaceNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
        settingsArea: @escaping @MainActor (SettingsSync) -> any SyncArea = { $0 },
        librariesChanged: @escaping @MainActor (Set<SyncKind>) -> Void
    ) {
        self.defaults = defaults
        self.folder = folder
        self.stores = stores
        self.makeStore = makeStore
        self.hardwareID = hardwareID
        self.settings = settings
        self.isFileQueueBusy = isFileQueueBusy
        self.appVersion = appVersion
        self.now = now
        self.sleep = sleep
        self.librariesChanged = librariesChanged
        self.workspaceNotifications = workspaceNotifications
        self.settingsArea = settingsArea
    }

    /// An owner let go without `quit` still closes the folder and ends its timers.
    isolated deinit { session?.stopListening() }

    /// The hash of this is all that sync memory keeps.
    static func hardwareID() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)
        return value?.takeRetainedValue() as? String
    }

    /// No pass or notice is in progress.
    var isIdle: Bool { session.map { $0.pass == nil && $0.noticing == nil } ?? true }

    // MARK: On and off

    /// Run at every launch, sync on or off. The mark is never created or moved back, so an app too old for what's saved still
    /// sees that.
    static func moveReadMark(in defaults: UserDefaults, to appVersion: String = AppInfo.version) {
        if let mark = defaults.string(forKey: SettingsSync.readKey), SettingsSync.isNewer(appVersion, than: mark) {
            defaults.set(appVersion, forKey: SettingsSync.readKey)
        }
    }

    /// At launch. With sync off it does nothing.
    func start() {
        if SyncPreference.isOn(defaults) { begin() }
    }

    /// One lock and one memory cover the libraries, so they have to be together.
    private var areLibrariesInFolder: Bool {
        stores.allSatisfy { $0.url.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path }
    }

    func turnOn() async {
        try? await inTurn { [self] in
            SyncPreference.set(true, in: defaults)
            begin()
        }
    }

    func turnOff() async {
        try? await inTurn { [self] in await end() }
    }

    /// Turns sync off and deletes what's in iCloud. When it throws, sync stays off.
    func deleteFromCloud() async throws {
        try await inTurn { [self] in
            await end()
            guard let store = makeStore() else { throw CloudError.unavailable }
            let transport = CloudTransport(store: store, folder: folder)
            try await resetMemory(transport)
            try await transport.deleteAll()
        }
    }

    /// Stops without waiting, as a run that's cut off is already safe.
    func quit() {
        hasQuit = true
        session?.stopListening()
        session?.pass?.cancel()
        session = nil
    }

    private func inTurn(_ body: @escaping @MainActor () async throws -> Void) async throws {
        let previous = lastTurn
        let task = Task {
            await previous?.value
            try await body()
        }
        lastTurn = Task { _ = await task.result }
        try await task.value
    }

    private func begin() {
        guard session == nil, !hasQuit else { return }
        guard areLibrariesInFolder, let store = makeStore(), let hardwareID = hardwareID() else {
            status = .unavailable
            return
        }
        let transport = CloudTransport(store: store, folder: folder)
        let model = settings()
        let sync = SettingsSync(model: model, isFileQueueBusy: isFileQueueBusy, appVersion: appVersion)
        let mayApply: @MainActor @Sendable () -> Bool = { sync.canApply && !model.isEditingLibrary }
        let libraries = SyncRunner(
            folder: folder, stores: stores, transport: transport, hardwareID: hardwareID, now: now, canApply: { await mayApply() },
            wrote: { [librariesChanged] in await librariesChanged($0) })
        let settingsRunner = SyncRunner(
            area: settingsArea(sync), memoryFolder: folder, transport: transport, hardwareID: hardwareID, now: now,
            canApply: { await mayApply() })
        let session = Session(libraries: libraries, settings: settingsRunner, mayApply: mayApply)
        self.session = session
        status = .waiting
        listen(session)
        session.startTimer = timer(Self.startDelay, session) { [weak self] in self?.trigger(session) }
        session.periodic = Task { [weak self, weak session, sleep] in
            while !Task.isCancelled {
                do { try await sleep(Self.interval) } catch { return }
                guard let session else { return }
                self?.trigger(session)
            }
        }
    }

    /// The preference goes first, and `off` isn't reported until nothing from the session can still write.
    private func end() async {
        SyncPreference.set(false, in: defaults)
        if let session {
            self.session = nil
            session.stopListening()
            await session.libraries.turnOff()
            await session.settings.turnOff()
            session.pass?.cancel()
            await session.pass?.value
            await session.noticing?.value
        }
        held = [:]
        status = .off
    }

    /// Each memory goes, and only then may `sync-cloud.json`: without it, memory would be sent into whatever takes the data's
    /// place. Runners of their own, since one that has run is never used again.
    private func resetMemory(_ transport: CloudTransport) async throws {
        guard areLibrariesInFolder else { throw CloudError.unavailable }
        // Resetting only deletes, so it needs neither this Mac's ID nor the settings model.
        try await SyncRunner(folder: folder, stores: stores, transport: transport, hardwareID: "").reset()
        try await SyncRunner(area: SettingsMemory(), memoryFolder: folder, transport: transport, hardwareID: "").reset()
    }

    /// iCloud's data was deleted somewhere else, and two looks agree.
    private func stop(_ session: Session, _ message: String) {
        session.isStopping = true
        Task {
            try? await inTurn { [self] in
                guard session === self.session else { return }
                await end()
                do {
                    guard let store = makeStore() else { throw CloudError.unavailable }
                    let transport = CloudTransport(store: store, folder: folder)
                    try await resetMemory(transport)
                    try await transport.forget()
                    status = .stopped(message)
                } catch {
                    status = .failed(error.localizedDescription)
                }
            }
        }
    }

    // MARK: When to run

    /// Wake, the app becoming active and the timers. One pass at a time, and a call during it asks for one more.
    func trigger() {
        if let session { trigger(session) }
    }

    private func trigger(_ session: Session) {
        guard session === self.session, !isHeld(session) else { return }
        guard session.pass == nil else {
            session.isAskedAgain = true
            return
        }
        session.pass = Task {
            repeat {
                session.isAskedAgain = false
                await pass(session)
            } while session.isAskedAgain && session === self.session && !isHeld(session)
            session.pass = nil
        }
    }

    private func isHeld(_ session: Session) -> Bool { session.isHeld || session.isStopping }

    private func timer(_ delay: Duration, _ session: Session, _ body: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        Task { [weak self, weak session, sleep] in
            do { try await sleep(delay) } catch { return }
            guard !Task.isCancelled, let session, session === self?.session else { return }
            body()
        }
    }

    // MARK: Local edits

    private func listen(_ session: Session) {
        session.fingerprint = fingerprint()
        watch(session)
        session.observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: nil
        ) { [weak self, weak session] _ in Task { @MainActor in if let session { self?.edited(session) } } }
        session.wakeCenter = workspaceNotifications
        session.wakeObserver = workspaceNotifications.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) {
            [weak self, weak session] _ in Task { @MainActor in if let session { self?.trigger(session) } }
        }
    }

    /// The folder rather than the files, since every save replaces one.
    private func watch(_ session: Session) {
        session.watch?.cancel()
        session.watch = nil
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let descriptor = open(folder.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .delete, .rename, .revoke], queue: .main)
        source.setEventHandler { [weak self, weak session] in MainActor.assumeIsolated { if let session { self?.edited(session) } } }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        session.watch = source
        session.watched = Self.inode(descriptor)
    }

    private func rewatchIfReplaced(_ session: Session) {
        var info = stat()
        if session.watch == nil || stat(folder.path, &info) != 0 || info.st_ino != session.watched { watch(session) }
    }

    private static func inode(_ descriptor: Int32) -> ino_t {
        var info = stat()
        return fstat(descriptor, &info) == 0 ? info.st_ino : 0
    }

    private func edited(_ session: Session) {
        guard session === self.session else { return }
        rewatchIfReplaced(session)
        session.quiet?.cancel()
        session.quiet = timer(Self.quietDelay, session) { [weak self] in self?.compare(session) }
    }

    /// History, counters and sync's own memory cause events too, so only a change to what's synced counts.
    private func compare(_ session: Session) {
        let found = fingerprint()
        guard found != session.fingerprint else { return }
        session.fingerprint = found
        _ = notice(session)
        session.editPass?.cancel()
        session.editPass = timer(Self.editDelay, session) { [weak self] in self?.trigger(session) }
    }

    private struct Fingerprint: Equatable {
        var files: [[Int]]
        var settings: [SettingsValue?]
        var styles: [Data?]
    }

    private func fingerprint() -> Fingerprint {
        let files = stores.map { store -> [Int] in
            var info = stat()
            guard stat(store.url.path, &info) == 0 else { return [] }
            return [Int(info.st_ino), Int(info.st_size), info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
        }
        return Fingerprint(
            files: files, settings: SettingsSync.settings.map { $0.read(defaults) },
            styles: [AppCleanupStyles.preferenceKey, StyleContexts.preferenceKey].map { defaults.data(forKey: $0) })
    }

    // MARK: Running

    /// Takes edits into both memories, one call at a time: two at once on an idle runner would start a run with iCloud.
    private func notice(_ session: Session) -> Task<Void, Never> {
        session.isNoticeDue = true
        if let noticing = session.noticing { return noticing }
        let task = Task {
            while session.isNoticeDue, session === self.session {
                session.isNoticeDue = false
                await call(session, isLibrary: true) { try await $0.noticeAndReport() }
                await call(session, isLibrary: false) { try await $0.noticeAndReport() }
            }
            session.noticing = nil
        }
        session.noticing = task
        return task
    }

    /// Returns the CloudError the call ran into, if it did.
    @discardableResult
    private func call(
        _ session: Session, isLibrary: Bool, _ body: @Sendable (SyncRunner) async throws -> SyncReport?
    ) async -> CloudError? {
        let runner = isLibrary ? session.libraries : session.settings
        var outcome = Outcome(isLibrary: isLibrary)
        do { outcome.report = try await body(runner) } catch { outcome.error = error }
        guard session === self.session, outcome.report != nil || outcome.error != nil, !(outcome.error is CancellationError) else {
            return nil
        }
        // A pass weighs everything at its end.
        if session.pass == nil { settle([outcome], session, isPass: false) } else { session.found.append(outcome) }
        return outcome.error as? CloudError ?? outcome.report?.sendFailure
    }

    private func pass(_ session: Session) async {
        status = .syncing
        rewatchIfReplaced(session)
        await notice(session).value
        if !session.found.contains(where: { $0.error is CloudError || $0.report?.sendFailure != nil }) {
            for isLibrary in [true, false] {
                guard session === self.session else { return }
                if await call(session, isLibrary: isLibrary, { try await $0.sync() }) != nil { break }
            }
        }
        // A notice that was already under way may have done a run that was asked for here.
        await session.noticing?.value
        guard session === self.session else { return }
        let found = session.found
        session.found = []
        settle(found, session, isPass: true)
    }

    private func settle(_ outcomes: [Outcome], _ session: Session, isPass: Bool) {
        var reports: [Bool: SyncReport] = [:]
        for outcome in outcomes {
            guard let report = outcome.report else { continue }
            reports[outcome.isLibrary] = report
            let kinds = Set(stores.map(\.syncKind))
            held = held.filter { kinds.contains($0.key) != outcome.isLibrary }.merging(report.held) { $1 }
        }
        let errors = outcomes.compactMap { $0.error ?? $0.report?.sendFailure }
        let cloud = errors.compactMap { $0 as? CloudError }
        let isUnfinished = reports.values.contains { !$0.unsent.isEmpty || $0.isStale }
        let isPutOff = reports.values.contains(where: \.isPutOff)

        if let error = cloud.first(where: { $0 == .deletedElsewhere }) {
            session.deletions += 1
            status = .failed(error.localizedDescription)
            if session.deletions > 1 { return stop(session, error.localizedDescription) }
            return wait(Self.deletedDelay, session, holding: true)
        }
        if !errors.isEmpty || reports.count == 2 { session.deletions = 0 }

        if let error = errors.first {
            status = .failed(error.localizedDescription)
        } else if isUnfinished || isPutOff {
            status = .waiting
        } else if isPass, reports.count == 2 {
            status = .synced(now())
        }

        let busy = cloud.compactMap { if case .busy(let after) = $0 { after ?? Self.busyDelay } else { nil } }.first
        if let busy {
            wait(busy, session, holding: true)
        } else if cloud.contains(where: Self.isWorthRetrying) || cloud.isEmpty && isUnfinished {
            // One already waiting stands, so an extra trigger doesn't use up the next.
            if session.retry == nil, session.retries < Self.retryDelays.count {
                wait(Self.retryDelays[session.retries], session, holding: false)
                session.retries += 1
            }
        } else if errors.isEmpty, isPass, reports.count == 2 {
            session.retries = 0
            session.isHeld = false
            session.retry?.cancel()
            session.retry = nil
        }

        if isPutOff {
            pollUntilItMayApply(session)
        } else if reports.count == 2 {
            session.poll?.cancel()
            session.poll = nil
        }
    }

    private static func isWorthRetrying(_ error: CloudError) -> Bool {
        switch error {
        case .offline, .conflict, .tooManyAtOnce, .other: true
        default: false
        }
    }

    private func wait(_ seconds: Double, _ session: Session, holding: Bool) {
        session.retry?.cancel()
        session.isHeld = holding
        session.retry = timer(.seconds(seconds), session) { [weak self] in
            session.retry = nil
            session.isHeld = false
            self?.trigger(session)
        }
    }

    /// Checked here alone, with no call to iCloud until a pass could make the changes.
    private func pollUntilItMayApply(_ session: Session) {
        guard session.poll == nil else { return }
        session.poll = Task { [weak self, sleep] in
            while !Task.isCancelled {
                do { try await sleep(Self.putOffDelay) } catch { return }
                guard let self, session === self.session else { return }
                if session.mayApply() {
                    session.poll = nil
                    return trigger(session)
                }
            }
        }
    }

    private struct Outcome {
        let isLibrary: Bool
        var report: SyncReport?
        var error: (any Error)?
    }

    /// Everything that lives from one start to the next stop.
    @MainActor private final class Session {
        let libraries: SyncRunner
        let settings: SyncRunner
        let mayApply: @MainActor () -> Bool
        var pass: Task<Void, Never>?
        var isAskedAgain = false
        var noticing: Task<Void, Never>?
        var isNoticeDue = false
        /// What the pass in progress has found.
        var found: [Outcome] = []
        var startTimer, periodic, quiet, editPass, retry, poll: Task<Void, Never>?
        var retries = 0
        /// How many looks in a row found the data deleted.
        var deletions = 0
        /// No pass until the retry timer ends it. A date would move with the Mac's clock.
        var isHeld = false
        var isStopping = false
        var fingerprint: Fingerprint?
        var watch: (any DispatchSourceFileSystemObject)?
        var watched: ino_t = 0
        var observer: (any NSObjectProtocol)?
        var wakeCenter: NotificationCenter?
        var wakeObserver: (any NSObjectProtocol)?

        init(libraries: SyncRunner, settings: SyncRunner, mayApply: @escaping @MainActor () -> Bool) {
            self.libraries = libraries
            self.settings = settings
            self.mayApply = mayApply
        }

        func stopListening() {
            for task in [startTimer, periodic, quiet, editPass, retry, poll] { task?.cancel() }
            watch?.cancel()
            watch = nil
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            if let wakeObserver { wakeCenter?.removeObserver(wakeObserver) }
            wakeObserver = nil
        }
    }
}

/// Stands in for `SettingsSync` to delete the settings memory. It's only ever reset.
private struct SettingsMemory: SyncArea {
    var memoryFileName: String { SettingsSync.fileName }

    nonisolated(nonsending) func read(_ memory: SyncMemory, step: @Sendable (SyncRunner.Step) throws -> Void) async throws -> SyncLocalState? { [:] }

    nonisolated(nonsending) func write(_ plan: SyncPlan, step: @Sendable (SyncRunner.Step) throws -> Void) async throws -> SyncWriteResult { .wrote([]) }

    func discardMarkers(after deleteMemory: () throws -> Void) throws { try deleteMemory() }
}
