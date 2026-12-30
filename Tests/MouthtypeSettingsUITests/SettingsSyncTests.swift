import Foundation
import MouthtypeTestSupport
import Testing
import os

@testable import MouthtypeCore
@testable import MouthtypeMac

/// iCloud: it saves a record only over the one the sender expected.
actor Cloud: SyncTransport {
    struct Offline: Error {}

    var records: [SyncID: SyncRecord] = [:]
    var fetches = 0
    var sends = 0
    var isDown = false
    private var losesReply = false
    var duringFetch: (@Sendable () async throws -> Void)?
    var duringSend: (@Sendable () async throws -> Void)?

    func during(fetch: @escaping @Sendable () async throws -> Void) { duringFetch = fetch }

    func during(send: @escaping @Sendable () async throws -> Void) { duringSend = send }

    func set(isDown: Bool) { self.isDown = isDown }
    /// The next send is saved, and the sender doesn't hear of it.
    func loseReply() { losesReply = true }
    func put(_ record: SyncRecord, at id: SyncID) { records[id] = record }

    func fetch() async throws -> [SyncID: SyncRecord] {
        fetches += 1
        try await duringFetch?()
        if isDown { throw Offline() }
        return records
    }

    func send(_ sends: [SyncSend]) async throws -> Set<SyncID> {
        self.sends += 1
        try await duringSend?()
        var accepted: Set<SyncID> = []
        for send in sends where records[send.id] == send.expected {
            records[send.id] = send.record
            accepted.insert(send.id)
        }
        if losesReply {
            losesReply = false
            throw Offline()
        }
        return accepted
    }
}

/// Every read is a second later than the last, so what's done later is later.
final class Clock: Sendable {
    private let seconds = OSAllocatedUnfairLock(initialState: 1_000.0)
    func now() -> Date {
        Date(
            timeIntervalSince1970: seconds.withLock {
                $0 += 1; return $0
            })
    }
}

struct Stopped: Error {}

enum Point: CaseIterable, Sendable {
    case beforeRead, afterRead, beforeWrite, afterWrite
}

/// Runs something on either side of each wait on the area, once.
@MainActor final class Hooks {
    private var actions: [Point: @MainActor () async throws -> Void] = [:]

    func on(_ point: Point, _ action: @escaping @MainActor () async throws -> Void) { actions[point] = action }

    func run(_ point: Point) async throws { try await actions.removeValue(forKey: point)?() }
}

struct Hooked: SyncArea {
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
@MainActor final class Mac {
    let fixture: SettingsTransferFixture
    let folder = TestScratch.folder("settings-sync")
    let hooks = Hooks()
    var isFileQueueBusy = false
    var isFlushing = true
    private(set) var runner: SyncRunner!
    private let cloud: Cloud
    private let clock: Clock
    private let hardware: String

    init(_ cloud: Cloud, _ clock: Clock, _ hardware: String = UUID().uuidString, version: String = "1.0.0") throws {
        let fixture = try SettingsTransferFixture()
        self.fixture = fixture
        self.cloud = cloud
        self.clock = clock
        self.hardware = hardware
        open(version: version)
    }

    /// As launching `version` of the app over the same preferences and memory does.
    func open(version: String) {
        let clock = clock
        let busy = OSAllocatedUnfairLock<(@MainActor () -> (Bool, Bool))?>(initialState: nil)
        let sync = SettingsSync(
            model: fixture.model, isFileQueueBusy: { busy.withLock { $0 }?().0 ?? false }, appVersion: version,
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

extension OSAllocatedUnfairLock where State == Int {
    fileprivate func next() -> Int {
        withLock {
            $0 += 1
            return $0
        }
    }
}

func syncAll(_ macs: Mac...) async throws {
    for _ in 0..<2 {
        for mac in macs { try await mac.sync() }
    }
}

private func id(_ name: String) -> SyncID { SyncID(.setting, name) }

/// A record another Mac made after everything in `older`.
func newer(_ json: String?, than older: SyncRecord? = nil) -> SyncRecord {
    var counters = older?.version.counters ?? [:]
    counters["elsewhere"] = (counters["elsewhere"] ?? 5_000_000_000_000) + 1
    return SyncRecord(
        json.map { SyncValue(Data($0.utf8)) }, editedAt: 5_000_000_000_000, edit: SyncVersion(["elsewhere": 5_000_000_000_000]),
        version: SyncVersion(counters))
}

private let controlOption: UInt64 = 0x40000 | 0x80000

/// The automatic-send settings, which stay on each Mac.
private let sendNames: Set<String> = ["send.shortcut", "send.apps", "send.byVoicePhrases", "send.byVoice"]

@MainActor @Suite(.serialized) struct SettingsSyncTests {
    private let cloud = Cloud()
    private let clock = Clock()

    private func mac(_ hardware: String = UUID().uuidString) throws -> Mac { try Mac(cloud, clock, hardware) }

    /// Nothing more is applied or sent once two Macs agree.
    private func expectSettled(_ macs: Mac...) async throws {
        let records = await cloud.records, sends = await cloud.sends
        for mac in macs {
            let report = try await mac.sync()
            #expect(report == SyncReport())
        }
        #expect(await cloud.records == records)
        #expect(await cloud.sends == sends)
    }

    /// Over every entry there is, so a new one is covered as soon as `changeEverything` changes it.
    @Test func everyPortableSettingReachesTheOtherMacAndGoesBack() async throws {
        let changed = try SettingsTransferFixture()
        changed.changeEverything()
        let values = changed.values()
        changed.tearDown()
        let unset = TestDefaults.make("unset")
        // The style rules and contexts are kinds of their own, and automatic sending stays on each Mac.
        let notSynced = sendNames.union(["style.appRules", "style.contexts"])
        #expect(SettingsSync.settings.map(\.name) == PortableSettings.all.map(\.name).filter { !notSynced.contains($0) })
        for setting in PortableSettings.all {
            let cloud = Cloud()
            let a = try Mac(cloud, clock), b = try Mac(cloud, clock)
            let new = try #require(values[setting.name])
            let old = try #require(setting.read(unset))
            #expect(new != old, "changeEverything must change \(setting.name)")
            #expect(setting.apply(new, a.model) == nil, "\(setting.name)")
            try await syncAll(a, b)
            guard SettingsSync.settings.contains(where: { $0.name == setting.name }) else {
                let expected = sendNames.contains(setting.name) ? old : a.value(setting.name)
                #expect(await cloud.records[id(setting.name)] == nil && b.value(setting.name) == expected, "\(setting.name)")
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
        #expect(await cloud.records.keys.allSatisfy { StyleSync.kinds.contains($0.kind) || $0.kind == .setting && names.contains($0.key) })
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

    enum Blocker: CaseIterable { case busyApp, fileQueue, draft, spokenDraft }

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
        case .spokenDraft: mac.model.spokenSendDraft = isBlocked ? "typed" : nil
        }
    }

    @Test(arguments: Blocker.allCases, [false, true])
    private func nothingIsAppliedWhileBlocked(_ blocker: Blocker, afterTheFirstCheck: Bool) async throws {
        let a = try mac(), b = try mac()
        // Its phrases field only shows, and only counts, with this on.
        b.model.setSpokenSendEnabled(true)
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

    @Test func aNameFromANewerMacIsntDeleted() async throws {
        let a = try mac("a")
        try await a.sync()
        let unknown = newer("true")
        await cloud.put(unknown, at: id("future.switch"))
        try a.remember(unknown, at: id("future.switch"))
        a.model.setFillers(false)
        try await a.sync()
        #expect(await cloud.records[id("future.switch")] == unknown)
        #expect(a.memory?.entries[id("future.switch")]?.record == unknown)
    }

    @Test func anOlderAppStopsAndAnUpgradeChangesNothing() async throws {
        let a = try mac("a"), b = try mac("b")
        a.fixture.changeEverything()
        try await syncAll(a, b)
        let records = await cloud.records, memory = a.memory, fetched = a.values(), other = b.values()
        // It stops before it reads a preference, so what the newer one saved is all still there afterwards.
        a.open(version: "0.9.9")
        await #expect(throws: SyncStop.newerMemory(SyncMemory.currentFormat)) { try await a.sync() }
        await #expect(throws: SyncStop.newerMemory(SyncMemory.currentFormat)) { try await a.runner.notice() }
        #expect(a.memory == memory)
        #expect(await cloud.records == records)
        a.open(version: "1.0.0")
        try await expectSettled(a, b)
        #expect(a.values() == fetched && b.values() == other)
    }

    @Test(arguments: [
        ("1.0.0", "1.0.0", false), ("0.9.0", "0.14.0", false), ("0.14.0", "0.9.0", true), ("1.0.0", "1.0.0-rc.1", true),
        ("1.0.0-rc.1", "1.0.0", false), ("1.0.0-rc.10", "1.0.0-rc.2", true), ("1.0.0-beta.1", "1.0.0-alpha.3", true),
        ("1.0.0", "dev", true), ("dev", "1.0.0", false),
    ])
    func syncStopsOnlyForAnOlderApp(synced: String, app: String, isStopped: Bool) async throws {
        let a = try Mac(cloud, clock, version: synced)
        try await a.sync()
        a.open(version: app)
        if isStopped {
            await #expect(throws: SyncStop.newerMemory(SyncMemory.currentFormat)) { try await a.sync() }
        } else {
            try await a.sync()
        }
    }

    @Test func theNewestVersionThatHasSyncedIsTheOneKept() async throws {
        let a = try Mac(cloud, clock, version: "0.9.0")
        for version in ["0.9.0", "1.0.0"] {
            a.open(version: version)
            try await a.sync()
        }
        a.open(version: "0.9.0")
        await #expect(throws: SyncStop.newerMemory(SyncMemory.currentFormat)) { try await a.sync() }
    }

    /// The setter refuses iCloud's first value, so the name is only in memory's note of that.
    @Test func goingBackToTheDefaultAfterARefusedFirstSyncBeatsICloud() async throws {
        let a = try mac("a"), b = try mac("b")
        try b.shortcut(96, name: "F5")
        try await b.sync()
        try a.shortcut(97, name: "F6")
        let allow = a.model.applyImportedShortcut
        a.model.applyImportedShortcut = { _ in "Finish changing the shortcut first." }
        #expect(try await a.sync().refused == [id("shortcut.dictation")])
        a.model.applyImportedShortcut = allow
        #expect(allow(nil) == nil)
        try await syncAll(a, b)
        #expect(ShortcutSettings.load(a.defaults) == nil && ShortcutSettings.load(b.defaults) == nil)
    }

    /// The notice can't save while the run waits, and both fetches fail. The edit still keeps the time it was noticed.
    @Test func aNoticeDuringAFailingRunKeepsTheEditsTime() async throws {
        let a = try mac("a"), b = try mac("b")
        try await syncAll(a, b)
        a.model.setLevel(.medium)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let runner = a.runner!
        await cloud.during(fetch: {
            guard
                calls.withLock({
                    $0 += 1; return $0
                }) == 1
            else { return }
            try await runner.notice()
        })
        await cloud.set(isDown: true)
        await #expect(throws: Cloud.Offline.self) { try await a.sync() }
        #expect(calls.withLock { $0 } == 2)
        #expect(a.memory?.entries[id("cleanup.level")]?.record.value == SyncValue(Data("\"medium\"".utf8)))
        await cloud.set(isDown: false)
        b.model.setLevel(.off)
        try await b.sync()
        try await syncAll(a, b)
        #expect(CleanupSettings.load(a.defaults).level == .off && CleanupSettings.load(b.defaults).level == .off)
    }

    @Test(arguments: Ending.allCases)
    private func aRunEndedDuringAQueuedNoticeGoesNoFurther(_ ending: Ending) async throws {
        let a = try mac("a")
        try await a.sync()
        a.model.setFillers(false)
        let memory = a.memory, fetches = await cloud.fetches, sends = await cloud.sends
        let runner = a.runner!
        let calls = OSAllocatedUnfairLock(initialState: 0)
        await cloud.during(fetch: {
            guard calls.next() == 1 else { return }
            try await runner.notice()
            throw Cloud.Offline()
        })
        a.hooks.on(.beforeRead) {
            if ending == .turnOff { await a.runner.turnOff() } else { try await a.runner.reset() }
        }
        try await a.sync()
        #expect(await cloud.fetches == fetches + 1)
        #expect(await cloud.sends == sends)
        #expect(a.memory == (ending == .reset ? nil : memory))
    }

    @Test func aNoticeThatCouldntBeReadIsTakenInNextTime() async throws {
        let a = try mac("a")
        try await a.sync()
        a.model.setFillers(false)
        a.isFlushing = false
        await #expect(throws: SyncStop.unconfirmed) { try await a.runner.notice() }
        a.isFlushing = true
        await cloud.set(isDown: true)
        await #expect(throws: Cloud.Offline.self) { try await a.sync() }
        #expect(a.memory?.entries[id("cleanup.removeFillers")]?.record.value == SyncValue(Data("false".utf8)))
    }

    /// The edit is noticed before the retry goes to iCloud, so what another Mac does while it's there is later.
    @Test func aChangeNoticedDuringAWriteIsOlderThanOneMadeDuringTheRetry() async throws {
        let a = try mac("a"), b = try mac("b")
        try await syncAll(a, b)
        a.model.setFillers(false)
        let runner = a.runner!
        let calls = OSAllocatedUnfairLock(initialState: 0)
        await cloud.during(fetch: {
            switch calls.next() {
            case 1: try await runner.notice()
            case 2:
                await b.model.setLevel(.off)
                try await b.sync()
            default: break
            }
        })
        a.hooks.on(.beforeWrite) { a.model.setLevel(.medium) }
        try await a.sync()
        try await syncAll(a, b)
        #expect(CleanupSettings.load(a.defaults).level == .off && CleanupSettings.load(b.defaults).level == .off)
    }

    /// Nothing has been written, and the note of what was about to be says which value the user went back from.
    @Test func goingBackToTheDefaultAfterAStopBeforeAFirstSyncWritesBeatsICloud() async throws {
        let a = try mac("a"), b = try mac("b")
        a.model.setLevel(.medium)
        try await a.sync()
        b.model.setLevel(.off)
        await b.runner.onStep { if $0 == .savedBeforeWriting { throw Stopped() } }
        await #expect(throws: Stopped.self) { try await b.sync() }
        await b.runner.onStep { _ in }
        b.model.setLevel(.light)
        try await syncAll(b, a)
        #expect(CleanupSettings.load(a.defaults).level == .light && CleanupSettings.load(b.defaults).level == .light)
    }

    @Test(arguments: Ending.allCases)
    private func aNoticeDueIsDroppedWhenTheRunIsEnded(_ ending: Ending) async throws {
        let a = try mac("a")
        try await a.sync()
        a.model.setFillers(false)
        let saved = OSAllocatedUnfairLock<SyncMemory?>(initialState: nil)
        a.hooks.on(.beforeRead) {
            try await a.runner.notice()
            if ending == .turnOff { await a.runner.turnOff() } else { try await a.runner.reset() }
            let memory = a.memory
            saved.withLock { $0 = memory }
        }
        try await a.sync()
        #expect(a.memory == saved.withLock { $0 })
        guard ending == .reset else { return }
        await cloud.set(isDown: true)
        await #expect(throws: Cloud.Offline.self) { try await a.sync() }
        #expect(a.memory == nil)
    }

    /// Set, and not on the disk: the key that says so has to be there before memory is.
    @Test func nothingIsSavedUntilTheDefaultsAreFlushed() async throws {
        let a = try mac("a")
        a.isFlushing = false
        for _ in 0..<2 {
            await #expect(throws: SyncStop.unconfirmed) { try await a.sync() }
            #expect(a.memory == nil)
        }
        a.isFlushing = true
        try await a.sync()
        #expect(a.memory != nil)
    }

    @Test func twoSpellingsOfAnAccentAreTheSameRecord() async throws {
        let a = try mac("a"), b = try mac("b")
        a.model.setInstructions("Cafe\u{301}")
        b.model.setInstructions("Caf\u{E9}")
        try await syncAll(a, b)
        let value = try #require(await cloud.records[id("cleanup.instructions")]?.value)
        #expect(value.bytes == Data("\"Caf\u{E9}\"".utf8))
        try await expectSettled(a, b)
    }

    @Test(arguments: [
        ("text.font", "{\"choice\":\"custom\",\"family\":\" Menlo \"}"), ("text.roleFonts", "{\"heading\":\"Menlo \"}"),
    ])
    func aFontFamilyWithSpacesAroundItIsRefused(_ name: String, _ json: String) async throws {
        let a = try mac("a")
        await cloud.put(newer(json), at: id(name))
        #expect(try await a.sync().refused == [id(name)])
        #expect(TextFontPreference.current(a.defaults) == .systema && TextFontOverrides.load(a.defaults).families.isEmpty)
    }

    /// Import keeps a padded text font, so one can be saved here. It's sent once, and the other Mac leaves it.
    @Test func aPaddedTextFontSavedHereIsSentOnce() async throws {
        let a = try mac("a"), b = try mac("b")
        try await syncAll(a, b)
        a.defaults.set("custom", forKey: TextFontPreference.key)
        a.defaults.set("Menlo ", forKey: TextFontPreference.familyKey)
        a.model.refresh()
        try await a.sync()
        let records = await cloud.records, sends = await cloud.sends
        #expect(records[id("text.font")]?.value != nil)
        for _ in 0..<2 {
            #expect(try await b.sync().refused == [id("text.font")])
            #expect(try await a.sync() == SyncReport())
        }
        #expect(await cloud.records == records)
        #expect(await cloud.sends == sends)
        #expect(TextFontPreference.current(a.defaults) == .custom("Menlo "))
        #expect(TextFontPreference.current(b.defaults) == .systema)
    }

    /// A new `send.` setting fails here until someone decides whether it syncs: one that stays goes in `sendNames` and
    /// `SettingsSync`, one that syncs in `synced`.
    @Test func everySendSettingHasBeenDecided() {
        let synced: Set<String> = []
        #expect(Set(PortableSettings.all.map(\.name).filter { $0.hasPrefix("send.") }) == sendNames.union(synced))
    }

    @Test func automaticSendingStaysOnEachMac() async throws {
        let a = try mac("a"), b = try mac("b")
        a.model.setSendChord(.controlReturn)
        a.model.addSendAfterInsert(bundleID: "test.one")
        a.model.setSpokenSendPhrases("ship it")
        a.model.setSpokenSendEnabled(true)
        b.model.addSendAfterInsert(bundleID: "test.two")
        b.model.setSpokenSendPhrases("off you go")
        let mine = sendNames.map { a.value($0) }, theirs = sendNames.map { b.value($0) }
        for (first, second) in zip(mine, theirs) { #expect(first != nil && second != nil) }
        try await syncAll(a, b)
        #expect(await cloud.records.keys.allSatisfy { !sendNames.contains($0.key) })
        #expect(sendNames.map { a.value($0) } == mine)
        #expect(sendNames.map { b.value($0) } == theirs)
        try await expectSettled(a, b)
    }

    @Test func sendRecordsAlreadyInICloudAreLeftAlone() async throws {
        let a = try mac("a")
        let values = sendNames.map { a.value($0) }
        for (name, json) in [
            ("send.shortcut", "\"controlReturn\""), ("send.apps", "[\"test.send\"]"), ("send.byVoicePhrases", "[\"ship it\"]"),
            ("send.byVoice", "true"),
        ] {
            await cloud.put(newer(json), at: id(name))
        }
        let records = await cloud.records
        #expect(try await a.sync().refused.isEmpty)
        let sends = await cloud.sends
        #expect(try await a.sync() == SyncReport())
        #expect(await cloud.sends == sends)
        #expect(sendNames.map { a.value($0) } == values)
        // Nor does a choice made here afterwards replace them.
        a.model.setSpokenSendEnabled(true)
        a.model.addSendAfterInsert(bundleID: "test.one")
        try await expectSettled(a)
        for (name, record) in records { #expect(await cloud.records[name] == record) }
    }

    @Test func aListTakesAddedAndRemovedApps() async throws {
        let a = try mac("a")
        a.model.addTypedDelivery(bundleID: "test.one")
        a.model.addTypedDelivery(bundleID: "test.two")
        try await a.sync()
        var records = await cloud.records
        await cloud.put(newer("[\"test.two\",\"test.zed\"]", than: records[id("delivery.typedApps")]), at: id("delivery.typedApps"))
        #expect(try await a.sync().refused.isEmpty)
        #expect(a.value("delivery.typedApps") == .array([.string("test.two"), .string("test.zed")]))
        records = await cloud.records
        await cloud.put(newer("[\"test.two\"]", than: records[id("delivery.typedApps")]), at: id("delivery.typedApps"))
        #expect(try await a.sync().refused.isEmpty)
        #expect(a.value("delivery.typedApps") == .array([.string("test.two")]))
    }

    /// The only change the plan holds is refused, so nothing is done. A later one that goes through is worked out as usual.
    @Test func aChangeThatIsHeldBackTouchesNothing() async throws {
        let a = try mac("a")
        try await a.sync()
        a.model.keepInstructions(StyleInstructionsEditor.global, "x ", saved: "x")
        let refreshes = a.model.refreshCount
        await cloud.put(newer("\"hologram\""), at: id("pill.style"))
        try await a.sync()
        #expect(a.model.refreshCount == refreshes && !a.model.instructionDrafts.isEmpty)
        await cloud.put(newer("false"), at: id("cleanup.removeFillers"))
        try await a.sync()
        #expect(!CleanupSettings.load(a.defaults).fillers && a.model.instructionDrafts.isEmpty)
        #expect(PillSkinPreference.current(a.defaults) == .classic)
    }

    @Test func nothingToChangeTouchesNothing() async throws {
        let a = try mac("a")
        try await a.sync()
        a.model.keepInstructions(StyleInstructionsEditor.global, "x ", saved: "x")
        let refreshes = a.model.refreshCount
        await cloud.put(newer("true"), at: id("future.switch"))
        await cloud.put(newer("\"hologram\""), at: id("pill.style"))
        try await a.sync()
        #expect(a.model.refreshCount == refreshes && !a.model.instructionDrafts.isEmpty)
    }

    @Test func macsWithDifferentLanguagesSettleOnOneList() async throws {
        let a = try mac("a"), b = try mac("b")
        // What each app saves at its first launch.
        a.model.setAutoDetectLanguages(DictationLanguageSetting.macCandidates(preferredLanguages: ["fr-FR"]))
        b.model.setAutoDetectLanguages(DictationLanguageSetting.macCandidates(preferredLanguages: ["de-DE", "ja-JP"]))
        try await syncAll(a, b)
        #expect(DictationLanguageSetting.candidates(defaults: a.defaults) == [.french, .english])
        #expect(DictationLanguageSetting.candidates(defaults: b.defaults) == [.french, .english])
        try await expectSettled(a, b)
    }

    /// As Migration Assistant leaves it: the same preferences and memory on other hardware.
    @Test func aCopiedMacTakesANewIDForItsSettings() async throws {
        let a = try mac("a")
        a.model.setFillers(false)
        try await a.sync()
        let copy = try mac("copy")
        try FileManager.default.createDirectory(at: copy.folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: a.folder.appendingPathComponent(SettingsSync.fileName), to: copy.folder.appendingPathComponent(SettingsSync.fileName))
        copy.defaults.setPersistentDomain(try #require(a.defaults.persistentDomain(forName: a.fixture.suite)), forName: copy.fixture.suite)
        copy.model.refresh()
        try await copy.sync()
        #expect(copy.memory?.macID != a.memory?.macID)
        copy.model.setNumbers(false)
        a.model.setSounds(false)
        try await syncAll(copy, a)
        try await expectSettled(a, copy)
        #expect(!CleanupSettings.load(a.defaults).numbers && !SoundPreference.isEnabled(copy.defaults))
    }

    @Test func whatStaysOnTheMacChangesNoRecord() async throws {
        let a = try mac("a")
        a.fixture.changeEverything()
        try await a.sync()
        let records = await cloud.records
        for key in PortableSettings.excluded.keys where key != SettingsSync.readKey { a.defaults.set("1", forKey: key) }
        a.model.refresh()
        try await expectSettled(a)
        for key in PortableSettings.excluded.keys where key != SettingsSync.readKey { a.defaults.set(true, forKey: key) }
        a.model.refresh()
        try await expectSettled(a)
        #expect(await cloud.records == records)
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

    /// The setting is at its default here, so it reads the same after the preferences are erased.
    @Test func aSettingEditedAfterPreferencesAreErasedBeforeAWriteIsKept() async throws {
        let a = try mac("a"), b = try mac("b")
        try await syncAll(a, b)
        a.model.setLevel(.medium)
        try await a.sync()
        b.hooks.on(.beforeWrite) { b.erasePreferences() }
        try await b.sync()
        b.model.setLevel(.light)
        try await syncAll(b, a)
        for mac in [a, b] { #expect(CleanupSettings.load(mac.defaults).level == .light) }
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
        // It stops flushing between the read and the write.
        b.hooks.on(.beforeWrite) { b.isFlushing = false }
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

    /// In a first sync the reread goes into memory, so it has to be on the disk as much as a first read does.
    @Test func aRereadThatCantBeFlushedIsntNoted() async throws {
        let a = try mac("a")
        a.model.setFillers(false)
        a.hooks.on(.beforeWrite) {
            a.model.setLevel(.medium)
            a.isFlushing = false
        }
        await #expect(throws: SyncStop.unconfirmed) { try await a.sync() }
        #expect(a.memory?.entries[id("cleanup.level")] == nil)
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

    /// The value is already iCloud's, so no note of a write or a send holds the name while another setting is being sent.
    @Test func goingBackToTheDefaultFromICloudsOwnValueDuringAFirstSyncIsAnEdit() async throws {
        let a = try mac("a"), b = try mac("b")
        b.model.setLevel(.medium)
        try await b.sync()
        a.model.setLevel(.medium)
        a.model.setNumbers(false)
        a.hooks.on(.beforeWrite) { a.model.setLevel(.light) }
        try await a.sync()
        try await syncAll(a, b)
        #expect(CleanupSettings.load(a.defaults).level == .light && CleanupSettings.load(b.defaults).level == .light)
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

    @Test func anEditIsDatedFromBeforeItsReadWaited() async throws {
        let a = try mac("a")
        try await a.sync()
        a.model.setFillers(false)
        let clock = clock
        let heldUntil = OSAllocatedUnfairLock<Date?>(initialState: nil)
        a.hooks.on(.afterRead) {
            let later = clock.now()
            heldUntil.withLock { $0 = later }
        }
        try await a.runner.notice()
        let later = try #require(heldUntil.withLock { $0 })
        let editedAt = try #require(a.memory?.entries[id("cleanup.removeFillers")]?.record.editedAt)
        #expect(editedAt < Int64(later.timeIntervalSince1970 * 1000))
    }

    /// Starts a notice during A's wait on iCloud and holds its read until well after the wait, so a run that didn't wait for
    /// it would be saved over.
    @Test(arguments: [false, true], [false, true])
    func whatARunSavesAfterAWaitIsntSavedOver(duringSend: Bool, isLost: Bool) async throws {
        let a = try mac("a"), b = try mac("b")
        a.model.setFillers(false)
        try await syncAll(a, b)
        b.model.setNumbers(false)
        try await b.sync()
        a.model.setFillers(true)
        let runner = a.runner!
        let calls = OSAllocatedUnfairLock(initialState: 0), isRead = OSAllocatedUnfairLock(initialState: false)
        let checks = OSAllocatedUnfairLock(initialState: 0)
        let notice = OSAllocatedUnfairLock<Task<Void, any Error>?>(initialState: nil)
        let cloud = cloud
        let typed: @Sendable () async throws -> Void = { @MainActor in
            guard calls.next() == 1 else { return }
            a.model.setFillers(false)
            a.model.setLevel(.medium)
            a.hooks.on(.afterRead) {
                isRead.withLock { $0 = true }
                // The next read comes before the follow-up fetch, and would take the edits in again if they'd been saved over.
                a.hooks.on(.beforeRead) {
                    checks.withLock { $0 += 1 }
                    for (name, value) in [("cleanup.removeFillers", "false"), ("cleanup.level", "\"medium\"")] {
                        #expect(a.memory?.entries[id(name)]?.record.value == SyncValue(Data(value.utf8)), "\(name)")
                    }
                    // A lost send was saved by iCloud all the same.
                    if duringSend, isLost { #expect(await cloud.records[id("cleanup.removeFillers")]?.value == SyncValue(Data("true".utf8))) }
                }
                try await Task.sleep(for: .milliseconds(500))
            }
            let started = Task { try await runner.notice() }
            notice.withLock { $0 = started }
            for _ in 0..<200 where !isRead.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
            #expect(isRead.withLock { $0 }, "the notice wasn't taken in during the wait")
            if isLost {
                if duringSend { await cloud.loseReply() } else { throw Cloud.Offline() }
            }
        }
        if duringSend { await cloud.during(send: typed) } else { await cloud.during(fetch: typed) }
        try await a.sync()
        try await notice.withLock { $0 }?.value
        #expect(checks.withLock { $0 } == 1)
        let records = await cloud.records
        for (name, value) in [("cleanup.removeFillers", "false"), ("cleanup.level", "\"medium\""), ("cleanup.formatNumbers", "false")] {
            #expect(records[id(name)]?.value == SyncValue(Data(value.utf8)), "\(name)")
            #expect(a.memory?.entries[id(name)]?.record == records[id(name)], "\(name)")
            #expect(a.memory?.entries[id(name)]?.isShared == true, "\(name)")
        }
    }

    @Test(arguments: Ending.allCases, [false, true])
    private func aNoticeEndedWhileTheRunWaitsSavesNothing(_ ending: Ending, duringSend: Bool) async throws {
        let a = try mac("a")
        try await a.sync()
        a.model.setFillers(false)
        let runner = a.runner!
        let calls = OSAllocatedUnfairLock(initialState: 0), isRead = OSAllocatedUnfairLock(initialState: false)
        let saved = OSAllocatedUnfairLock<SyncMemory?>(initialState: nil)
        let typed: @Sendable () async throws -> Void = { @MainActor in
            guard calls.next() == 1 else { return }
            a.model.setLevel(.medium)
            a.hooks.on(.afterRead) {
                if ending == .turnOff { await runner.turnOff() } else { try await runner.reset() }
                let memory = a.memory
                saved.withLock { $0 = memory }
                isRead.withLock { $0 = true }
            }
            try await runner.notice()
            #expect(isRead.withLock { $0 }, "the notice wasn't taken in during the wait")
        }
        if duringSend { await cloud.during(send: typed) } else { await cloud.during(fetch: typed) }
        try await a.sync()
        #expect(calls.withLock { $0 } == 1)
        #expect(a.memory == saved.withLock { $0 })
        #expect((a.memory == nil) == (ending == .reset))
    }

    /// Noticed while the run writes, so it's only queued until the send gives it a wait to be taken in.
    @Test func aNoticeQueuedBeforeASendIsTakenInAsItWaits() async throws {
        let a = try mac("a")
        a.model.setFillers(false)
        let runner = a.runner!
        let calls = OSAllocatedUnfairLock(initialState: 0), isSaved = OSAllocatedUnfairLock(initialState: false)
        a.hooks.on(.afterWrite) {
            a.model.setNumbers(false)
            try await runner.notice()
        }
        await cloud.during(send: { @MainActor in
            guard calls.next() == 1 else { return }
            for _ in 0..<200 where a.memory?.entries[id("cleanup.formatNumbers")] == nil { try await Task.sleep(for: .milliseconds(5)) }
            let isThere = a.memory?.entries[id("cleanup.formatNumbers")] != nil
            isSaved.withLock { $0 = isThere }
        })
        try await a.sync()
        #expect(isSaved.withLock { $0 })
    }

    @Test func showingTheShelfFromAnotherMacMarksNothingSeen() async throws {
        let a = try mac("a"), b = try mac("b")
        a.model.stats.achievements.setShelfHidden(true)
        try await syncAll(a, b)
        b.defaults.set(["four_figures": "2026-10-01"], forKey: AchievementStore.earnedKey)
        a.model.stats.achievements.setShelfHidden(false)
        try await syncAll(a, b)
        let store = AchievementStore(defaults: b.defaults)
        #expect(!store.isShelfHidden && store.seen.isEmpty)
    }
}
