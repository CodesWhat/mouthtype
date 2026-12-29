import Foundation
import Observation

@MainActor enum UpdateActivity: Equatable {
    case starting, idle, recording, processing, recovering, fileTranscription, selectionCleanup

    static func resolve(phase: DictationController.Phase?, recovering: Bool, transcribingFile: Bool = false, editingSelection: Bool = false) -> Self {
        if recovering { return .recovering }
        if editingSelection { return .selectionCleanup }
        if transcribingFile { return .fileTranscription }
        switch phase {
        case .recording: return .recording
        case .processing: return .processing
        case .idle: return .idle
        case nil: return .starting
        }
    }
}

/// What only installing waits for, since it restarts the app and the file list is only in memory. Checking and
/// downloading go ahead meanwhile.
struct UpdateInstallHold: Equatable {
    var waitingFiles = false
    var unsavedTranscripts = false
    /// Text in the Scratchpad, or a take on its way there.
    var scratchpad = false
    /// A meeting that is starting or recording.
    var meeting = false
    var unsavedNames = false

    /// What the user has to do before the install can go. Nil when nothing holds it.
    var advice: String? {
        // The sheet the names are in is on top, so their line comes first and takes the place of the files line.
        let names = unsavedNames ? "Save or close the speaker names before the update installs." : nil
        let pad = scratchpad ? "Copy what you need from the Scratchpad and clear it before the update installs." : nil
        let call = meeting ? "Stop the meeting recording before the update installs." : nil
        let lines = [names, call, unsavedNames ? nil : filesAdvice, pad].compactMap { $0 }
        return lines.isEmpty ? nil : lines.joined(separator: " ")
    }

    private var filesAdvice: String? {
        switch (waitingFiles, unsavedTranscripts) {
        case (true, true): "Finish or remove the waiting files, and copy or save the transcripts, before the update installs."
        case (true, false): "Finish or remove the waiting files before the update installs."
        case (false, true): "Copy or save the transcripts before the update installs."
        case (false, false): nil
        }
    }
}

enum UpdateLaunchPolicy {
    static func allows(arguments: [String], bundleURL: URL, info: [String: Any]) -> Bool {
        guard arguments.count == 1, bundleURL.pathExtension == "app",
            info["SUFeedURL"] as? String == "https://mouthtype.app/updates/appcast.xml",
            let publicKey = info["SUPublicEDKey"] as? String,
            Data(base64Encoded: publicKey)?.count == 32
        else { return false }
        return true
    }
}

@MainActor protocol UpdateDriverDelegate: AnyObject {
    func mayCheckForUpdates() throws
    func postponeInstallation(_ install: @escaping () -> Void) -> Bool
    func updateAvailable()
    func installWillProceed()
    func updateWillRelaunch()
    func updateFinished(error: Error?)
}

@MainActor protocol UpdateDriving: AnyObject {
    var delegate: (any UpdateDriverDelegate)? { get set }
    var onChange: (() -> Void)? { get set }
    var canCheckForUpdates: Bool { get }
    var automaticallyChecksForUpdates: Bool { get set }
    func start() throws
    func checkForUpdates()
}

@MainActor @Observable final class AppUpdater: UpdateDriverDelegate {
    private let driver: (any UpdateDriving)?
    private let activity: () -> UpdateActivity
    private let installHold: () -> UpdateInstallHold
    private var requestedStart = false
    private var observing = false
    private var started = false
    private var pendingInstall: (() -> Void)?
    /// A quit is being asked about or carried out, so no install starts: it would ask for a second quit.
    private var quitting = false
    private var driverCanCheck = false
    private var currentActivity = UpdateActivity.starting
    private(set) var blocksNewWork = false
    /// The quit Sparkle asked for was cancelled. Its installer keeps waiting and finishes the update on the next quit.
    private(set) var installDeferred = false
    private(set) var hasUpdate = false
    private(set) var automaticallyChecksForUpdates = false
    private(set) var errorMessage: String?

    init(
        driver: (any UpdateDriving)?, activity: @escaping () -> UpdateActivity,
        installHold: @escaping () -> UpdateInstallHold = { UpdateInstallHold() }
    ) {
        self.driver = driver
        self.activity = activity
        self.installHold = installHold
        driver?.delegate = self
        driver?.onChange = { [weak self] in self?.refreshDriver() }
        refreshActivity()
        refreshDriver()
    }

    var isAvailable: Bool { driver != nil }
    /// Checking and downloading wait only for work that is running.
    private var mayCheck: Bool { activity() == .idle }
    /// Installing also waits for files still to be transcribed and for transcripts that would be lost.
    private var mayInstall: Bool { mayCheck && installHold() == UpdateInstallHold() }
    var canCheckForUpdates: Bool {
        driver != nil && currentActivity == .idle && !blocksNewWork && pendingInstall == nil && (!started || driverCanCheck)
    }
    /// Only an install that is under way refuses a quit during work. A pending one doesn't: the quit preserves dictation as
    /// any other does, and Sparkle's waiting installer installs once the app has exited, without reopening it.
    var allowsTermination: Bool { !blocksNewWork || activity() == .idle }
    var statusText: String {
        guard isAvailable else { return "Updates are available in installed Mouthtype releases." }
        if blocksNewWork { return "Installing the update. Mouthtype will reopen when it is ready." }
        if installDeferred { return "The update is ready. It installs the next time you quit Mouthtype, which then reopens." }
        if pendingInstall != nil {
            if currentActivity == .idle, let advice = installHold().advice { return advice }
            return "Waiting for dictation, recovery and file transcription to finish before installing."
        }
        if currentActivity != .idle { return "Updates wait until dictation, recovery and file transcription are finished." }
        if hasUpdate { return "An update is available. Review it when you are ready." }
        if let errorMessage { return errorMessage }
        if started, !driverCanCheck { return "An update check is already in progress." }
        return "You choose when to download and install updates."
    }

    func start() {
        guard driver != nil else { return }
        requestedStart = !started
        if !observing { observing = true; observeActivity() }
        refreshActivity()
    }

    func quitBegan() { quitting = true }

    /// The quit was cancelled or failed, so a pending install may go. On a later turn, so the quit is answered before an
    /// install asks for another one.
    func quitWasCancelled() {
        quitting = false
        Task { [weak self] in self?.refreshActivity() }
    }

    func refreshActivity() {
        applyActivity(activity())
    }

    private func applyActivity(_ value: UpdateActivity) {
        currentActivity = value
        if requestedStart, !started, currentActivity == .idle, !blocksNewWork { requestedStart = false; startDriver() }
        if !quitting, currentActivity == .idle, let install = pendingInstall, installHold() == UpdateInstallHold() {
            pendingInstall = nil
            blocksNewWork = true
            install()
        }
    }

    private func observeActivity() {
        var snapshot = UpdateActivity.starting
        withObservationTracking {
            snapshot = activity()
            // Watched too, so a held install goes by itself once the file list allows it.
            _ = installHold()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeActivity() }
        }
        applyActivity(snapshot)
    }

    private func startDriver() {
        guard let driver else { return }
        do { try driver.start(); started = true; errorMessage = nil } catch { errorMessage = error.localizedDescription }
        refreshDriver()
    }

    private func refreshDriver() {
        driverCanCheck = driver?.canCheckForUpdates ?? false
        automaticallyChecksForUpdates = driver?.automaticallyChecksForUpdates ?? false
    }

    func checkForUpdates() {
        currentActivity = activity()
        guard canCheckForUpdates else { return }
        if !started { startDriver() }
        guard started, driverCanCheck else { return }
        errorMessage = nil
        hasUpdate = installDeferred
        driver?.checkForUpdates()
        refreshDriver()
    }

    func setAutomaticChecks(_ enabled: Bool) {
        guard let driver else { return }
        driver.automaticallyChecksForUpdates = enabled
        refreshDriver()
    }

    func mayCheckForUpdates() throws {
        guard mayCheck, !blocksNewWork, pendingInstall == nil else {
            throw NSError(
                domain: "MouthtypeUpdates", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Finish dictation, recovery, file transcription or selected-text editing before checking for updates."])
        }
    }

    func postponeInstallation(_ install: @escaping () -> Void) -> Bool {
        if !quitting, mayInstall { blocksNewWork = true; return false }
        pendingInstall = install
        return true
    }

    func updateAvailable() { hasUpdate = true; refreshActivity() }
    func updateWillRelaunch() { blocksNewWork = true }

    /// The quit for an install was cancelled, so nothing is about to relaunch. Sparkle sends no finish on that path:
    /// new work is admitted again and the update stays on offer until the next quit installs it.
    func installWasDeferred() {
        guard blocksNewWork else { return }
        blocksNewWork = false
        installDeferred = true
        hasUpdate = true
        refreshActivity()
        refreshDriver()
    }

    /// Sparkle asks this on every install attempt. A retry after a cancelled quit skips its postpone and will-relaunch
    /// callbacks, so this is where the block comes back and a quit that lands on busy work is cancelled again.
    func installWillProceed() {
        guard installDeferred else { return }
        installDeferred = false
        blocksNewWork = true
    }

    func updateFinished(error: Error?) {
        pendingInstall = nil
        blocksNewWork = false
        installDeferred = false
        hasUpdate = false
        if let error = error as NSError?, error.domain != "MouthtypeUpdates" { errorMessage = error.localizedDescription } else { errorMessage = nil }
        refreshDriver()
    }
}
