import AppKit
import Foundation
import MouthtypeCore
import Observation

/// The data behind the Stats and Records pages. Everything is rebuilt from the dictation log (nothing is stored), with
/// secure-field takes already excluded by the store query.
///
/// While active (window open on the Stats or Records page) the store is observed, so a finished take updates the numbers
/// without a reopen. Closing the window or leaving both pages stops the observation. The statistics are worked out on the
/// database reader queue or a detached task, never on the main thread. The observation's first value is the initial
/// read, so activating starts no second read. A result that finishes after a deactivate, or after a newer one was
/// applied, is dropped. The date-dependent numbers (today, this week, the daily window, streaks) are recomputed at local
/// midnight and on a day, clock, time zone or wake change.
@MainActor @Observable final class StatsModel {
    @ObservationIgnored var store: TranscriptStore? {
        didSet {
            guard store !== oldValue else { return }
            watchInputs()
            if isActive { observe() }
        }
    }
    @ObservationIgnored private(set) var isActive: Bool
    @ObservationIgnored private var observation: TakesObservation?
    /// Bumped on every deactivate. A reload that started under an older value is dropped when it finishes.
    @ObservationIgnored private var lifecycleGeneration = 0
    /// Bumped on every `observe()`, so a callback from a replaced observation that was already queued is dropped.
    @ObservationIgnored private var observationGeneration = 0
    @ObservationIgnored private var rolloverTask: Task<Void, Never>?
    @ObservationIgnored private var rolloverObservers: [(NotificationCenter, NSObjectProtocol)] = []
    /// Tickets for results: a result applies only if no newer one has been applied.
    @ObservationIgnored private var issued = 0
    @ObservationIgnored private var applied = 0
    /// The model's clock and zone. Replaceable so a test can cross midnight.
    @ObservationIgnored var now: @Sendable () -> Date = { Date() }
    /// Read afresh for every query and midnight schedule, so a time zone change takes effect on the next refresh.
    @ObservationIgnored var timeZoneProvider: @Sendable () -> TimeZone = { TimeZone.autoupdatingCurrent }
    /// Waits out a delay. Replaceable so a test doesn't wait for real midnight.
    @ObservationIgnored var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    /// The off-main read behind `load()`. Replaceable so a test can make it slow.
    @ObservationIgnored var fetch: @Sendable (TranscriptStore, Date, TimeZone) throws -> StatsSnapshot
    /// Starts the store observation. Replaceable so a test can make it fail.
    @ObservationIgnored var startObservation:
        (
            TranscriptStore, TimeZone, @escaping @Sendable () -> Date,
            @escaping @Sendable (Error) -> Void,
            @escaping @Sendable (StatsSnapshot) -> Void
        ) -> TakesObservation?
    /// Where the accepted typing speed lives. The time-saved numbers compare against it.
    @ObservationIgnored let defaults: UserDefaults
    /// The typing calibration card's model. Accepting or resetting a result re-reads the numbers at the new speed.
    @ObservationIgnored private(set) var calibration: TypingCalibrationModel!
    /// The trophy shelf's model. It re-evaluates whenever a new snapshot arrives, off the main thread.
    @ObservationIgnored let achievements: AchievementModel
    @ObservationIgnored private var achievementTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var counterObserver: NSObjectProtocol?
    @ObservationIgnored private nonisolated(unsafe) var inputsObserver: NSObjectProtocol?
    /// Trophies are only looked at once Stats has been on screen, so showing the numbers on Home can't raise a trophy toast.
    @ObservationIgnored private var trophiesDeferred = false
    @ObservationIgnored private var statsWasShown = false
    /// Nil until the first load finishes.
    private(set) var snapshot: StatsSnapshot?
    private(set) var error: String?

    init(store: TranscriptStore? = nil, observing: Bool = true, defaults: UserDefaults = .standard) {
        self.isActive = observing
        self.store = store
        self.defaults = defaults
        achievements = AchievementModel(defaults: defaults)
        // The speed is read for every query, so an accepted result reaches the next read without rebuilding the closures.
        // UserDefaults reads are thread-safe, but the class isn't marked Sendable.
        nonisolated(unsafe) let shared = defaults
        fetch = { store, now, zone in
            try store.statsSnapshot(now: now, timeZone: zone, typingWPM: TypingBaselinePreference.current(shared))
        }
        startObservation = { store, zone, clock, onError, onChange in
            store.observeStats(
                typingWPM: TypingBaselinePreference.current(shared), timeZone: zone, now: clock, onError: onError,
                onChange: onChange)
        }
        calibration = TypingCalibrationModel(defaults: defaults, onAccepted: { [weak self] in self?.typingBaselineChanged() })
        counterObserver = NotificationCenter.default.addObserver(
            forName: .achievementCounterChanged, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.countersChanged() } }
        watchInputs()
        if observing { observe() }
    }

    /// Listens for store writes that change what the achievements read. The store can arrive after init, so this re-points the
    /// listener at whichever store is current.
    private func watchInputs() {
        if let inputsObserver { NotificationCenter.default.removeObserver(inputsObserver) }
        inputsObserver = nil
        guard let store else { return }
        inputsObserver = NotificationCenter.default.addObserver(
            forName: TranscriptStore.achievementInputsChanged, object: store, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.countersChanged() } }
    }

    isolated deinit {
        observation?.cancel()
        rolloverTask?.cancel()
        achievementTask?.cancel()
        if let counterObserver { NotificationCenter.default.removeObserver(counterObserver) }
        if let inputsObserver { NotificationCenter.default.removeObserver(inputsObserver) }
        removeRolloverObservers()
    }

    /// Watches the store while a page that shows numbers is up: Stats, or Home for its side panel. Elsewhere it stops.
    func follow(_ page: SettingsPage) {
        switch page {
        case .stats:
            // Only the evaluation Home held back runs here. Another one would drop the NEW tags the shelf is still showing.
            let held = trophiesDeferred
            trophiesDeferred = false
            statsWasShown = true
            if isActive {
                if held, let snapshot { refreshAchievements(snapshot) }
            } else {
                activate()
            }
        case .home:
            if !statsWasShown { trophiesDeferred = true }
            activate()
        default:
            deactivate()
        }
    }

    /// Starts watching the store. Delivers the current numbers right away, so a reopened page begins from a fresh read.
    func activate() {
        guard !isActive else { return }
        isActive = true
        observe()
    }

    /// Stops watching the store and drops any read in flight.
    func deactivate() {
        guard isActive else { return }
        isActive = false
        observation?.cancel()
        observation = nil
        rolloverTask?.cancel()
        rolloverTask = nil
        removeRolloverObservers()
        lifecycleGeneration += 1
    }

    /// Reads and computes off the main thread, then applies unless the model was deactivated meanwhile.
    func load() async {
        guard let store else { apply(nil, failure: "Stats are unavailable."); return }
        let read = fetch
        let (instant, zone) = (now(), timeZoneProvider())
        let generation = lifecycleGeneration
        issued += 1
        let ticket = issued
        do {
            let snapshot = try await OffPool.run { try read(store, instant, zone) }
            guard generation == lifecycleGeneration, ticket > applied, !Task.isCancelled else { return }
            applied = ticket
            apply(snapshot, failure: nil)
        } catch {
            guard generation == lifecycleGeneration, ticket > applied, !Task.isCancelled else { return }
            applied = ticket
            apply(nil, failure: error.localizedDescription)
        }
    }

    /// The accepted typing speed changed: re-read at the new speed. An observing model restarts its observation, which reads
    /// at once. One that isn't observing (the page is closed) just loads when it has a store, so the next open is current.
    func typingBaselineChanged() {
        guard store != nil else { return }
        if isActive { observe() } else { Task { await load() } }
    }

    private func observe() {
        observation?.cancel()
        observation = nil
        rolloverTask?.cancel()
        rolloverTask = nil
        removeRolloverObservers()
        guard let store else {
            if isActive { apply(nil, failure: "Stats are unavailable.") }
            return
        }
        observationGeneration += 1
        let observationID = observationGeneration
        let generation = lifecycleGeneration
        let clock = now
        scheduleRollover()
        observation = startObservation(
            store, timeZoneProvider(), clock,
            { [weak self] error in
                Log.app.error("stats observation failed: \(error.localizedDescription, privacy: .public)")
                let message = error.localizedDescription
                MainActor.assumeIsolated {
                    guard let self, self.isActive, generation == self.lifecycleGeneration,
                        observationID == self.observationGeneration
                    else { return }
                    self.apply(nil, failure: message)
                }
            },
            { [weak self] snapshot in
                MainActor.assumeIsolated {
                    guard let self, self.isActive, generation == self.lifecycleGeneration,
                        observationID == self.observationGeneration
                    else { return }
                    // Newer than any read already in flight, so a slower earlier one can't overwrite it.
                    self.issued += 1
                    self.applied = self.issued
                    self.apply(snapshot, failure: nil)
                }
            })
    }

    private func apply(_ snapshot: StatsSnapshot?, failure: String?) {
        self.snapshot = snapshot
        error = failure
        if let snapshot { refreshAchievements(snapshot) }
    }

    /// Turns trophies on or off. Turning them on evaluates the snapshot already on screen.
    func setAchievementsEnabled(_ value: Bool) {
        achievements.setEnabled(value)
        if value, let snapshot { refreshAchievements(snapshot) }
    }

    /// A local action counter went up (a voice edit or a transform), or a write changed what the achievements read. Looks again at the snapshot already loaded; with none
    /// loaded yet, the first load will.
    func countersChanged() {
        if let snapshot { refreshAchievements(snapshot) }
    }

    private func refreshAchievements(_ snapshot: StatsSnapshot) {
        guard achievements.isEnabled, !trophiesDeferred, let store else { return }
        achievementTask?.cancel()
        let (instant, zone) = (now(), timeZoneProvider())
        let revision = store.inputsRevision
        achievementTask = Task { [achievements] in
            await achievements.refresh(snapshot: snapshot, now: instant, timeZone: zone, revision: revision) { calibrated in
                try store.achievementExtras(calibrated: calibrated)
            }
        }
    }

    // MARK: Day rollover

    /// Restarts the observation, which re-reads at once with the current date.
    private func refreshForNewDay() {
        guard isActive, store != nil else { return }
        observe()
    }

    private func removeRolloverObservers() {
        for (center, token) in rolloverObservers { center.removeObserver(token) }
        rolloverObservers = []
    }

    /// Waits for the next local midnight, then refreshes, and repeats. A day change, clock change, time zone change or
    /// wake from sleep refreshes too.
    private func scheduleRollover() {
        let refresh: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshForNewDay() }
        }
        let center = NotificationCenter.default
        for name in [Notification.Name.NSCalendarDayChanged, .NSSystemClockDidChange, .NSSystemTimeZoneDidChange] {
            rolloverObservers.append((center, center.addObserver(forName: name, object: nil, queue: .main, using: refresh)))
        }
        let workspace = NSWorkspace.shared.notificationCenter
        rolloverObservers.append(
            (
                workspace,
                workspace.addObserver(
                    forName: NSWorkspace.didWakeNotification, object: nil, queue: .main, using: refresh)
            ))

        rolloverTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let step = self?.untilNextMidnight() else { return }
                do { try await step.sleep(step.delay) } catch { return }
                guard !Task.isCancelled, let self, self.isActive else { return }
                self.refreshForNewDay()
                return  // refreshForNewDay re-observes, which schedules the next midnight
            }
        }
    }

    private func untilNextMidnight() -> (delay: Duration, sleep: @Sendable (Duration) async throws -> Void) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZoneProvider()
        let current = now()
        let midnight =
            calendar.nextDate(
                after: current, matching: DateComponents(hour: 0, minute: 0, second: 0),
                matchingPolicy: .nextTime) ?? current.addingTimeInterval(3_600)
        return (.seconds(max(1, midnight.timeIntervalSince(current))), sleep)
    }
}
