import AppKit
import Foundation
import Testing
@testable import MouthtypeMac

@MainActor @Suite struct DockPresenceTests {
    private let window = DockWindowFacts(isVisible: true)
    private let panel = DockWindowFacts(isVisible: true, isPanel: true, canBecomeMain: false)

    private func defaults() throws -> (UserDefaults, () -> Void) {
        let name = "DockPresenceTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        return (defaults, { defaults.removePersistentDomain(forName: name) })
    }

    @Test func absentKeyIsWhileAWindowIsOpen() throws {
        let (defaults, cleanup) = try defaults()
        defer { cleanup() }
        #expect(DockIconMode.current(defaults) == .whileWindowOpen)
        defaults.set("nonsense", forKey: DockIconMode.key)
        #expect(DockIconMode.current(defaults) == .whileWindowOpen)
        for mode in DockIconMode.allCases {
            DockIconMode.set(mode, in: defaults)
            #expect(DockIconMode.current(defaults) == mode)
        }
    }

    @Test func neverStaysAccessoryEvenWithWindows() {
        #expect(DockIconMode.never.policy(windows: [window]) == .accessory)
        #expect(DockIconMode.never.policy(windows: []) == .accessory)
    }

    @Test func alwaysIsRegularEvenWithNoWindows() {
        #expect(DockIconMode.always.policy(windows: []) == .regular)
        #expect(DockIconMode.always.policy(windows: [window]) == .regular)
    }

    @Test func whileOpenFollowsRealWindows() {
        let mode = DockIconMode.whileWindowOpen
        #expect(mode.policy(windows: []) == .accessory)
        #expect(mode.policy(windows: [window]) == .regular)
        #expect(mode.policy(windows: [DockWindowFacts(isVisible: false)]) == .accessory)
        #expect(mode.policy(windows: [DockWindowFacts(isVisible: false, isMiniaturized: true)]) == .regular)
        #expect(mode.policy(windows: [DockWindowFacts(isVisible: true, isClosing: true)]) == .accessory)
        #expect(mode.policy(windows: [DockWindowFacts(isVisible: true, isClosing: true), window]) == .regular)
    }

    @Test func panelsNeverCount() {
        #expect(DockIconMode.whileWindowOpen.policy(windows: [panel]) == .accessory)
        #expect(DockIconMode.whileWindowOpen.policy(windows: [panel, DockWindowFacts(isVisible: true, canBecomeMain: false)]) == .accessory)
        #expect(DockIconMode.whileWindowOpen.policy(windows: [panel, window]) == .regular)
    }

    @Test func realPanelIsRecognized() {
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: true)
        #expect(DockWindowFacts(panel).isPanel)
        #expect(!DockWindowFacts(panel).countsForDock)
    }

    @Test func refreshAppliesOnlyOnChange() {
        let mode = TestCell(DockIconMode.whileWindowOpen)
        let shown = TestCell<[DockWindowFacts]>([])
        var applied: [NSApplication.ActivationPolicy] = []
        let presence = DockPresence(mode: { mode.value }, windows: { _ in shown.value }, apply: { policy, _ in applied.append(policy) }, notifications: NotificationCenter())
        presence.refresh()
        #expect(applied.isEmpty)
        shown.value = [window]
        presence.refresh()
        presence.refresh()
        #expect(applied == [.regular])
        shown.value = []
        presence.refresh()
        #expect(applied == [.regular, .accessory])
        mode.value = .always
        presence.refresh()
        #expect(applied == [.regular, .accessory, .regular])
        mode.value = .never
        presence.refresh()
        #expect(presence.policy == .accessory)
    }

    @Test func startAppliesTheSavedModeImmediately() {
        var applied: [NSApplication.ActivationPolicy] = []
        let presence = DockPresence(mode: { .always }, windows: { _ in [] }, apply: { policy, _ in applied.append(policy) }, notifications: NotificationCenter())
        presence.start()
        presence.start()
        #expect(applied == [.regular])
    }

    @Test func settingTheModeSavesItAndNotifies() throws {
        let (defaults, cleanup) = try defaults()
        defer { cleanup() }
        var seen: [DockIconMode] = []
        let model = SettingsModel(defaults: defaults, onDockIconModeChanged: { seen.append($0) })
        #expect(model.dockIconMode == .whileWindowOpen)
        model.setDockIconMode(.always)
        #expect(model.dockIconMode == .always)
        #expect(DockIconMode.current(defaults) == .always)
        #expect(seen == [.always])
        defaults.set(DockIconMode.never.rawValue, forKey: DockIconMode.key)
        model.refresh()
        #expect(model.dockIconMode == .never)
    }

    private func survivor(_ id: Int, key: Bool = true) -> DockSurvivor<Int> { DockSurvivor(id: id, canTakeKey: key) }

    @Test func activeAppRestoresSurvivorsAndRekeys() {
        let plan = DockRestorePlan.make(visible: [survivor(1), survivor(2)], wasActive: true, key: 2)
        #expect(plan == DockRestorePlan(restore: [1, 2], activate: true, key: 2))
    }

    @Test func inactiveAppRestoresPanelsWithoutActivating() {
        let plan = DockRestorePlan.make(visible: [survivor(7), survivor(8)], wasActive: false, key: 7)
        #expect(plan.restore == [7, 8])
        #expect(!plan.activate)
        #expect(plan.key == nil)
    }

    @Test func nothingVisibleRestoresNothingAndNeverActivates() {
        let plan = DockRestorePlan.make(visible: [], wasActive: true, key: 3)
        #expect(plan.restore.isEmpty)
        #expect(!plan.activate)
        #expect(plan.key == nil)
    }

    @Test func aKeyWindowThatWasntVisibleIsNotRekeyed() {
        #expect(DockRestorePlan.make(visible: [survivor(1)], wasActive: true, key: 9).key == nil)
    }

    @Test func onlyAPillOrCardSurvivingDoesNotActivate() {
        let plan = DockRestorePlan.make(visible: [survivor(5, key: false), survivor(6, key: false)], wasActive: true, key: 5)
        #expect(plan.restore == [5, 6])
        #expect(!plan.activate)
        #expect(plan.key == nil)
    }

    @Test func aFocusableSurvivorAmongPanelsActivatesAndKeysIt() {
        let plan = DockRestorePlan.make(visible: [survivor(5, key: false), survivor(1)], wasActive: true, key: 1)
        #expect(plan == DockRestorePlan(restore: [5, 1], activate: true, key: 1))
    }
}
