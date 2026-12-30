import AppKit
import MouthtypeCore
import MouthtypeTestSupport
import SwiftUI
import Testing

@testable import MouthtypeMac

/// Stands in for the owner, so every state can be shown and every call counted.
@MainActor @Observable final class FakeSync: SyncControlling {
    var status = SyncOwner.Status.off
    var held: [SyncKind: SyncHold] = [:]
    var isOn: Bool
    var isSwitching = false
    var isHeld = false
    var chosen: Set<SyncKind> = []
    var lastSynced: Date?
    var hasCloudData = false
    var deleteError: CloudError?
    private(set) var calls: [String] = []
    private(set) var approved: [SyncID] = []

    init(isOn: Bool = false) { self.isOn = isOn }

    func turnOn() async {
        calls.append("on")
        isOn = true
    }
    func turnOff() async {
        calls.append("off")
        isOn = false
    }
    func deleteFromCloud() async throws {
        calls.append("delete")
        isOn = false
        if let deleteError { throw deleteError }
        hasCloudData = false
    }
    func trigger() { calls.append("sync") }
    func approve(_ ids: [SyncID]) {
        calls.append("approve")
        approved = ids
    }
    func putBack(_ kind: SyncKind) { calls.append("putBack \(kind.rawValue)") }
}

@MainActor private func ids(_ kind: SyncKind, _ count: Int) -> SyncHold { .manyDeletes((0..<count).map { SyncID(kind, "\($0)") }) }

@MainActor @Suite(.serialized) struct SyncSettingsTests {
    private func model() -> SettingsModel {
        FontRegistry.registerBundledFonts()
        return SettingsModel(defaults: TestDefaults.make("SyncSettings"))
    }

    private let rows: Set<SettingID> = [.iCloudSync, .syncStatus, .deleteFromCloud]

    private func macPage(_ model: SettingsModel, _ sync: SyncSettings?, log: SettingsRowLog, dark: Bool = false, height: CGFloat = 640)
        -> (NSHostingView<AnyView>, NSWindow)
    {
        model.selectModal(.mac)
        var actions = SettingsActions(updater: AppUpdater(driver: SyncUpdates(), activity: { .idle }))
        actions.sync = sync
        var view = SettingsModalView(model: model, actions: actions)
        view.panelSize = CGSize(width: SettingsModalView.size.width, height: height)
        view.rowLog = log
        return SettingsRender.host(view, dark: dark, size: NSSize(width: view.panelSize.width, height: height))
    }

    private func settle(_ view: NSView) async throws {
        try await Task.sleep(for: .milliseconds(150))
        view.layoutSubtreeIfNeeded()
    }

    /// Presses a rendered control, as VoiceOver would. False when it isn't there or is disabled.
    private func press(_ identifier: String, in host: NSView) async throws -> Bool {
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(false, forAttribute: enhanced) }
        func search(_ element: AnyObject) -> Bool {
            if element.accessibilityIdentifier?() == identifier, element.isAccessibilityEnabled?() != false,
                element.accessibilityPerformPress?() == true
            {
                return true
            }
            let children: [Any] = element.accessibilityChildren?() ?? []
            return children.contains { search($0 as AnyObject) }
        }
        for _ in 0..<100 {
            if search(host) {
                try await Task.sleep(for: .milliseconds(20))
                return true
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    @Test func withoutTheEntitlementThereIsNoRowToSeeOrFind() async throws {
        let model = model()
        let catalog = SettingsCatalog(model: model, actions: SettingsActions())
        #expect(catalog.entries.allSatisfy { !rows.contains($0.id) })
        #expect(catalog.search("icloud").isEmpty)
        let log = SettingsRowLog()
        let (view, window) = macPage(model, nil, log: log)
        defer { withExtendedLifetime(window) {} }
        try await settle(view)
        #expect(rows.isDisjoint(with: log.frames.keys) && log.frames[.showInDock] != nil)
    }

    @Test func offShowsTheSwitchAloneAndSearchLeadsToIt() async throws {
        let model = model()
        let fake = FakeSync()
        let sync = SyncSettings(owner: fake)
        let catalog = SettingsCatalog(model: model, actions: SettingsActions(sync: sync))
        #expect(catalog[.iCloudSync]?.detail == SyncSettings.detail)
        #expect(catalog[.syncStatus]?.anchor == .iCloudSync && catalog[.deleteFromCloud]?.anchor == .iCloudSync)
        let log = SettingsRowLog()
        let (view, window) = macPage(model, sync, log: log)
        defer { withExtendedLifetime(window) {} }
        try await settle(view)
        #expect(rows.intersection(log.frames.keys) == [.iCloudSync])
        #expect(fake.calls.isEmpty)
    }

    @Test func eachStateHasItsOwnWords() {
        let fake = FakeSync(isOn: true)
        let sync = SyncSettings(owner: fake)
        let now = Date(timeIntervalSince1970: 1_000_000)
        fake.status = .waiting
        #expect(sync.statusText(at: now) == "Waiting to sync" && !sync.isFailing && sync.canSyncNow)
        fake.status = .syncing
        #expect(sync.statusText(at: now) == "Syncing\u{2026}" && !sync.canSyncNow)
        fake.status = .synced(now.addingTimeInterval(-59))
        #expect(sync.statusText(at: now) == "Last synced just now")
        fake.status = .synced(now.addingTimeInterval(-120))
        #expect(sync.statusText(at: now) == "Last synced 2 minutes ago")
        fake.status = .failed("No luck.")
        #expect(sync.statusText(at: now) == "No luck." && sync.isFailing && sync.canSyncNow)
        fake.lastSynced = now.addingTimeInterval(-3600)
        #expect(sync.statusText(at: now) == "No luck." && sync.lastSyncedText(at: now) == "Last synced 1 hour ago.")
        fake.isHeld = true
        #expect(!sync.canSyncNow)
        fake.isHeld = false
        fake.status = .unavailable
        #expect(sync.statusText(at: now) == "iCloud sync isn\u{2019}t available on this Mac." && !sync.canSyncNow)
        #expect(sync.stoppedNote == nil)
        fake.isOn = false
        fake.status = .stopped("Deleted elsewhere.")
        #expect(sync.stoppedNote == "Deleted elsewhere." && !sync.showsDelete)
        fake.held = [
            .phrase: ids(.phrase, 14), .spelling: .unreadable, .appRule: .unreadable, .siteRule: .unreadable,
            .contextStyle: .unreadable, .contextMember: .unreadable,
        ]
        #expect(
            sync.holds.map(\.text) == [
                "Mouthtype can\u{2019}t read your spellings, so they aren\u{2019}t syncing.",
                "14 phrases are gone from this Mac. Delete them from iCloud and your other Macs too?",
                "Mouthtype can\u{2019}t read your Style rules, so they aren\u{2019}t syncing.",
            ])
    }

    @Test func theSwitchAndSyncNowAndTheHeldButtonsCallTheOwner() async throws {
        let model = model()
        let fake = FakeSync()
        let sync = SyncSettings(owner: fake)
        let (view, window) = macPage(model, sync, log: SettingsRowLog())
        defer { withExtendedLifetime(window) {} }
        try await settle(view)
        #expect(try await press("settings-sync", in: view))
        #expect(fake.calls == ["on"])
        fake.status = .waiting
        fake.held = [.phrase: ids(.phrase, 14)]
        try await settle(view)
        #expect(try await press("settings-sync-now", in: view))
        #expect(try await press("settings-sync-delete-everywhere-phrase", in: view))
        #expect(fake.approved == (0..<14).map { SyncID(.phrase, "\($0)") })
        #expect(try await press("settings-sync-put-back-phrase", in: view))
        fake.chosen = [.phrase]
        try await settle(view)
        #expect(try await !press("settings-sync-delete-everywhere-phrase", in: view))
        #expect(try await !press("settings-sync-put-back-phrase", in: view))
        #expect(try await press("settings-sync", in: view))
        #expect(fake.calls == ["on", "sync", "approve", "putBack phrase", "off"])
    }

    @Test func deletingAsksFirstAndAFailureSaysTheDataIsStillThere() async throws {
        let model = model()
        let fake = FakeSync(isOn: true)
        fake.hasCloudData = true
        fake.deleteError = .offline
        let sync = SyncSettings(owner: fake)
        let (view, window) = macPage(model, sync, log: SettingsRowLog())
        defer { withExtendedLifetime(window) {} }
        try await settle(view)
        #expect(try await press("settings-sync-delete", in: view))
        #expect(sync.isConfirmingDelete && fake.calls.isEmpty && sync.deletion == .none)
        sync.isConfirmingDelete = false
        sync.delete()
        #expect(sync.deletion == .deleting && sync.isBusy && sync.showsDelete)
        try await settle(view)
        #expect(fake.calls == ["delete"])
        #expect(sync.deletionFailure == "Mouthtype couldn't reach iCloud. Your data may still be in iCloud. Try again to be sure.")
        #expect(sync.showsDelete && !sync.isBusy)
        // The row stays for another try even with nothing saved about the data.
        fake.hasCloudData = false
        #expect(sync.showsDelete)
        fake.hasCloudData = true
        fake.deleteError = nil
        sync.delete()
        try await settle(view)
        #expect(sync.deletion == .deleted && !sync.showsDelete)
        sync.clearResult()
        #expect(sync.deletion == .none)
    }

    @Test func aFailedDeleteSaysOnlyWhatsKnown() {
        let may = " Your data may still be in iCloud. Try again to be sure."
        let cases: [(CloudError, String)] = [
            (.offline, "Mouthtype couldn't reach iCloud." + may),
            (.other("Odd."), "iCloud couldn't sync. Odd." + may),
            (.busy(retryAfter: 5), "iCloud is busy. Try again in a few minutes." + may),
            (.conflict, "Something changed in iCloud during the delete." + may),
            (.encryptionReset, "Your encrypted iCloud data was reset." + may),
            (.accountChanged, "This Mac is signed in to a different iCloud account, so nothing was deleted."),
            (.noAccount, "Sign in to iCloud on this Mac to sync." + may),
            (.unavailable, "This build of Mouthtype doesn't have iCloud sync."),
        ]
        for (error, message) in cases { #expect(SyncSettings.deletionMessage(error) == message) }
    }

    /// The whole Mac page in every state, for comparing by eye.
    @Test(arguments: [false, true]) func theMacPageRendersInEveryState(dark: Bool) async throws {
        let model = model()
        let now = Date()
        func on(_ status: SyncOwner.Status, _ change: (FakeSync) -> Void = { _ in }) -> SyncSettings {
            let fake = FakeSync(isOn: true)
            fake.status = status
            fake.hasCloudData = true
            change(fake)
            return SyncSettings(owner: fake)
        }
        let stopped = FakeSync()
        stopped.status = .stopped(CloudError.deletedElsewhere.localizedDescription)
        let failedDelete = FakeSync()
        failedDelete.hasCloudData = true
        failedDelete.deleteError = .offline
        let undeleted = SyncSettings(owner: failedDelete)
        undeleted.delete()
        try await Task.sleep(for: .milliseconds(30))
        let states: [(String, SyncSettings?)] = [
            ("today", nil),
            ("off", SyncSettings(owner: FakeSync())),
            ("synced", on(.synced(now.addingTimeInterval(-120)))),
            ("syncing", on(.syncing)),
            ("failed", on(.failed(CloudError.full.localizedDescription)) { $0.lastSynced = now.addingTimeInterval(-7200) }),
            ("held", on(.waiting) { $0.held = [.phrase: ids(.phrase, 14), .appRule: ids(.appRule, 11), .spelling: .unreadable] }),
            ("stopped", SyncSettings(owner: stopped)),
            ("delete-failed", undeleted),
        ]
        for (name, sync) in states {
            // Tall enough that nothing is scrolled away.
            let (view, window) = macPage(model, sync, log: SettingsRowLog(), dark: dark, height: 1000)
            defer { withExtendedLifetime(window) {} }
            try await settle(view)
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try SettingsRender.save(bitmap, name: "sync-\(name)-\(dark ? "dark" : "light")")
        }
    }
}

@MainActor private final class SyncUpdates: UpdateDriving {
    weak var delegate: (any UpdateDriverDelegate)?
    var onChange: (() -> Void)?
    var canCheckForUpdates = true
    var automaticallyChecksForUpdates = false
    func start() throws {}
    func checkForUpdates() {}
}
