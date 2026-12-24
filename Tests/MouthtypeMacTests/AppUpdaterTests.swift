import AppKit
import Foundation
import Observation
import Testing
@testable import MouthtypeMac

@MainActor @Suite struct AppUpdaterTests {
    @Observable final class Activity { var value = UpdateActivity.idle }
    private final class Driver: UpdateDriving {
        weak var delegate: (any UpdateDriverDelegate)?
        var onChange: (() -> Void)?
        var canCheckForUpdates = true
        var automaticallyChecksForUpdates = false
        var starts = 0
        var checks = 0
        var startError: Error?
        func start() throws { starts += 1; if let startError { throw startError } }
        func checkForUpdates() { checks += 1 }
        /// Sparkle's retried install: only the should-relaunch question reaches the delegate before the quit is sent.
        func retryInstall() { delegate?.installWillProceed() }
    }

    @Test func normalConfiguredAppLaunchIsTheOnlyEligibleStartup() {
        let app = URL(fileURLWithPath: "/Applications/Mouthtype.app")
        let info: [String: Any] = ["SUFeedURL": "https://mouthtype.app/updates/appcast.xml", "SUPublicEDKey": Data(repeating: 1, count: 32).base64EncodedString()]
        #expect(UpdateLaunchPolicy.allows(arguments: ["Mouthtype"], bundleURL: app, info: info))
        for argument in ["--pill-demo", "--capture-selftest", "--tap-cycle-selftest", "--recovery-selftest", "--pipeline-selftest", "--probe-input"] {
            #expect(!UpdateLaunchPolicy.allows(arguments: ["Mouthtype", argument], bundleURL: app, info: info))
        }
        #expect(!UpdateLaunchPolicy.allows(arguments: ["Mouthtype"], bundleURL: URL(fileURLWithPath: "/tmp/Mouthtype"), info: info))
        #expect(!UpdateLaunchPolicy.allows(arguments: ["Mouthtype"], bundleURL: app, info: [:]))
        #expect(!UpdateLaunchPolicy.allows(arguments: ["Mouthtype"], bundleURL: app, info: ["SUFeedURL": "http://mouthtype.app/updates/appcast.xml", "SUPublicEDKey": "invalid"]))
    }

    @Test func theFeedAndTheKeyAreEachRequiredOnTheirOwn() {
        let app = URL(fileURLWithPath: "/Applications/Mouthtype.app")
        let feed = "https://mouthtype.app/updates/appcast.xml"
        let key = Data(repeating: 1, count: 32).base64EncodedString()
        func allows(_ info: [String: Any]) -> Bool { UpdateLaunchPolicy.allows(arguments: ["Mouthtype"], bundleURL: app, info: info) }
        #expect(allows(["SUFeedURL": feed, "SUPublicEDKey": key]))
        // A valid key does not rescue a feed that is missing, wrong-host, plain http or not a string.
        for badFeed: Any in ["http://mouthtype.app/updates/appcast.xml", "https://example.com/updates/appcast.xml", "https://mouthtype.app/updates/appcast.xml?x=1", "", 7] {
            #expect(!allows(["SUFeedURL": badFeed, "SUPublicEDKey": key]))
        }
        #expect(!allows(["SUPublicEDKey": key]))
        // A valid feed does not rescue a key that is missing, not base64, the wrong length or not a string.
        for badKey: Any in ["not base64!", Data(repeating: 1, count: 31).base64EncodedString(), Data(repeating: 1, count: 33).base64EncodedString(), "", 7] {
            #expect(!allows(["SUFeedURL": feed, "SUPublicEDKey": badKey]))
        }
        #expect(!allows(["SUFeedURL": feed]))
    }

    @Test func startupAndChecksWaitForEveryKindOfDictationWork() {
        let activity = Activity(), driver = Driver()
        activity.value = .recording
        let updater = AppUpdater(driver: driver, activity: { activity.value })
        updater.start()
        #expect(driver.starts == 0 && !updater.canCheckForUpdates)
        for work in [UpdateActivity.recording, .processing, .recovering, .fileTranscription] {
            activity.value = work
            updater.refreshActivity()
            updater.checkForUpdates()
            #expect(driver.starts == 0 && driver.checks == 0)
        }
        activity.value = .idle
        updater.refreshActivity()
        #expect(driver.starts == 1 && updater.canCheckForUpdates)
        updater.checkForUpdates()
        #expect(driver.checks == 1)
        driver.canCheckForUpdates = false
        driver.onChange?()
        #expect(!updater.canCheckForUpdates)
    }

    @Test func scheduledOfferNeverPresentsDuringARecordingAndWaitsForExplicitIdleReview() {
        let activity = Activity(), driver = Driver()
        let updater = AppUpdater(driver: driver, activity: { activity.value })
        updater.start()
        updater.checkForUpdates()
        activity.value = .recording
        #expect(throws: NSError.self) { try updater.mayCheckForUpdates() }
        updater.updateAvailable()
        updater.checkForUpdates()
        #expect(updater.hasUpdate && driver.checks == 1)
        activity.value = .idle
        updater.refreshActivity()
        #expect(updater.canCheckForUpdates && driver.checks == 1)
        updater.checkForUpdates()
        #expect(driver.checks == 2 && !updater.hasUpdate)
    }

    @Test func failedStartupCanBeRetriedAndPreferencesUseTheDriver() {
        let driver = Driver()
        driver.startError = NSError(domain: "UpdaterTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "Updater could not start."])
        let updater = AppUpdater(driver: driver, activity: { .idle })
        updater.start()
        #expect(updater.errorMessage == "Updater could not start.")
        #expect(updater.canCheckForUpdates)
        driver.startError = nil
        updater.checkForUpdates()
        #expect(driver.starts == 2 && driver.checks == 1 && updater.errorMessage == nil)
        updater.setAutomaticChecks(true)
        #expect(driver.automaticallyChecksForUpdates && updater.automaticallyChecksForUpdates)
        updater.setAutomaticChecks(false)
        #expect(!driver.automaticallyChecksForUpdates && !updater.automaticallyChecksForUpdates)
    }

    @Test func confirmedInstallWaitsForIdleThenBlocksNewRecordingExactlyOnce() {
        let activity = Activity(), driver = Driver()
        let updater = AppUpdater(driver: driver, activity: { activity.value })
        updater.start()
        activity.value = .recording
        var installed = 0
        #expect(updater.postponeInstallation { installed += 1 })
        #expect(installed == 0 && !updater.blocksNewWork)
        for work in [UpdateActivity.processing, .recovering, .fileTranscription] {
            activity.value = work
            updater.refreshActivity()
            #expect(installed == 0 && !updater.blocksNewWork)
        }
        activity.value = .idle
        updater.refreshActivity()
        #expect(installed == 1 && updater.blocksNewWork && !updater.canCheckForUpdates)
        updater.refreshActivity()
        #expect(installed == 1)
    }

    @Test func observedActivityResumesDeferredInstallWithoutPolling() async {
        let activity = Activity(), driver = Driver()
        let updater = AppUpdater(driver: driver, activity: { activity.value })
        updater.start()
        activity.value = .recording
        var installed = 0
        #expect(updater.postponeInstallation { installed += 1 })
        #expect(updater.allowsTermination)
        activity.value = .recovering
        activity.value = .idle
        for _ in 0..<10 where installed == 0 { await Task.yield() }
        #expect(installed == 1 && updater.blocksNewWork)
    }

    @Test func cancellingAnUpdateReleasesDeferredInstallAndRecording() {
        let activity = Activity(), driver = Driver()
        let updater = AppUpdater(driver: driver, activity: { activity.value })
        updater.start()
        activity.value = .processing
        var installed = 0
        #expect(updater.postponeInstallation { installed += 1 })
        updater.updateFinished(error: nil)
        activity.value = .idle
        updater.refreshActivity()
        #expect(installed == 0 && !updater.blocksNewWork && updater.canCheckForUpdates)
        #expect(!updater.postponeInstallation { installed += 1 })
        #expect(updater.blocksNewWork)
        updater.updateFinished(error: NSError(domain: "UpdaterTest", code: 2, userInfo: [NSLocalizedDescriptionKey: "Update cancelled."]))
        #expect(!updater.blocksNewWork && updater.errorMessage == "Update cancelled.")
    }

    @Test func lateRelaunchCannotTerminateBusyWork() {
        let activity = Activity(), driver = Driver()
        let updater = AppUpdater(driver: driver, activity: { activity.value })
        activity.value = .recovering
        #expect(updater.allowsTermination)
        updater.updateWillRelaunch()
        #expect(!updater.allowsTermination && updater.blocksNewWork)
        activity.value = .idle
        updater.refreshActivity()
        #expect(updater.allowsTermination)
        updater.updateFinished(error: nil)
        #expect(!updater.blocksNewWork)
    }

    @Test func aCancelledQuitAdmitsRecordingAgainAndKeepsTheInstallOnOffer() throws {
        let activity = Activity(), driver = Driver()
        let updater = AppUpdater(driver: driver, activity: { activity.value })
        updater.start()
        #expect(!updater.postponeInstallation {})
        updater.updateWillRelaunch()
        #expect(updater.blocksNewWork && !updater.installDeferred && !updater.canCheckForUpdates)
        updater.installWasDeferred()
        #expect(!updater.blocksNewWork)
        activity.value = .recording
        updater.refreshActivity()
        #expect(!updater.blocksNewWork && updater.installDeferred && updater.hasUpdate)
        activity.value = .idle
        updater.refreshActivity()
        // Nothing holds the next quit, which is what lets Sparkle's waiting installer finish.
        #expect(updater.allowsTermination && updater.installDeferred)
        #expect(updater.statusText == "The update is ready. It installs the next time you quit Mouthtype, which then reopens.")
        let section = UpdateAvailableMenuSection(updater: updater)
        let item = try #require(section.items.first)
        #expect(item.title == "Update Available…" && item.isEnabled)
        // Asking again hands back to Sparkle's retry window and leaves the update on offer.
        _ = item.target?.perform(item.action, with: item)
        #expect(driver.checks == 1 && updater.hasUpdate && updater.installDeferred)
        updater.updateFinished(error: nil)
        #expect(!updater.installDeferred && !updater.hasUpdate && !updater.blocksNewWork)
    }

    @Test func aRetriedInstallHoldsTheQuitWhileWorkIsUnderway() {
        let activity = Activity(), driver = Driver()
        let updater = AppUpdater(driver: driver, activity: { activity.value })
        updater.start()
        // The first attempt asks too, before anything is deferred, and changes nothing.
        driver.retryInstall()
        #expect(!updater.blocksNewWork && !updater.installDeferred)
        #expect(!updater.postponeInstallation {})
        updater.updateWillRelaunch()
        updater.installWasDeferred()
        activity.value = .fileTranscription
        updater.refreshActivity()
        #expect(updater.allowsTermination)
        driver.retryInstall()
        #expect(updater.blocksNewWork && !updater.allowsTermination && !updater.installDeferred && updater.hasUpdate)
        // The quit is refused, which defers the install again and leaves the transcription running.
        updater.installWasDeferred()
        #expect(!updater.blocksNewWork && updater.installDeferred && updater.hasUpdate)
        activity.value = .idle
        updater.refreshActivity()
        driver.retryInstall()
        #expect(updater.blocksNewWork && updater.allowsTermination)
    }

    @Test func aCancelledQuitWithNoInstallUnderwayChangesNothing() {
        let activity = Activity(), driver = Driver()
        let updater = AppUpdater(driver: driver, activity: { activity.value })
        updater.start()
        updater.installWasDeferred()
        #expect(!updater.installDeferred && !updater.hasUpdate && !updater.blocksNewWork)
        activity.value = .recording
        var installed = 0
        #expect(updater.postponeInstallation { installed += 1 })
        updater.installWasDeferred()
        #expect(!updater.installDeferred && updater.allowsTermination)
        activity.value = .idle
        updater.refreshActivity()
        #expect(installed == 1 && updater.blocksNewWork)
    }

    @Observable final class Files { var hold = UpdateInstallHold() }

    @Test(arguments: [
        UpdateInstallHold(waitingFiles: true), UpdateInstallHold(unsavedTranscripts: true),
        UpdateInstallHold(waitingFiles: true, unsavedTranscripts: true),
    ])
    func checksGoAheadWhileFilesHoldAnInstall(hold: UpdateInstallHold) throws {
        let files = Files(), driver = Driver()
        files.hold = hold
        let updater = AppUpdater(driver: driver, activity: { .idle }, installHold: { files.hold })
        updater.start()
        #expect(driver.starts == 1 && updater.canCheckForUpdates)
        try updater.mayCheckForUpdates()
        updater.checkForUpdates()
        updater.updateAvailable()
        #expect(driver.checks == 1 && updater.hasUpdate && updater.allowsTermination)
        #expect(updater.statusText == "An update is available. Review it when you are ready.")
    }

    @Test(arguments: [
        (UpdateInstallHold(waitingFiles: true), "Finish or remove the waiting files before the update installs."),
        (UpdateInstallHold(unsavedTranscripts: true), "Copy or save the transcripts before the update installs."),
        (
            UpdateInstallHold(waitingFiles: true, unsavedTranscripts: true),
            "Finish or remove the waiting files, and copy or save the transcripts, before the update installs."
        ),
    ])
    func anInstallWaitsForFilesThenGoesByItself(hold: UpdateInstallHold, status: String) async {
        let files = Files(), activity = Activity(), driver = Driver()
        files.hold = hold
        let updater = AppUpdater(driver: driver, activity: { activity.value }, installHold: { files.hold })
        updater.start()
        var installed = 0
        #expect(updater.postponeInstallation { installed += 1 })
        updater.refreshActivity()
        #expect(installed == 0 && !updater.blocksNewWork && updater.allowsTermination)
        #expect(updater.statusText == status)
        // Running work keeps the wording it had.
        for work in [UpdateActivity.recording, .recovering, .fileTranscription] {
            activity.value = work
            updater.refreshActivity()
            #expect(updater.statusText == "Waiting for dictation, recovery and file transcription to finish before installing.")
        }
        activity.value = .idle
        updater.refreshActivity()
        #expect(installed == 0)
        files.hold = UpdateInstallHold()
        await pollUntil { installed == 1 }
        #expect(installed == 1 && updater.blocksNewWork)
    }

    @Test func aQuitHoldsAPendingInstallUntilItIsCancelled() async {
        let activity = Activity(), driver = Driver()
        let updater = AppUpdater(driver: driver, activity: { activity.value })
        updater.start()
        activity.value = .recording
        var installed = 0
        #expect(updater.postponeInstallation { installed += 1 })
        updater.quitBegan()
        // Preserving the recording makes the app idle, which must not start the install under the quit.
        activity.value = .idle
        updater.refreshActivity()
        for _ in 0..<20 { await Task.yield() }
        #expect(installed == 0 && !updater.blocksNewWork)
        updater.quitWasCancelled()
        // Not before the cancelled quit has been answered.
        #expect(installed == 0)
        await pollUntil { installed == 1 }
        #expect(installed == 1 && updater.blocksNewWork)
    }

    @Test func anInstallAskedForDuringAQuitWaits() async {
        let driver = Driver()
        let updater = AppUpdater(driver: driver, activity: { .idle })
        updater.start()
        updater.quitBegan()
        var installed = 0
        #expect(updater.postponeInstallation { installed += 1 })
        #expect(installed == 0 && !updater.blocksNewWork)
        updater.quitWasCancelled()
        await pollUntil { installed == 1 }
    }

    @Test func activityIncludesRecoveryAndMissingControllerIsNotIdle() {
        #expect(UpdateActivity.resolve(phase: nil, recovering: false) == .starting)
        #expect(UpdateActivity.resolve(phase: .idle, recovering: false, transcribingFile: true) == .fileTranscription)
        #expect(UpdateActivity.resolve(phase: .idle, recovering: true) == .recovering)
        #expect(UpdateActivity.resolve(phase: .recording, recovering: false) == .recording)
        #expect(UpdateActivity.resolve(phase: .processing, recovering: false) == .processing)
        #expect(UpdateActivity.resolve(phase: .idle, recovering: false) == .idle)
    }

    @Test func footerItemsAreIconlessPlainText() throws {
        let driver = Driver()
        let updater = AppUpdater(driver: driver, activity: { .idle })
        let daily = DailyMenu()
        daily.add(section: UpdateMenuSection(updater: updater), isFooter: true)
        daily.add(section: HelpMenuSection(onShow: {}), isFooter: true)
        for title in ["Check for Updates…", "How to Use Mouthtype…", "About Mouthtype"] {
            let item = try #require(daily.menu.items.first { $0.title == title })
            #expect(item.image == nil, "\(title) has an icon")
        }
    }

    @Test func updateAvailableShowsAtTopOnlyWhileAnUpdateWaits() throws {
        let driver = Driver()
        let updater = AppUpdater(driver: driver, activity: { .idle })
        let section = UpdateAvailableMenuSection(updater: updater)
        #expect(section.items.isEmpty)
        #expect(UpdateMenuSection(updater: updater).items.first?.title == "Check for Updates…")
    }

    @Test func updateAvailableAppearsWhenAnUpdateArrivesAndRoutesToTheCheck() throws {
        let activity = Activity(), driver = Driver()
        let updater = AppUpdater(driver: driver, activity: { activity.value })
        updater.start()
        let section = UpdateAvailableMenuSection(updater: updater)
        #expect(section.items.isEmpty)
        updater.updateAvailable()
        let item = try #require(section.items.first)
        #expect(item.title == "Update Available…" && item.isEnabled && !item.isHidden)
        _ = item.target?.perform(item.action, with: item)
        #expect(driver.checks == 1)
        activity.value = .recording
        updater.refreshActivity()
        section.refresh()
        #expect(!item.isEnabled)
        updater.updateFinished(error: nil)
        #expect(section.items.isEmpty)
    }

    @Test func menuUsesActualEnablementAndRoutesExplicitChecks() throws {
        let activity = Activity(), driver = Driver()
        let updater = AppUpdater(driver: driver, activity: { activity.value })
        updater.start()
        let section = UpdateMenuSection(updater: updater)
        let item = try #require(section.items.first)
        #expect(item.title == "Check for Updates…" && item.isEnabled)
        _ = item.target?.perform(item.action, with: item)
        #expect(driver.checks == 1)
        activity.value = .recording
        updater.refreshActivity()
        section.refresh()
        #expect(!item.isEnabled)
    }
}
