import Foundation
import MouthtypeTestSupport
import Testing
import os

@testable import MouthtypeCore
@testable import MouthtypeMac

/// iCloud: it saves a record only over the one the sender expected.
private actor Cloud: SyncTransport {
    struct Offline: Error {}

    var records: [SyncID: SyncRecord] = [:]
    var fetches = 0
    var isDown = false

    func set(isDown: Bool) { self.isDown = isDown }
    func put(_ record: SyncRecord, at id: SyncID) { records[id] = record }

    func fetch() async throws -> [SyncID: SyncRecord] {
        fetches += 1
        if isDown { throw Offline() }
        return records
    }

    func send(_ sends: [SyncSend]) async throws -> Set<SyncID> {
        var accepted: Set<SyncID> = []
        for send in sends where records[send.id] == send.expected {
            records[send.id] = send.record
            accepted.insert(send.id)
        }
        return accepted
    }
}

/// Every read is a second later than the last, so what's done later is later.
private final class Clock: Sendable {
    private let seconds = OSAllocatedUnfairLock(initialState: 1_000.0)
    func now() -> Date {
        Date(
            timeIntervalSince1970: seconds.withLock {
                $0 += 1; return $0
            })
    }
}

private struct Stopped: Error {}

private enum Point: CaseIterable, Sendable {
    case beforeRead, afterRead, beforeWrite, afterWrite
}

/// Runs something on either side of each wait on the area, once.
@MainActor private final class Hooks {
    private var actions: [Point: @MainActor () async throws -> Void] = [:]

    func on(_ point: Point, _ action: @escaping @MainActor () async throws -> Void) { actions[point] = action }

    func run(_ point: Point) async throws { try await actions.removeValue(forKey: point)?() }
}

private struct Hooked: SyncArea {
    let base: SettingsSync
    let hooks: Hooks

    var memoryFileName: String { base.memoryFileName }

    nonisolated(nonsending) func read(_ memory: SyncMemory, step: @Sendable (SyncRunner.Step) throws -> Void) async throws -> SyncLocalState? {
        try await hooks.run(.beforeRead)
        let result = try await base.read(memory, step: step)
        try await hooks.run(.afterRead)
        return result
    }

    nonisolated(nonsending) func write(_ plan: SyncPlan, step: @Sendable (SyncRunner.Step) throws -> Void) async throws -> SyncWriteResult {
        try await hooks.run(.beforeWrite)
        let result = try await base.write(plan, step: step)
        try await hooks.run(.afterWrite)
        return result
    }

    func discardMarkers(after deleteMemory: () throws -> Void) throws { try base.discardMarkers(after: deleteMemory) }
}

/// A settings model over throwaway defaults, with its sync memory in a folder of its own.
@MainActor private final class Mac {
    let fixture: SettingsTransferFixture
    let folder = TestScratch.folder("settings-sync")
    let hooks = Hooks()
    var isFileQueueBusy = false
    var isFlushing = true
    let runner: SyncRunner
    private let hardware: String

    init(_ cloud: Cloud, _ clock: Clock, _ hardware: String = UUID().uuidString) throws {
        let fixture = try SettingsTransferFixture()
        self.fixture = fixture
        self.hardware = hardware
        let busy = OSAllocatedUnfairLock<(@MainActor () -> (Bool, Bool))?>(initialState: nil)
        let sync = SettingsSync(
            model: fixture.model, isFileQueueBusy: { busy.withLock { $0 }?().0 ?? false },
            flush: { busy.withLock { $0 }?().1 ?? true })
        runner = SyncRunner(
            area: Hooked(base: sync, hooks: hooks), memoryFolder: folder, transport: cloud, hardwareID: hardware, now: { clock.now() },
            canApply: { await sync.canApply })
        busy.withLock { $0 = { [weak self] in (self?.isFileQueueBusy ?? false, self?.isFlushing ?? true) } }
    }

    isolated deinit { fixture.tearDown() }

    var model: SettingsModel { fixture.model }
    var defaults: UserDefaults { fixture.defaults }

    var memory: SyncMemory? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(SettingsSync.fileName)),
            case .usable(let memory) = SyncMemory.decode(data)
        else { return nil }
        return memory
    }

    /// Puts an entry in memory as a newer version of the app would have left it.
    func remember(_ record: SyncRecord, at id: SyncID) throws {
        var file = SyncMemoryFile(folder: folder, hardwareID: hardware, fileName: SettingsSync.fileName)
        var memory = try file.load()
        memory.entries[id] = SyncEntry(record, isShared: true)
        try file.save(memory)
    }

    func erasePreferences() {
        // As after a relaunch: `refresh()` doesn't reload this list.
        model.setAutoDetectLanguages(DictationLanguageSetting.macCandidates())
        defaults.removePersistentDomain(forName: fixture.suite)
        model.refresh()
    }

    @discardableResult
    func sync() async throws -> SyncReport { try #require(try await runner.sync()) }

    /// What a setting reads as, the dictation shortcut without its key's name.
    func value(_ name: String) -> SettingsValue? {
        let value = PortableSettings.named(name)?.read(defaults)
        guard name == PortableSettings.dictationShortcutName, case .object(var fields) = value else { return value }
        fields["keyName"] = nil
        return .object(fields)
    }

    func values() -> [String: SettingsValue] {
        Dictionary(uniqueKeysWithValues: SettingsSync.settings.compactMap { setting in value(setting.name).map { (setting.name, $0) } })
    }

    func shortcut(_ code: UInt16, modifiers: UInt64 = 0, name: String) throws {
        #expect(model.applyImportedShortcut(DictationShortcut(keyCode: code, modifiers: modifiers, keyName: name)) == nil)
    }
}

private func syncAll(_ macs: Mac...) async throws {
    for _ in 0..<2 {
        for mac in macs { try await mac.sync() }
    }
}

private func id(_ name: String) -> SyncID { SyncID(.setting, name) }

/// A record another Mac made after everything in `older`.
private func newer(_ json: String?, than older: SyncRecord? = nil) -> SyncRecord {
    var counters = older?.version.counters ?? [:]
    counters["elsewhere"] = (counters["elsewhere"] ?? 5_000_000_000_000) + 1
    return SyncRecord(
        json.map { SyncValue(Data($0.utf8)) }, editedAt: 5_000_000_000_000, edit: SyncVersion(["elsewhere": 5_000_000_000_000]),
        version: SyncVersion(counters))
}

private let controlOption: UInt64 = 0x40000 | 0x80000

@MainActor @Suite(.serialized) struct SettingsSyncTests {
    private let cloud = Cloud()
    private let clock = Clock()

    private func mac(_ hardware: String = UUID().uuidString) throws -> Mac { try Mac(cloud, clock, hardware) }

    /// Nothing more is applied or sent once two Macs agree.
    private func expectSettled(_ macs: Mac...) async throws {
        let records = await cloud.records
        for mac in macs {
            let report = try await mac.sync()
            #expect(report.applied.isEmpty && report.unsent.isEmpty && report.held.isEmpty)
        }
        #expect(await cloud.records == records)
    }

    /// Over every entry there is, so a new one is covered as soon as `changeEverything` changes it.
    @Test func everyPortableSettingReachesTheOtherMacAndGoesBack() async throws {
        let changed = try SettingsTransferFixture()
        changed.changeEverything()
        let values = changed.values()
        changed.tearDown()
        let unset = TestDefaults.make("unset")
        // The style rules and contexts are kinds of their own, still to come.
        #expect(SettingsSync.settings.map(\.name) == PortableSettings.all.map(\.name).filter { $0 != "style.appRules" && $0 != "style.contexts" })
        for setting in PortableSettings.all {
            let cloud = Cloud()
            let a = try Mac(cloud, clock), b = try Mac(cloud, clock)
            let new = try #require(values[setting.name])
            let old = try #require(setting.read(unset))
            #expect(new != old, "changeEverything must change \(setting.name)")
            #expect(setting.apply(new, a.model) == nil, "\(setting.name)")
            try await syncAll(a, b)
            guard SettingsSync.settings.contains(where: { $0.name == setting.name }) else {
                #expect(await cloud.records[id(setting.name)] == nil && b.value(setting.name) == old, "\(setting.name)")
                continue
            }
            #expect(b.value(setting.name) == a.value(setting.name), "\(setting.name)")
            let settled = await cloud.records
            try await syncAll(a, b)
            #expect(await cloud.records == settled, "\(setting.name)")

            #expect(setting.apply(old, b.model) == nil, "\(setting.name)")
            try await syncAll(b, a)
            #expect(a.value(setting.name) == b.value(setting.name), "\(setting.name)")
            #expect(await cloud.records[id(setting.name)]?.value != nil, "\(setting.name) back at its default is still a record")
        }
    }

    /// Ten or more of them going back at once isn't a mass delete.
    @Test func everythingChangedAndPutBackAtOnce() async throws {
        let a = try mac(), b = try mac()
        let start = a.values()
        a.fixture.changeEverything()
        try await syncAll(a, b)
        #expect(b.values() == a.values())
        for setting in SettingsSync.settings { #expect(setting.apply(try #require(start[setting.name] ?? nil), a.model) == nil) }
        try await syncAll(a, b)
        #expect(a.values() == start && b.values() == start)
        try await expectSettled(a, b)
    }

    @Test func untouchedMacsRecordOnlyWhatComesFromTheMac() async throws {
        let a = try mac(), b = try mac()
        try await a.sync()
        let macID = try #require(a.memory?.macID)
        try await syncAll(a, b)
        #expect(await Set(cloud.records.keys) == [id("language.autoDetect")])
        // It isn't a first sync every time.
        #expect(a.memory?.macID == macID)
    }

    @Test func aNewMacAtItsDefaultsTakesWhatTheOthersHave() async throws {
        let a = try mac()
        a.model.setFillers(false)
        a.model.setLevel(.medium)
        try await a.sync()
        let b = try mac()
        b.model.setLevel(.off)
        try await syncAll(b, a)
        #expect(!CleanupSettings.load(b.defaults).fillers)
        #expect(CleanupSettings.load(b.defaults).level == .medium && CleanupSettings.load(a.defaults).level == .medium)
    }

    @Test func nothingThatStaysOnTheMacGetsIntoARecord() async throws {
        let a = try mac()
        for key in PortableSettings.excluded.keys where key != SettingsSync.readKey { a.defaults.set(true, forKey: key) }
        a.fixture.changeEverything()
        try await a.sync()
        let names = Set(SettingsSync.settings.map(\.name))
        #expect(await cloud.records.keys.allSatisfy { $0.kind == .setting && names.contains($0.key) })
        #expect(PortableSettings.excluded[SettingsSync.readKey] != nil)
    }

    @Test func eachKeyboardNamesTheShortcutItsOwnWay() async throws {
        let a = try mac(), b = try mac()
        a.model.keyCharacters = { _, _ in "a" }
        b.model.keyCharacters = { _, _ in "q" }
        try a.shortcut(12, modifiers: controlOption, name: "A")
        try await syncAll(a, b)
        #expect(ShortcutSettings.load(b.defaults)?.keyName == "Q" && ShortcutSettings.load(a.defaults)?.keyName == "A")
        let value = try #require(await cloud.records[id("shortcut.dictation")]?.value)
        #expect(String(decoding: value.bytes, as: UTF8.self) == "{\"keyCode\":12,\"modifiers\":\(controlOption)}")
        try await expectSettled(a, b)
    }

    @Test func aClashingShortcutIsRefusedAndTakenOnceItFits() async throws {
        let a = try mac(), b = try mac()
        try b.shortcut(14, modifiers: controlOption, name: "E")
        try await b.sync()
        try await a.sync()
        try a.shortcut(96, name: "F5")
        a.model.setVoiceEditShortcut(.controlOptionE)
        // B's own dictation shortcut is where A's Edit by voice goes, and B hasn't taken A's yet.
        try b.shortcut(14, modifiers: controlOption, name: "E")
        try await a.sync()
        try await b.sync()
        try await a.sync()
        #expect(VoiceEditShortcut.current(b.defaults) == .controlOptionE && ShortcutSettings.load(b.defaults)?.keyCode == 96)
        try b.shortcut(14, modifiers: controlOption, name: "E")
        a.model.setVoiceEditShortcut(.off)
        try await syncAll(a, b)
        a.model.setVoiceEditShortcut(.controlOptionE)
        try await a.sync()
        // Each Mac changed its dictation shortcut last, so A's Edit by voice clashes with what B holds.
        try b.shortcut(14, modifiers: controlOption, name: "E")
        let report = try await b.sync()
        #expect(report.refused == [id("shortcut.voiceEdit")])
        #expect(VoiceEditShortcut.current(b.defaults) == .off && ShortcutSettings.load(b.defaults)?.keyCode == 14)
        let records = await cloud.records
        try await syncAll(a, b)
        #expect(await cloud.records[id("shortcut.voiceEdit")] == records[id("shortcut.voiceEdit")])
        try b.shortcut(97, name: "F6")
        try await syncAll(b, a)
        #expect(VoiceEditShortcut.current(b.defaults) == .controlOptionE && ShortcutSettings.load(a.defaults)?.keyCode == 97)
    }

    @Test func aRefusingSetterIsTriedAgain() async throws {
        let a = try mac(), b = try mac()
        try await syncAll(a, b)
        let allow = b.model.applyImportedSpeakers
        b.model.applyImportedSpeakers = { _ in "Finish the file transcription first." }
        #expect(a.model.applyImportedSpeakers(true) == nil)
        try await a.sync()
        for _ in 0..<2 {
            let report = try await b.sync()
            #expect(report.refused == [id("files.identifySpeakers")] && report.applied.isEmpty)
        }
        try await a.sync()
        #expect(a.value("files.identifySpeakers") == .bool(true))
        b.model.applyImportedSpeakers = allow
        try await b.sync()
        #expect(b.value("files.identifySpeakers") == .bool(true))
        try await expectSettled(a, b)
    }

    /// As in a settings import, the other shortcuts were checked against the new one.
    @Test func aRefusedDictationShortcutHoldsTheOtherShortcuts() async throws {
        let a = try mac(), b = try mac()
        try await syncAll(a, b)
        let allow = b.model.applyImportedShortcut
        b.model.applyImportedShortcut = { _ in "Finish changing the shortcut first." }
        try a.shortcut(96, name: "F5")
        a.model.setToneShortcut(.controlOption, for: .formal)
        try await a.sync()
        try await b.sync()
        #expect(ToneShortcut.current(.formal, in: b.defaults) == .off && ShortcutSettings.load(b.defaults) == nil)
        b.model.applyImportedShortcut = allow
        try await b.sync()
        #expect(ToneShortcut.current(.formal, in: b.defaults) == .controlOption && ShortcutSettings.load(b.defaults)?.keyCode == 96)
    }

    enum Blocker: CaseIterable { case busyApp, fileQueue, draft }

    private func block(_ mac: Mac, _ blocker: Blocker, _ isBlocked: Bool) {
        switch blocker {
        case .busyApp: mac.model.importBlocker = { isBlocked ? "Finish or cancel the current dictation first." : nil }
        case .fileQueue: mac.isFileQueueBusy = isBlocked
        case .draft:
            if isBlocked {
                mac.model.keepInstructions(StyleInstructionsEditor.global, "typed", saved: "")
            } else {
                mac.model.discardUnsavedDraft()
            }
        }
    }

    @Test(arguments: Blocker.allCases, [false, true])
    private func nothingIsAppliedWhileBlocked(_ blocker: Blocker, afterTheFirstCheck: Bool) async throws {
        let a = try mac(), b = try mac()
        try await syncAll(a, b)
        a.model.setFillers(false)
        try await a.sync()
        if afterTheFirstCheck {
            b.hooks.on(.beforeWrite) { block(b, blocker, true) }
        } else {
            block(b, blocker, true)
        }
        let report = try await b.sync()
        #expect(report.isPutOff && report.applied.isEmpty)
        #expect(CleanupSettings.load(b.defaults).fillers)
        block(b, blocker, false)
        try await syncAll(b, a)
        #expect(!CleanupSettings.load(b.defaults).fillers && !CleanupSettings.load(a.defaults).fillers)
    }

    @Test func aNewerAppsSettingAndValueAreLeftInICloud() async throws {
        let a = try mac()
        await cloud.put(newer("true"), at: id("future.switch"))
        await cloud.put(newer("\"hologram\""), at: id("pill.style"))
        // A tone with a part this version doesn't know would be dropped by saving it.
        await cloud.put(
            newer("{\"capitalisation\":\"lowercase\",\"endingPunctuation\":\"keep\",\"excited\":false,\"shout\":true}"),
            at: id("cleanup.defaultTone"))
        let records = await cloud.records
        for _ in 0..<3 {
            let report = try await a.sync()
            #expect(report.refused == [id("future.switch"), id("pill.style"), id("cleanup.defaultTone")])
        }
        #expect(PillSkinPreference.current(a.defaults) == .classic && CleanupSettings.load(a.defaults).style.capitalisation == .sentence)
        for (name, record) in records { #expect(await cloud.records[name] == record) }
    }

    /// The app was newer, and then an older one opened the same memory and preferences.
    @Test func aDowngradeKeepsWhatTheNewerAppSynced() async throws {
        let a = try mac("a")
        try await a.sync()
        let unknown = newer("true"), value = newer("\"hologram\"")
        await cloud.put(unknown, at: id("future.switch"))
        await cloud.put(value, at: id("pill.style"))
        try a.remember(unknown, at: id("future.switch"))
        try a.remember(value, at: id("pill.style"))
        a.defaults.set("hologram", forKey: PillSkinPreference.key)
        try await a.sync()
        try await a.runner.notice()
        try await a.sync()
        #expect(await cloud.records[id("future.switch")] == unknown)
        #expect(await cloud.records[id("pill.style")] == value)
        #expect(a.memory?.entries[id("future.switch")]?.record == unknown)
        // A choice made on this version is still an edit.
        a.model.setSkin(.hifi)
        try await a.sync()
        #expect(await cloud.records[id("pill.style")]?.value == SyncValue(Data("\"hifi\"".utf8)))
    }

    @Test(arguments: ["cleanup.removeFillers", "future.switch"])
    func aDeleteMarkerFromElsewhereIsIgnored(_ name: String) async throws {
        let a = try mac("a")
        a.model.setFillers(false)
        try await a.sync()
        let held = newer("false")
        if name == "future.switch" {
            await cloud.put(held, at: id(name))
            try a.remember(held, at: id(name))
        }
        let before = try #require(a.memory?.entries[id(name)])
        await cloud.put(newer(nil, than: await cloud.records[id(name)]), at: id(name))
        for _ in 0..<2 {
            let report = try await a.sync()
            #expect(report.refused == [id(name)])
        }
        #expect(a.memory?.entries[id(name)]?.record == before.record)
        #expect(!CleanupSettings.load(a.defaults).fillers)
    }

    /// A setter writes nothing when the model already holds the value, so the model has to be read again first.
    @Test func aValueSavedBehindTheModelIsStillReplaced() async throws {
        let a = try mac(), b = try mac()
        try await syncAll(a, b)
        DictationLanguageSetting.set(try #require(DictationLanguageSetting(pickerValue: "fr")), in: b.defaults)
        try await b.sync()
        try await a.sync()
        a.model.setDictationLanguage(.auto)
        try await a.sync()
        try await b.sync()
        #expect(DictationLanguageSetting.load(b.defaults) == .auto)
    }

    @Test(arguments: [false, true])
    func erasedPreferencesDontResetTheOtherMac(noticesFirst: Bool) async throws {
        let a = try mac("a"), b = try mac("b")
        a.fixture.changeEverything()
        try await syncAll(a, b)
        let values = b.values()
        let oldID = try #require(a.memory?.macID)
        a.erasePreferences()
        if noticesFirst {
            await cloud.set(isDown: true)
            await #expect(throws: Cloud.Offline.self) { try await a.sync() }
            try await a.runner.notice()
            await cloud.set(isDown: false)
        }
        try await syncAll(a, b)
        #expect(a.memory?.macID != oldID)
        for (name, value) in values { #expect(a.value(name) == value && b.value(name) == value, "\(name)") }
    }

    @Test func preferencesErasedDuringARunResetNothing() async throws {
        let a = try mac("a"), b = try mac("b")
        a.model.setFillers(false)
        try await syncAll(a, b)
        a.model.setNumbers(false)
        try await a.sync()
        b.hooks.on(.beforeWrite) { b.erasePreferences() }
        try await b.sync()
        try await syncAll(b, a)
        for mac in [a, b] {
            #expect(!CleanupSettings.load(mac.defaults).fillers && !CleanupSettings.load(mac.defaults).numbers)
        }
    }

    @Test(arguments: [SyncRunner.Step.savedBeforeWriting, .wrote(.setting), .savedAfterWriting, .sent, .savedAfterSending])
    func aStopAfterAnyStepLosesNothing(_ stop: SyncRunner.Step) async throws {
        let a = try mac("a"), b = try mac("b")
        a.model.setFillers(false)
        a.model.setLevel(.medium)
        try await syncAll(a, b)
        // One goes back to its default, and one moves on.
        a.model.setFillers(true)
        a.model.setLevel(.off)
        try await a.sync()
        b.model.setNumbers(false)
        await b.runner.onStep { if $0 == stop { throw Stopped() } }
        await #expect(throws: Stopped.self) { try await b.sync() }
        await b.runner.onStep { _ in }
        a.model.setFillers(false)
        a.model.setLevel(.medium)
        try await a.sync()
        try await syncAll(b, a)
        for mac in [a, b] {
            let saved = CleanupSettings.load(mac.defaults)
            #expect(!saved.fillers && !saved.numbers && saved.level == .medium)
        }
    }

    @Test func whatIsntFlushedIsntSavedAsWritten() async throws {
        let a = try mac("a"), b = try mac("b")
        try await syncAll(a, b)
        a.model.setFillers(false)
        try await a.sync()
        b.model.setNumbers(false)
        let records = await cloud.records
        b.isFlushing = false
        await #expect(throws: SyncStop.unconfirmed) { try await b.sync() }
        #expect(b.memory?.writing.isEmpty == false)
        // Still pending, so it's flushed before it's used.
        await #expect(throws: SyncStop.unconfirmed) { try await b.runner.notice() }
        #expect(await cloud.records == records)
        b.isFlushing = true
        try await syncAll(b, a)
        #expect(!CleanupSettings.load(a.defaults).numbers && !CleanupSettings.load(b.defaults).fillers)
        #expect(b.memory?.writing.isEmpty == true)
    }

    @Test func aChangeBetweenThePlanAndTheWriteIsKept() async throws {
        let a = try mac("a"), b = try mac("b")
        try await syncAll(a, b)
        a.model.setLevel(.medium)
        try await a.sync()
        b.hooks.on(.beforeWrite) { b.model.setLevel(.off) }
        let report = try await b.sync()
        #expect(report.applied.isEmpty && !report.isStale)
        try await syncAll(a, b)
        #expect(CleanupSettings.load(a.defaults).level == .off && CleanupSettings.load(b.defaults).level == .off)
    }

    @Test func goingBackToTheDefaultDuringAFirstSyncIsAnEdit() async throws {
        let a = try mac("a")
        a.model.setFillers(false)
        a.hooks.on(.beforeWrite) { a.model.setFillers(true) }
        try await a.sync()
        #expect(await cloud.records[id("cleanup.removeFillers")]?.value == SyncValue(Data("true".utf8)))
    }

    /// iCloud's value is about to replace the one read, which first-sync noticing hasn't put in memory.
    @Test func goingBackToTheDefaultAsICloudsValueArrivesBeatsIt() async throws {
        let a = try mac("a"), b = try mac("b")
        b.model.setLevel(.medium)
        try await b.sync()
        a.model.setLevel(.off)
        a.hooks.on(.beforeWrite) { a.model.setLevel(.light) }
        try await a.sync()
        try await syncAll(a, b)
        #expect(CleanupSettings.load(a.defaults).level == .light && CleanupSettings.load(b.defaults).level == .light)
    }

    enum Ending: CaseIterable { case turnOff, reset }

    @Test(arguments: Ending.allCases, Point.allCases)
    private func aRunEndedAtAWaitSavesNothingMore(_ ending: Ending, at point: Point) async throws {
        let a = try mac("a"), b = try mac("b")
        try await syncAll(a, b)
        a.model.setFillers(false)
        try await a.sync()
        b.model.setNumbers(false)
        let records = await cloud.records
        let saved = OSAllocatedUnfairLock<SyncMemory?>(initialState: nil)
        b.hooks.on(point) {
            if ending == .turnOff { await b.runner.turnOff() } else { try await b.runner.reset() }
            let memory = b.memory
            saved.withLock { $0 = memory }
        }
        let report = try await b.sync()
        #expect(report.applied.isEmpty)
        #expect(b.memory == saved.withLock { $0 })
        if ending == .reset { #expect(b.memory == nil) }
        #expect(await cloud.records == records)
    }

    @Test(arguments: Ending.allCases, [Point.beforeRead, .afterRead])
    private func aNoticeEndedAtAWaitSavesNothing(_ ending: Ending, at point: Point) async throws {
        let a = try mac("a")
        try await a.sync()
        a.model.setFillers(false)
        let saved = OSAllocatedUnfairLock<SyncMemory?>(initialState: nil)
        a.hooks.on(point) {
            if ending == .turnOff { await a.runner.turnOff() } else { try await a.runner.reset() }
            let memory = a.memory
            saved.withLock { $0 = memory }
        }
        try await a.runner.notice()
        #expect(a.memory == saved.withLock { $0 })
    }

    @Test func aNoticeDuringARunAsksForAnother() async throws {
        let a = try mac("a")
        let before = OSAllocatedUnfairLock<(SyncMemory?, SyncMemory?)>(initialState: (nil, nil))
        a.model.setFillers(false)
        a.hooks.on(.beforeWrite) {
            let first = a.memory
            try await a.runner.notice()
            let second = a.memory
            before.withLock { $0 = (first, second) }
        }
        try await a.sync()
        #expect(before.withLock { $0.0 == $0.1 })
        #expect(await cloud.fetches == 2)
        #expect(await cloud.records[id("cleanup.removeFillers")] != nil)
    }

    @Test func aRunAskedForDuringANoticeFollowsIt() async throws {
        let a = try mac("a")
        a.model.setFillers(false)
        a.hooks.on(.afterRead) {
            let queued = try await a.runner.sync()
            #expect(queued == nil)
        }
        try await a.runner.notice()
        #expect(await cloud.fetches == 1)
        #expect(await cloud.records[id("cleanup.removeFillers")] != nil)
    }
}
