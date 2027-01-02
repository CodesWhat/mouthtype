import AppKit
import Foundation
import MouthtypeTestSupport
import ServiceManagement
import Testing
import os

@testable import MouthtypeCore
@testable import MouthtypeMac

private final class NoLogin: LoginItemService {
    var status: SMAppService.Status { .notRegistered }
    func register() throws {}
    func unregister() throws {}
    func openSystemSettings() {}
}

/// Every read is a little later than the last.
private final class Clock: Sendable {
    private let seconds = OSAllocatedUnfairLock(initialState: 1_000.0)
    func now() -> Date {
        Date(
            timeIntervalSince1970: seconds.withLock {
                $0 += 0.001; return $0
            })
    }
    func advance(_ by: Double) { seconds.withLock { $0 += by } }
}

/// The owner's sleeps, each held until the test lets it go.
private final class Sleeper: Sendable {
    private struct Sleeping {
        var id: Int
        var delay: Duration
        var continuation: CheckedContinuation<Void, any Error>
    }
    private struct State {
        var next = 0
        var sleeping: [Sleeping] = []
        var cancelled: Set<Int> = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func sleep(_ delay: Duration) async throws {
        let id = state.withLock {
            $0.next += 1
            return $0.next
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let isCancelled = state.withLock { state in
                    if state.cancelled.contains(id) { return true }
                    state.sleeping.append(Sleeping(id: id, delay: delay, continuation: continuation))
                    return false
                }
                if isCancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let found = state.withLock { state -> Sleeping? in
                state.cancelled.insert(id)
                guard let index = state.sleeping.firstIndex(where: { $0.id == id }) else { return nil }
                return state.sleeping.remove(at: index)
            }
            found?.continuation.resume(throwing: CancellationError())
        }
    }

    var delays: [Duration] { state.withLock { $0.sleeping.map(\.delay) } }

    /// Ends every sleep of this length, and says whether there was one.
    @discardableResult
    func fire(_ delay: Duration) -> Bool {
        let found = state.withLock { state in
            let found = state.sleeping.filter { $0.delay == delay }
            state.sleeping.removeAll { $0.delay == delay }
            return found
        }
        for sleeping in found { sleeping.continuation.resume() }
        return !found.isEmpty
    }
}

/// Holds whoever waits until it's opened.
private final class Gate: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (isOpen: false, arrived: false))
    var hasArrived: Bool { state.withLock { $0.arrived } }
    func open() { state.withLock { $0.isOpen = true } }
    func wait() async {
        state.withLock { $0.arrived = true }
        while !state.withLock({ $0.isOpen }) {
            // Not `Task.sleep`, so a cancelled caller is still held.
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.005) { done.resume() }
            }
        }
    }
}

@MainActor private func until(_ what: String = "", _ condition: () async -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    for _ in 0..<1000 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("timed out waiting \(what)", sourceLocation: sourceLocation)
    throw CancellationError()
}

private final class CountingCenter: NotificationCenter, @unchecked Sendable {
    private let counts = OSAllocatedUnfairLock(initialState: (added: 0, observing: Set<ObjectIdentifier>()))
    var added: Int { counts.withLock { $0.added } }
    /// Added and not yet removed.
    var observing: Int { counts.withLock { $0.observing.count } }

    override func addObserver(
        forName name: NSNotification.Name?, object: Any?, queue: OperationQueue?, using block: @escaping @Sendable (Notification) -> Void
    ) -> any NSObjectProtocol {
        let observer = super.addObserver(forName: name, object: object, queue: queue, using: block)
        let id = ObjectIdentifier(observer)
        counts.withLock {
            $0.added += 1
            $0.observing.insert(id)
        }
        return observer
    }

    override func removeObserver(_ observer: Any) {
        let id = ObjectIdentifier(observer as AnyObject)
        counts.withLock { _ = $0.observing.remove(id) }
        super.removeObserver(observer)
    }
}

private struct HeldReads: SyncArea {
    let base: SettingsSync
    let gate: @MainActor () -> Gate?
    let isCancelled: @MainActor () -> Bool

    var memoryFileName: String { base.memoryFileName }

    nonisolated(nonsending) func read(_ memory: SyncMemory, step: @Sendable (SyncRunner.Step) throws -> Void) async throws -> SyncLocalState? {
        await gate()?.wait()
        if await isCancelled() { throw CancellationError() }
        return try await base.read(memory, step: step)
    }

    nonisolated(nonsending) func write(_ plan: SyncPlan, step: @Sendable (SyncRunner.Step) throws -> Void) async throws -> SyncWriteResult {
        try await base.write(plan, step: step)
    }

    func discardMarkers(after deleteMemory: () throws -> Void) throws { try base.discardMarkers(after: deleteMemory) }
}

/// A Mac with real library files, a settings model over throwaway preferences and an owner on the shared server.
@MainActor private final class Mac {
    let folder = TestScratch.folder("sync-owner")
    let defaults = TestDefaults.make("sync-owner")
    let sleeper = Sleeper()
    let clock: Clock
    let words: FileVocabulary
    let phrases: FilePhrases
    let transforms: CustomTransformStore
    let store: FakeCloudStore
    private(set) var owner: SyncOwner!
    var modelsBuilt = 0
    var storesMade = 0
    var changed: [Set<SyncKind>] = []
    var hasStore = true
    let workspace = CountingCenter()
    /// Holds the settings area's next reads.
    var settingsReadGate: Gate?
    var isSettingsReadCancelled = false
    var hardware: String? = UUID().uuidString
    private(set) lazy var model: SettingsModel = makeModel()

    init(_ server: FakeCloudServer, _ clock: Clock, version: String = "1.0.0", isOn: Bool = false, elsewhere: Bool = false) {
        self.clock = clock
        words = FileVocabulary(url: folder.appendingPathComponent("dictionary.json"))
        phrases = FilePhrases(url: folder.appendingPathComponent("phrases.json"))
        transforms = CustomTransformStore(url: folder.appendingPathComponent("custom-transforms.json"))
        store = server.store()
        if isOn { SyncPreference.set(true, in: defaults) }
        owner = SyncOwner(
            defaults: defaults, folder: elsewhere ? TestScratch.folder("sync-owner-elsewhere") : folder,
            stores: [words, phrases, transforms],
            makeStore: { [unowned self] in
                guard hasStore else { return nil }
                storesMade += 1
                return store
            },
            hardwareID: { [unowned self] in hardware },
            settings: { [unowned self] in
                modelsBuilt += 1
                return model
            },
            isFileQueueBusy: { false }, appVersion: version, now: { clock.now() },
            sleep: { [sleeper] in try await sleeper.sleep($0) }, workspaceNotifications: workspace,
            settingsArea: { [unowned self] in
                HeldReads(base: $0, gate: { self.settingsReadGate }, isCancelled: { self.isSettingsReadCancelled })
            },
            librariesChanged: { [unowned self] kinds in
                changed.append(kinds)
                model.spellings?.reload()
                model.phrases?.reload()
                model.customTransforms?.reload()
            })
    }

    func release() { owner = nil }

    /// How many open descriptors are on this Mac's library folder.
    var folderDescriptors: Int {
        guard let real = realpath(folder.path, nil) else { return 0 }
        defer { free(real) }
        let path = String(decoding: Data(bytes: real, count: strlen(real)), as: UTF8.self)
        return (0..<1024).count { descriptor in
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            return fcntl(Int32(descriptor), F_GETPATH, &buffer) == 0 && strcmp(buffer, path) == 0
        }
    }

    private func makeModel() -> SettingsModel {
        SettingsModel(
            defaults: defaults, loginItem: LoginItem(service: NoLogin()),
            microphone: MicrophoneSettingsModel(defaults: defaults, devices: { [] }, defaultInput: { 0 }, onReadyChanged: {}),
            stats: StatsModel(observing: false, defaults: defaults), spellings: SpellingEditor(store: words),
            phrases: PhraseEditor(store: phrases), customTransforms: CustomTransformEditor(store: transforms))
    }

    var wordList: [String: String] { Dictionary(uniqueKeysWithValues: ((try? words.allRules()) ?? []).map { ($0.heard, $0.written) }) }
    var phraseList: [String: String] { Dictionary(uniqueKeysWithValues: ((try? phrases.all()) ?? []).map { ($0.trigger, $0.expansion) }) }
    var transformNames: [String] { ((try? transforms.all()) ?? []).map(\.name).sorted() }

    func word(_ heard: String, _ written: String) throws { try words.save(heard: heard, written: written) }

    var isSynced: Bool { if case .synced = owner.status { true } else { false } }
    var isFailed: Bool { if case .failed = owner.status { true } else { false } }

    func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) }
    var hasMemory: Bool { exists(SyncMemoryFile.fileName) || exists(SettingsSync.fileName) }

    /// Everything sync could write.
    func contents() -> [String: Data] {
        var found: [String: Data] = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
            found[name] = (try? Data(contentsOf: folder.appendingPathComponent(name))) ?? Data()
        }
        found["mark"] = Data((defaults.string(forKey: SettingsSync.readKey) ?? "").utf8)
        return found
    }

    func idle() async throws { try await until("for the owner to be idle") { owner.isIdle } }

    /// One pass, from a trigger.
    func pass() async throws {
        owner.trigger()
        try await idle()
    }

    /// Lets the quiet wait end until `done`. An event that arrives meanwhile starts the wait again.
    func settleEdit(_ what: String = "for the edit", _ done: () async -> Bool) async throws {
        try await until(what) {
            sleeper.fire(.seconds(1))
            try? await Task.sleep(for: .milliseconds(10))
            return await done()
        }
    }

    var hasEditTimer: Bool { sleeper.delays.contains(.seconds(4)) }

    func turnOnAndSync() async throws {
        await owner.turnOn()
        try await pass()
    }
}

@MainActor @Suite(.serialized) struct SyncOwnerTests {
    private let server = FakeCloudServer()
    private let clock = Clock()

    private func mac(version: String = "1.0.0", isOn: Bool = false) -> Mac { Mac(server, clock, version: version, isOn: isOn) }

    @Test func offMakesNothingAndTouchesNoFile() async throws {
        let mac = mac()
        mac.owner.start()
        mac.owner.trigger()
        try await Task.sleep(for: .milliseconds(30))
        #expect(mac.owner.status == .off)
        #expect(mac.storesMade == 0 && mac.modelsBuilt == 0)
        #expect(mac.sleeper.delays.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: mac.folder.path))
        #expect(mac.defaults.object(forKey: SettingsSync.readKey) == nil)
        #expect(mac.defaults.object(forKey: SyncPreference.key) == nil)
        #expect(await server.log.isEmpty)
        #expect(PortableSettings.excluded[SyncPreference.key] != nil)
    }

    @Test func launchMovesTheReadMarkForwardAndNeverBack() {
        for (saved, expected) in [("1.0.0", "2.0.0"), ("3.0.0", "3.0.0"), (nil, nil)] as [(String?, String?)] {
            let mac = mac(version: "2.0.0")
            if let saved { mac.defaults.set(saved, forKey: SettingsSync.readKey) }
            SyncOwner.moveReadMark(in: mac.defaults, to: "2.0.0")
            mac.owner.start()
            #expect(mac.owner.status == .off && mac.storesMade == 0)
            #expect(mac.defaults.string(forKey: SettingsSync.readKey) == expected)
        }
    }

    @Test func noStoreOrHardwareIDIsUnavailableAndStaysOn() async {
        let noStore = mac()
        noStore.hasStore = false
        await noStore.owner.turnOn()
        let noID = mac()
        noID.hardware = nil
        await noID.owner.turnOn()
        for mac in [noStore, noID] {
            #expect(mac.owner.status == .unavailable)
            #expect(SyncPreference.isOn(mac.defaults))
            #expect(mac.sleeper.delays.isEmpty)
        }
    }

    @Test func launchWithSyncOnPassesAfterFiveSeconds() async throws {
        let mac = mac(isOn: true)
        try mac.word("mouth type", "Mouthtype")
        mac.owner.start()
        #expect(mac.owner.status == .waiting)
        try await until { mac.sleeper.delays.contains(.seconds(5)) && mac.sleeper.delays.contains(.seconds(1800)) }
        #expect(await server.log.isEmpty)
        mac.sleeper.fire(.seconds(5))
        try await until { mac.isSynced }
        #expect(!(await server.items()).isEmpty)
        // And every half hour.
        try await mac.idle()
        let reads = await server.count(.changes)
        mac.sleeper.fire(.seconds(1800))
        try await until { await server.count(.changes) > reads }
        try await until { mac.sleeper.delays.contains(.seconds(1800)) }
        await mac.owner.turnOff()
        #expect(mac.sleeper.delays.isEmpty)
    }

    @Test func twoMacsExchangeAWordAPhraseATransformAndASetting() async throws {
        let a = mac(), b = mac()
        try a.word("mouth type", "Mouthtype")
        try a.phrases.save(original: nil, phrase: Snippet(trigger: "sig", expansion: "Best"))
        _ = try a.transforms.save(name: "Shorter", instruction: "Make it shorter.", replacing: nil)
        a.model.setEditorHints(true)
        try await a.turnOnAndSync()
        try await b.turnOnAndSync()
        #expect(a.isSynced && b.isSynced)
        #expect(b.wordList == ["mouth type": "Mouthtype"])
        #expect(b.phraseList == ["sig": "Best"])
        #expect(b.transformNames == ["Shorter"])
        #expect(EditorHintsSetting.isEnabled(b.defaults))
        #expect(b.changed.reduce(into: Set<SyncKind>()) { $0.formUnion($1) } == [.spelling, .phrase, .transform])
        #expect(b.model.spellings?.items.map(\.written) == ["Mouthtype"])
    }

    @Test func anEditFromOutsideIsPickedUpAndOwnWritesSettle() async throws {
        let a = mac(), b = mac()
        try await a.turnOnAndSync()
        try await b.turnOnAndSync()
        // As the CLI or `mcp` would, with a store of its own.
        try FileVocabulary(url: a.words.url).save(heard: "mouth type", written: "Mouthtype")
        try await a.settleEdit { a.hasEditTimer }
        try await a.idle()
        // Noticed at once, before any pass.
        #expect(String(decoding: a.contents()[SyncMemoryFile.fileName] ?? Data(), as: UTF8.self).contains("mouth type"))
        // The name key and a setting are there already.
        let sent = await server.items().count
        a.sleeper.fire(.seconds(4))
        try await until("for the word to be sent") { await server.items().count > sent }
        try await a.idle()
        try await b.pass()
        #expect(b.wordList == ["mouth type": "Mouthtype"])

        // B's own write causes one more pass, and that one changes nothing.
        try await b.settleEdit { b.hasEditTimer }
        try await b.idle()
        let items = await server.items(), files = b.contents()
        b.sleeper.fire(.seconds(4))
        try await b.idle()
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(30))
            b.sleeper.fire(.seconds(1))
            try await Task.sleep(for: .milliseconds(30))
            #expect(!b.sleeper.delays.contains(.seconds(4)), "its own writes didn't settle")
            b.sleeper.fire(.seconds(4))
            try await b.idle()
        }
        #expect(await server.items() == items)
        #expect(b.contents() == files)
    }

    @Test func aPreferenceChangeIsPickedUpAndACounterIsNot() async throws {
        let mac = mac()
        try await mac.turnOnAndSync()
        try await Task.sleep(for: .milliseconds(30))
        mac.sleeper.fire(.seconds(1))
        try await Task.sleep(for: .milliseconds(30))
        mac.sleeper.fire(.seconds(4))
        try await mac.idle()
        mac.defaults.set(7, forKey: "some.counter")
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(20))
            mac.sleeper.fire(.seconds(1))
        }
        try await Task.sleep(for: .milliseconds(20))
        #expect(!mac.hasEditTimer)
        mac.model.setEditorHints(true)
        try await mac.settleEdit { mac.hasEditTimer }
        await mac.owner.turnOff()
    }

    @Test func theWatchFollowsAReplacedFolder() async throws {
        let mac = mac()
        try await mac.turnOnAndSync()
        try FileManager.default.moveItem(at: mac.folder, to: TestScratch.folder("sync-owner-old"))
        try await until { mac.sleeper.delays.contains(.seconds(1)) }
        mac.sleeper.fire(.seconds(1))
        try await Task.sleep(for: .milliseconds(50))
        mac.sleeper.fire(.seconds(4))
        try await mac.idle()
        try mac.word("after", "After")
        try await until("for the new folder's event") { mac.sleeper.delays.contains(.seconds(1)) }
        await mac.owner.turnOff()
    }

    @Test func busyHoldsOffEveryTrigger() async throws {
        let mac = mac()
        // An edit is only recorded once a first sync has finished.
        try await mac.turnOnAndSync()
        await server.fail(.changes, .error(.busy(retryAfter: 90)))
        try await mac.pass()
        #expect(mac.isFailed)
        let calls = await server.log.count
        try await mac.pass()
        // The wait ends with its timer, whatever the Mac's clock says.
        mac.clock.advance(100_000)
        try await mac.pass()
        #expect(await server.log.count == calls)
        // An edit is still taken in.
        try mac.word("mouth type", "Mouthtype")
        try await mac.settleEdit { String(decoding: mac.contents()[SyncMemoryFile.fileName] ?? Data(), as: UTF8.self).contains("mouth type") }
        mac.sleeper.fire(.seconds(4))
        try await mac.idle()
        #expect(await server.log.count == calls)
        #expect(mac.sleeper.fire(.seconds(90)))
        try await until { mac.isSynced }
    }

    @Test func aBusySendHoldsOffToo() async throws {
        let mac = mac()
        try mac.word("mouth type", "Mouthtype")
        await mac.owner.turnOn()
        // The first save makes the names item.
        await server.fail(.save, .error(.busy(retryAfter: nil)), after: 1)
        try await mac.pass()
        #expect(mac.isFailed)
        let calls = await server.log.count
        try await mac.pass()
        #expect(await server.log.count == calls)
        #expect(mac.sleeper.delays.contains(.seconds(60)))
        await mac.owner.turnOff()
    }

    @Test func aFailureTriesAgainThreeTimesAndACleanPassStartsOver() async throws {
        let mac = mac()
        await mac.owner.turnOn()
        for _ in 0..<12 { await server.fail(.changes, .error(.offline)) }
        for delay in [30, 120, 600] {
            if delay == 30 { try await mac.pass() }
            // Another trigger doesn't use up the next one.
            try await mac.pass()
            try await until { mac.sleeper.delays.contains(.seconds(delay)) }
            let reads = await server.count(.changes)
            mac.sleeper.fire(.seconds(delay))
            try await until { await server.count(.changes) > reads }
            try await mac.idle()
        }
        try await mac.pass()
        #expect(!mac.sleeper.delays.contains { [.seconds(30), .seconds(120), .seconds(600)].contains($0) })
        await server.clearFaults()
        try await mac.pass()
        #expect(mac.isSynced)
        await server.fail(.changes, .error(.offline))
        try await mac.pass()
        try await until { mac.sleeper.delays.contains(.seconds(30)) }
        await mac.owner.turnOff()
    }

    @Test func aFullAccountWaitsForTheUsualTriggers() async throws {
        let mac = mac()
        try mac.word("mouth type", "Mouthtype")
        await mac.owner.turnOn()
        await server.fail(.save, .error(.full), after: 1)
        try await mac.pass()
        #expect(mac.owner.status == .failed(try #require(CloudError.full.errorDescription)))
        try await Task.sleep(for: .milliseconds(20))
        #expect(!mac.sleeper.delays.contains { [.seconds(30), .seconds(60)].contains($0) })
        #expect(SyncPreference.isOn(mac.defaults) && mac.hasMemory)
        await mac.owner.turnOff()
    }

    @Test func oneRunnersOwnFailureDoesNotStopTheOther() async throws {
        let mac = mac()
        mac.defaults.set("9.0.0", forKey: SettingsSync.readKey)
        try mac.word("mouth type", "Mouthtype")
        await mac.owner.turnOn()
        try await mac.pass()
        #expect(mac.isFailed)
        #expect(!(await server.items()).isEmpty)
        await mac.owner.turnOff()
    }

    @Test func deletedElsewhereOnceLooksAgainAndTwiceStops() async throws {
        let a = mac(), b = mac()
        try a.word("mouth type", "Mouthtype")
        try await a.turnOnAndSync()
        try await b.turnOnAndSync()
        // Once: gone, then back before the second look.
        await server.fail(.changes, .error(.deletedElsewhere))
        try await a.pass()
        #expect(a.isFailed)
        let reads = await server.count(.changes)
        try await a.pass()
        #expect(await server.count(.changes) == reads, "no look before the wait is over")
        try await until("for the first deletion retry to register") { a.sleeper.fire(.seconds(60)) }
        try await until { a.isSynced }
        try await a.idle()
        await server.fail(.changes, .error(.deletedElsewhere))
        try await a.pass()
        #expect(a.isFailed && SyncPreference.isOn(a.defaults), "not in a row")
        try await until("for the next deletion retry to register") { a.sleeper.fire(.seconds(60)) }
        try await until { a.isSynced }

        // Twice: really deleted.
        try await b.idle()
        await b.owner.turnOff()
        try await a.idle()
        try await a.owner.deleteFromCloud()
        await b.owner.turnOn()
        // B's memory and state were kept by turning off.
        try await b.pass()
        #expect(b.isFailed && b.hasMemory)
        try await until("for the other Mac's deletion retry to register") { b.sleeper.fire(.seconds(60)) }
        let message = try #require(CloudError.deletedElsewhere.errorDescription)
        try await until { b.owner.status == .stopped(message) && !b.exists("sync-cloud.json") }
        #expect(!SyncPreference.isOn(b.defaults))
        #expect(!b.hasMemory)
        #expect(b.sleeper.delays.isEmpty)
        #expect(await !server.hasZone())
        #expect(b.wordList == ["mouth type": "Mouthtype"])
    }

    @Test func turningOffWaitsForASlowFetchAndNothingIsWrittenAfter() async throws {
        let mac = mac()
        try mac.word("mouth type", "Mouthtype")
        await mac.owner.turnOn()
        let gate = Gate()
        await server.onCall { if $0 == .changes { await gate.wait() } }
        mac.owner.trigger()
        try await until { gate.hasArrived }
        var isOff = false
        let off = Task {
            await mac.owner.turnOff()
            isOff = true
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!isOff && mac.owner.status != .off, "off was reported with a pass in progress")
        #expect(!SyncPreference.isOn(mac.defaults), "the preference goes first")
        gate.open()
        await off.value
        #expect(mac.owner.status == .off)
        let files = mac.contents(), calls = await server.log.count
        try await Task.sleep(for: .milliseconds(50))
        #expect(mac.contents() == files)
        #expect(await server.log.count == calls)
        #expect(mac.sleeper.delays.isEmpty)
    }

    @Test func turningOffWaitsForASettingsReadInProgress() async throws {
        let mac = mac()
        await mac.owner.turnOn()
        let gate = Gate()
        mac.settingsReadGate = gate
        // An edit's notice, with no pass to wait for in its place.
        try mac.word("mouth type", "Mouthtype")
        try await mac.settleEdit { gate.hasArrived }
        #expect(mac.hasEditTimer)
        var isOff = false
        let off = Task {
            await mac.owner.turnOff()
            isOff = true
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!isOff && mac.owner.status != .off, "off was reported with a settings read held")
        gate.open()
        await off.value
        let files = mac.contents()
        try await Task.sleep(for: .milliseconds(30))
        #expect(mac.contents() == files)
    }

    @Test func offThenOnKeepsADeleteMadeWhileOff() async throws {
        let a = mac(), b = mac()
        try a.word("mouth type", "Mouthtype")
        try await a.turnOnAndSync()
        try await b.turnOnAndSync()
        await a.owner.turnOff()
        #expect(a.hasMemory && a.exists("sync-cloud.json"))
        try a.words.removeAll(try a.words.allRules())
        try await a.turnOnAndSync()
        try await b.pass()
        #expect(a.wordList.isEmpty && b.wordList.isEmpty)
    }

    @Test func callsToTurnOnAndOffKeepTheirOrder() async throws {
        let mac = mac()
        let calls = [Task { await mac.owner.turnOn() }, Task { await mac.owner.turnOff() }, Task { await mac.owner.turnOn() }]
        for call in calls { await call.value }
        #expect(mac.owner.status == .waiting && SyncPreference.isOn(mac.defaults))
        await mac.owner.turnOff()
        try await Task.sleep(for: .milliseconds(20))
        #expect(mac.sleeper.delays.isEmpty)
    }

    @Test func anOlderPlanIsNeverSentAfterDeleteFromCloud() async throws {
        let mac = mac()
        try await mac.turnOnAndSync()
        try mac.word("mouth type", "Mouthtype")
        let gate = Gate()
        await server.onCall { if $0 == .save { await gate.wait() } }
        mac.owner.trigger()
        try await until { gate.hasArrived }
        let delete = Task { try await mac.owner.deleteFromCloud() }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await server.count(.deleteZone) == 0, "the delete didn't wait for the send")
        #expect(mac.hasMemory)
        gate.open()
        try await delete.value
        await server.onCall(nil)
        #expect(mac.owner.status == .off && !SyncPreference.isOn(mac.defaults))
        #expect(!mac.hasMemory && !mac.exists("sync-cloud.json"))
        for delay in [1, 4, 5, 30, 1800] { mac.sleeper.fire(.seconds(delay)) }
        mac.owner.trigger()
        try await Task.sleep(for: .milliseconds(50))
        #expect(await !server.hasZone())
    }

    @Test func aDeleteThatFailsKeepsEditsMadeWhileSyncWasOff() async throws {
        let a = mac(), b = mac()
        try a.word("mouth type", "Mouthtype")
        try await a.turnOnAndSync()
        try await b.turnOnAndSync()
        await a.owner.turnOff()
        try a.word("mouth type", "Edited while off")
        let files = a.contents()
        let reads = a.modelsBuilt
        await server.fail(.deleteZone, .error(.offline))
        await #expect(throws: CloudError.offline) { try await a.owner.deleteFromCloud() }
        #expect(a.owner.status == .off && !SyncPreference.isOn(a.defaults))
        #expect(a.contents() == files && a.modelsBuilt == reads)
        try await a.turnOnAndSync()
        try await b.pass()
        #expect(a.isSynced && b.isSynced)
        #expect(a.wordList == ["mouth type": "Edited while off"] && b.wordList == a.wordList)
    }

    @Test func aDeleteWithALostReplyKeepsMemoryUntilItConfirmsTheZoneIsGone() async throws {
        let mac = mac()
        try mac.word("mouth type", "Mouthtype")
        try await mac.turnOnAndSync()
        await mac.owner.turnOff()
        let files = mac.contents()
        await server.fail(.deleteZone, .lostReply)
        await #expect(throws: CloudError.offline) { try await mac.owner.deleteFromCloud() }
        #expect(await !server.hasZone())
        #expect(mac.contents() == files)
        try await mac.owner.deleteFromCloud()
        #expect(!mac.hasMemory && !mac.owner.hasCloudData)
        #expect(mac.wordList == ["mouth type": "Mouthtype"])
    }

    @Test func anOpenDraftHoldsChangesAndSurvivesThem() async throws {
        let a = mac(), b = mac()
        try await a.turnOnAndSync()
        try await b.turnOnAndSync()
        try a.word("mouth type", "Mouthtype")
        try await a.pass()
        let editor = try #require(b.model.spellings)
        // Open with nothing typed yet, which an import wouldn't mind.
        editor.newSpelling()
        try await b.pass()
        #expect(b.wordList.isEmpty, "applied over an open editor")
        #expect(b.owner.status == .waiting)
        try await until { b.sleeper.delays.contains(.seconds(30)) }
        let calls = await server.log.count
        b.sleeper.fire(.seconds(30))
        try await until { b.sleeper.delays.contains(.seconds(30)) }
        #expect(await server.log.count == calls, "the check stays on this Mac")
        #expect(editor.isEditing)
        editor.cancel()
        b.sleeper.fire(.seconds(30))
        try await until { b.wordList == ["mouth type": "Mouthtype"] }
        try await b.idle()
        #expect(!b.sleeper.delays.contains(.seconds(30)))
    }

    /// Another Mac's word and phrase waiting in iCloud, and a runner on `b` to take them.
    private func incoming(
        _ b: Mac, wrote: @escaping @Sendable (Set<SyncKind>) async -> Void
    ) async throws -> SyncRunner {
        let a = mac()
        try await a.turnOnAndSync()
        try await b.turnOnAndSync()
        await b.owner.turnOff()
        try a.word("mouth type", "Mouthtype")
        try a.phrases.save(original: nil, phrase: Snippet(trigger: "sig", expansion: "Best"))
        try await a.pass()
        return SyncRunner(
            folder: b.folder, stores: [b.words, b.phrases], transport: CloudTransport(store: b.store, folder: b.folder),
            hardwareID: try #require(b.hardware), wrote: wrote)
    }

    @Test func whatWasWrittenIsToldBeforeTheSend() async throws {
        let b = mac()
        let told = OSAllocatedUnfairLock<[(Set<SyncKind>, Int)]>(initialState: [])
        let server = server
        let runner = try await incoming(b) { kinds in
            let saves = await server.count(.save)
            told.withLock { $0.append((kinds, saves)) }
        }
        // Something of its own to send.
        try b.word("own", "Own")
        let saves = await server.count(.save)
        _ = try await runner.sync()
        #expect(told.withLock { $0 }.map(\.0) == [[.spelling, .phrase]])
        #expect(told.withLock { $0 }.map(\.1) == [saves])
        #expect(await server.count(.save) > saves)
    }

    @Test func whatWasWrittenIsToldWhenTheNextLibraryThrows() async throws {
        let b = mac()
        let told = OSAllocatedUnfairLock<[Set<SyncKind>]>(initialState: [])
        let runner = try await incoming(b) { kinds in told.withLock { $0.append(kinds) } }
        await #expect(throws: SyncStop.unconfirmed) {
            try await SyncFile.$onLibraryFlush.withValue({ $0.lastPathComponent != "phrases.json" }) { try await runner.sync() }
        }
        #expect(b.wordList == ["mouth type": "Mouthtype"])
        #expect(told.withLock { $0 } == [[.spelling, .phrase]])
    }

    @Test func aResetWhileTellingSavesNoMemory() async throws {
        let b = mac()
        let held = OSAllocatedUnfairLock<SyncRunner?>(initialState: nil)
        let runner = try await incoming(b) { _ in try? await held.withLock { $0 }?.reset() }
        held.withLock { $0 = runner }
        _ = try await runner.sync()
        #expect(!b.exists(SyncMemoryFile.fileName))
    }

    @Test func theOwnerReloadsBeforeItSends() async throws {
        let a = mac(), b = mac()
        try await a.turnOnAndSync()
        try await b.turnOnAndSync()
        try a.word("mouth type", "Mouthtype")
        try await a.pass()
        try b.word("own", "Own")
        let gate = Gate()
        await server.onCall { if $0 == .save { await gate.wait() } }
        b.changed = []
        b.owner.trigger()
        try await until { gate.hasArrived }
        #expect(b.changed == [[.spelling]])
        #expect(b.model.spellings?.items.map(\.written).contains("Mouthtype") == true)
        gate.open()
        try await b.idle()
    }

    @Test func aStateFileThatGoesMissingMakesNothing() async throws {
        let mac = mac()
        let transport = CloudTransport(store: mac.store, folder: mac.folder)
        _ = try await transport.fetch()
        let state = mac.folder.appendingPathComponent("sync-cloud.json")
        try FileManager.default.removeItem(at: state)
        // Another Mac deleted the data: a Mac that looks new would make it again.
        try await mac.store.deleteZone(of: "me")
        await server.clearLog()
        await #expect(throws: CloudError.unreadable) { try await transport.fetch() }
        await #expect(throws: CloudError.unreadable) { try await transport.send([]) }
        await #expect(throws: CloudError.unreadable) { try await transport.deleteAll() }
        #expect(await server.log.allSatisfy { $0 == .account })
        #expect(await !server.hasZone())
        try await transport.forget()
        _ = try await transport.fetch()
        #expect(await server.hasZone())
    }

    @Test(arguments: [CloudError.deletedElsewhere, .busy(retryAfter: 5), .full])
    func aRunAskedForDuringAFailureIsLeftToTheCaller(failure: CloudError) async throws {
        // A full account is found when sending, and that's in the report rather than thrown.
        let isSend = failure == .full
        let mac = mac()
        try mac.word("mouth type", "Mouthtype")
        let runner = SyncRunner(
            folder: mac.folder, stores: [mac.words], transport: CloudTransport(store: mac.store, folder: mac.folder), hardwareID: "a")
        let failing: FakeCloudServer.Call = isSend ? .save : .changes
        // Once, or a runner that did go round again would never stop.
        let asked = OSAllocatedUnfairLock(initialState: false)
        await server.onCall { call in
            let isFirst =
                call == failing
                && asked.withLock {
                    defer { $0 = true }
                    return !$0
                }
            if isFirst { try? await runner.notice() }
        }
        // The first save makes the names item.
        await server.fail(failing, .error(failure), after: isSend ? 1 : 0)
        if isSend {
            #expect(try await runner.sync()?.sendFailure == .full)
        } else {
            await #expect(throws: failure) { try await runner.sync() }
        }
        #expect(await server.count(failing) == (isSend ? 2 : 1))
    }

    @Test func theOwnerStillPassesForWhatWasAskedDuringAFailure() async throws {
        let mac = mac()
        try await mac.turnOnAndSync()
        let gate = Gate()
        await server.onCall { if $0 == .changes { await gate.wait() } }
        await server.fail(.changes, .error(.full))
        let reads = await server.count(.changes)
        mac.owner.trigger()
        try await until { gate.hasArrived }
        mac.owner.trigger()
        gate.open()
        try await mac.idle()
        #expect(await server.count(.changes) > reads + 1)
        #expect(mac.isSynced)
    }

    @Test func stoppedIsReportedOnlyOnceEverythingIsGone() async throws {
        let mac = mac()
        try mac.word("mouth type", "Mouthtype")
        try await mac.turnOnAndSync()
        await server.fail(.changes, .error(.deletedElsewhere))
        try await mac.pass()
        let folder = mac.folder.path
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
        // The second look finds the folder refusing deletes.
        await server.onCall {
            if $0 == .changes { try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder) }
        }
        await server.fail(.changes, .error(.deletedElsewhere))
        mac.sleeper.fire(.seconds(60))
        let deleted = try #require(CloudError.deletedElsewhere.errorDescription)
        try await until { !SyncPreference.isOn(mac.defaults) && mac.owner.status != .off && mac.owner.status != .failed(deleted) }
        #expect(mac.isFailed, "\(mac.owner.status)")
        #expect(mac.hasMemory && mac.exists("sync-cloud.json"))
    }

    @Test func librariesOutsideTheFolderAreNeitherSyncedNorReset() async throws {
        let mac = Mac(server, clock, elsewhere: true)
        await mac.owner.turnOn()
        #expect(mac.owner.status == .unavailable)
        #expect(mac.sleeper.delays.isEmpty)
        await #expect(throws: CloudError.unavailable) { try await mac.owner.deleteFromCloud() }
        #expect(await server.log.isEmpty)
    }

    @Test func wakeIsHeardOnlyWhileSyncIsOn() async throws {
        let mac = mac()
        mac.owner.start()
        #expect(mac.workspace.added == 0)
        await mac.owner.turnOn()
        #expect(mac.workspace.added == 1 && mac.workspace.observing == 1)
        mac.workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await until { mac.isSynced }
        try await mac.idle()
        await mac.owner.turnOff()
        #expect(mac.workspace.observing == 0)
        let calls = await server.log.count
        mac.workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await Task.sleep(for: .milliseconds(30))
        #expect(await server.log.count == calls)
    }

    @Test func anOwnerLetGoClosesItsFolderAndEndsItsTimers() async throws {
        let mac = mac()
        await mac.owner.turnOn()
        try await until { mac.folderDescriptors == 1 && !mac.sleeper.delays.isEmpty }
        weak let owner = mac.owner
        mac.release()
        try await until { owner == nil && mac.folderDescriptors == 0 && mac.sleeper.delays.isEmpty }
    }

    @Test func aHeldDeleteIsShownUntilSyncIsOff() async throws {
        let mac = mac()
        for index in 0..<20 { try mac.word("heard \(index)", "Written \(index)") }
        try await mac.turnOnAndSync()
        try mac.words.removeAll(try mac.words.allRules())
        try await mac.pass()
        #expect(mac.owner.held[.spelling] != nil)
        await mac.owner.turnOff()
        #expect(mac.owner.held.isEmpty)
    }

    @Test func quitEndsTheTimersAndKeepsSyncOn() async throws {
        let mac = mac()
        try await mac.turnOnAndSync()
        mac.owner.quit()
        try await until { mac.sleeper.delays.isEmpty }
        #expect(SyncPreference.isOn(mac.defaults))
        await mac.owner.turnOn()
        #expect(mac.sleeper.delays.isEmpty)
    }
}

/// What Settings asks of the owner.
extension SyncOwnerTests {
    private func phrase(_ index: Int, on mac: Mac) throws {
        try mac.phrases.save(original: nil, phrase: Snippet(trigger: "trigger \(index)", expansion: "Text \(index)"))
    }

    private func removePhrases(_ count: Int, on mac: Mac) throws {
        for snippet in try mac.phrases.all().prefix(count) { _ = try mac.phrases.remove(snippet) }
    }

    private func heldIDs(_ kind: SyncKind, on mac: Mac) -> [SyncID] {
        if case .manyDeletes(let ids) = mac.owner.held[kind] { ids } else { [] }
    }

    /// Two Macs with the same 20 words and 20 phrases.
    private func pair() async throws -> (Mac, Mac) {
        let a = mac(), b = mac()
        for index in 0..<20 {
            try a.word("heard \(index)", "Written \(index)")
            try phrase(index, on: a)
        }
        try await a.turnOnAndSync()
        try await b.turnOnAndSync()
        #expect(b.wordList.count == 20 && b.phraseList.count == 20)
        return (a, b)
    }

    @Test func approvingSendsOnlyWhatWasShownAndAGrownBatchIsHeldAgain() async throws {
        let (a, b) = try await pair()
        try removePhrases(14, on: a)
        try await a.pass()
        let shown = heldIDs(.phrase, on: a)
        #expect(shown.count == 14)
        try removePhrases(2, on: a)
        a.owner.approve(shown)
        try await a.idle()
        #expect(heldIDs(.phrase, on: a).count == 16)
        try await b.pass()
        #expect(b.phraseList.count == 20)
        a.owner.approve(heldIDs(.phrase, on: a))
        try await a.idle()
        #expect(a.owner.held.isEmpty)
        try await b.pass()
        #expect(b.phraseList.count == 4 && b.wordList.count == 20)
    }

    @Test func puttingBackRestoresOneKindAndKeepsTheOthers() async throws {
        let (a, b) = try await pair()
        try removePhrases(20, on: a)
        try a.words.removeAll(try a.words.allRules())
        try await a.pass()
        #expect(heldIDs(.phrase, on: a).count == 20 && heldIDs(.spelling, on: a).count == 20)
        a.owner.putBack(.phrase)
        #expect(a.owner.held[.phrase] == nil)
        try await a.idle()
        #expect(a.phraseList.count == 20 && a.wordList.isEmpty)
        #expect(heldIDs(.spelling, on: a).count == 20 && a.owner.held[.phrase] == nil)
        try await b.pass()
        #expect(b.phraseList.count == 20 && b.wordList.count == 20)
    }

    @Test func puttingBackAStyleKindUsesTheSettingsMemory() async throws {
        let mac = mac()
        var styles = AppCleanupStyles()
        for index in 0..<12 {
            try styles.set(bundleID: "test.app.\(index)", appName: "App \(index)", style: StylePreset.casual.options)
        }
        try styles.save(to: mac.defaults)
        try await mac.turnOnAndSync()
        try AppCleanupStyles().save(to: mac.defaults)
        try await mac.pass()
        #expect(heldIDs(.appRule, on: mac).count == 12)
        mac.owner.putBack(.appRule)
        try await mac.idle()
        #expect((try AppCleanupStyles.load(mac.defaults)).entries.count == 12)
        #expect(mac.owner.held.isEmpty)
    }

    @Test(arguments: [false, true]) func aChoiceMadeDuringAPassIsTakenAfterIt(putsBack: Bool) async throws {
        let (a, b) = try await pair()
        try removePhrases(14, on: a)
        try await a.pass()
        let shown = heldIDs(.phrase, on: a)
        let gate = Gate()
        await server.onCall { if $0 == .changes { await gate.wait() } }
        a.owner.trigger()
        try await until { gate.hasArrived }
        if putsBack { a.owner.putBack(.phrase) } else { a.owner.approve(shown) }
        await server.onCall(nil)
        gate.open()
        try await a.idle()
        try await b.pass()
        #expect(a.phraseList.count == (putsBack ? 20 : 6))
        #expect(b.phraseList.count == (putsBack ? 20 : 6))
        #expect(a.owner.held.isEmpty)
    }

    @Test(arguments: [false, true]) func aChoiceMadeWhileTurningOffWritesNothing(putsBack: Bool) async throws {
        let (a, b) = try await pair()
        try removePhrases(14, on: a)
        try await a.pass()
        let shown = heldIDs(.phrase, on: a)
        let gate = Gate()
        await server.onCall { if $0 == .changes { await gate.wait() } }
        a.owner.trigger()
        try await until { gate.hasArrived }
        // One already waiting for the pass, and one asked for as sync goes off.
        if putsBack { a.owner.putBack(.phrase) } else { a.owner.approve(shown) }
        let off = Task { await a.owner.turnOff() }
        try await until { !a.owner.isOn }
        #expect(a.owner.isSwitching)
        if putsBack { a.owner.putBack(.phrase) } else { a.owner.approve(shown) }
        await server.onCall(nil)
        gate.open()
        await off.value
        #expect(a.owner.status == .off && !a.owner.isSwitching)
        let after = a.contents()
        try await Task.sleep(for: .milliseconds(30))
        #expect(a.contents() == after && a.phraseList.count == 6)
        try await b.pass()
        #expect(b.phraseList.count == 20)
    }

    @Test func offThenOnStartsOverWithANewAccountAndLeavesTheOldOnesData() async throws {
        let mac = mac()
        try mac.word("mouth type", "Mouthtype")
        try await mac.turnOnAndSync()
        let old = await server.items("me")
        mac.store.signIn("other")
        try mac.word("second", "Second")
        try await mac.pass()
        #expect(mac.owner.status == .failed(CloudError.accountChanged.localizedDescription))
        #expect(await server.items("other").isEmpty)
        await mac.owner.turnOff()
        try await mac.turnOnAndSync()
        #expect(mac.isSynced && mac.wordList.count == 2)
        #expect(await !server.items("other").isEmpty)
        #expect(await server.items("me") == old)
    }

    @Test func deletingFromAnotherAccountLeavesTheMemory() async throws {
        let a = mac(), b = mac()
        try a.word("mouth type", "Mouthtype")
        try await a.turnOnAndSync()
        try await b.turnOnAndSync()
        await a.owner.turnOff()
        try a.word("mouth type", "Edited while off")
        a.store.signIn("other")
        await #expect(throws: CloudError.accountChanged) { try await a.owner.deleteFromCloud() }
        #expect(a.hasMemory)
        a.store.signIn("me")
        await server.fail(.account, .error(.offline))
        await #expect(throws: CloudError.offline) { try await a.owner.deleteFromCloud() }
        #expect(a.hasMemory)
        try await a.turnOnAndSync()
        try await b.pass()
        #expect(a.wordList == ["mouth type": "Edited while off"] && b.wordList == a.wordList)
    }

    /// Two Macs with the same 12 app rules, deleted on `a` and approved there, with the library read failed first so the
    /// approval never reaches the settings runner.
    private func approvalLeftQueued() async throws -> (Mac, Mac) {
        let a = mac(), b = mac()
        var styles = AppCleanupStyles()
        for index in 0..<12 {
            try styles.set(bundleID: "test.app.\(index)", appName: "App \(index)", style: StylePreset.casual.options)
        }
        try styles.save(to: a.defaults)
        try await a.turnOnAndSync()
        try await b.turnOnAndSync()
        try AppCleanupStyles().save(to: a.defaults)
        try await a.pass()
        await server.fail(.changes, .error(.offline))
        a.owner.approve(heldIDs(.appRule, on: a))
        try await a.idle()
        #expect(a.isFailed)
        return (a, b)
    }

    private func appRules(_ mac: Mac) throws -> Int { try AppCleanupStyles.load(mac.defaults).entries.count }

    @Test func puttingBackDropsAnApprovalStillQueued() async throws {
        let (a, b) = try await approvalLeftQueued()
        let gate = Gate()
        await server.onCall { if $0 == .changes { await gate.wait() } }
        a.owner.trigger()
        try await until { gate.hasArrived }
        // Too late for this pass to reset anything, so only dropping the approval stops its deletes.
        a.owner.putBack(.appRule)
        await server.onCall(nil)
        gate.open()
        try await a.idle()
        try await b.pass()
        #expect(try appRules(a) == 12 && appRules(b) == 12)
    }

    @Test func aFailedResetSkipsItsAreaAndTriesAgain() async throws {
        let (a, b) = try await approvalLeftQueued()
        // The memory's replacement can't be made while a folder has its name.
        let blocker = a.folder.appendingPathComponent(SettingsSync.fileName + ".new")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
        // Gone by the time the settings area would sync.
        await server.onCall { if $0 == .changes { try? FileManager.default.removeItem(at: blocker) } }
        a.owner.putBack(.appRule)
        try await a.idle()
        await server.onCall(nil)
        #expect(a.isFailed && a.owner.held[.appRule] == nil)
        #expect(try appRules(a) == 0)
        try await a.pass()
        try await b.pass()
        #expect(try appRules(a) == 12 && appRules(b) == 12)
    }

    @Test func deletingWhileOfflineLeavesTheMemoryWithNothingSavedAboutTheData() async throws {
        let mac = mac()
        try await mac.turnOnAndSync()
        await mac.owner.turnOff()
        try FileManager.default.removeItem(at: mac.folder.appendingPathComponent("sync-cloud.json"))
        await server.fail(.account, .error(.offline))
        await #expect(throws: CloudError.offline) { try await mac.owner.deleteFromCloud() }
        #expect(mac.hasMemory)
    }

    @Test func aSecondChoiceIsIgnoredUntilAPassStartedSinceHasFinished() async throws {
        let (a, b) = try await pair()
        try removePhrases(14, on: a)
        try await a.pass()
        let shown = heldIDs(.phrase, on: a)
        // Each pass reads iCloud twice, the libraries first.
        let first = Gate(), second = Gate()
        let reads = OSAllocatedUnfairLock(initialState: 0)
        await server.onCall {
            guard $0 == .changes else { return }
            let read = reads.withLock {
                $0 += 1
                return $0
            }
            if read == 1 { await first.wait() }
            if read == 3 { await second.wait() }
        }
        a.owner.trigger()
        try await until { first.hasArrived }
        a.owner.approve(shown)
        a.owner.putBack(.phrase)
        #expect(a.owner.chosen == [.phrase])
        first.open()
        try await until { second.hasArrived }
        // The pass that was already under way has finished.
        #expect(a.owner.chosen == [.phrase])
        a.owner.putBack(.phrase)
        second.open()
        try await a.idle()
        await server.onCall(nil)
        #expect(a.owner.chosen.isEmpty)
        try await a.pass()
        try await b.pass()
        #expect(a.phraseList.count == 6 && b.phraseList.count == 6)
    }

    @Test func aPassWithACancelledReadEndsWaiting() async throws {
        let mac = mac()
        try await mac.turnOnAndSync()
        mac.isSettingsReadCancelled = true
        try await mac.pass()
        #expect(mac.owner.status == .waiting)
    }

    @Test func aRefusedChangeIsSaidUntilItGoesThrough() async throws {
        let a = mac(), b = mac()
        try await a.turnOnAndSync()
        try await b.turnOnAndSync()
        let synced = try #require(b.owner.lastSynced)
        let long = String(repeating: "x", count: 200)
        try Data("[{\"heard\":\"a\",\"written\":\"\(long)\"}]".utf8).write(to: a.words.url)
        try await a.pass()
        for _ in 0..<2 {
            try await b.pass()
            #expect(b.owner.status == .failed(SyncOwner.refusedMessage))
            #expect(b.owner.lastSynced == synced && b.wordList.isEmpty)
            #expect(!b.sleeper.delays.contains(.seconds(30)))
        }
        try Data("[{\"heard\":\"a\",\"written\":\"A\"}]".utf8).write(to: a.words.url)
        try await a.pass()
        try await b.pass()
        #expect(b.isSynced && b.wordList == ["a": "A"])
    }

    @Test func theOwnerSaysWhenItLastSyncedAndWhetherItsHeld() async throws {
        let mac = mac()
        #expect(!mac.owner.isOn && !mac.owner.hasCloudData && mac.owner.lastSynced == nil)
        try mac.word("mouth type", "Mouthtype")
        try await mac.turnOnAndSync()
        let synced = try #require(mac.owner.lastSynced)
        #expect(mac.owner.isOn && mac.owner.hasCloudData && !mac.owner.isHeld)
        await server.fail(.changes, .error(.busy(retryAfter: 5)))
        try await mac.pass()
        #expect(mac.owner.isHeld && mac.owner.lastSynced == synced)
        mac.sleeper.fire(.seconds(5))
        try await until { !mac.owner.isHeld }
        try await mac.idle()
        await mac.owner.turnOff()
        #expect(!mac.owner.isOn && mac.owner.lastSynced == nil && mac.owner.hasCloudData)
        try await mac.owner.deleteFromCloud()
        #expect(!mac.owner.hasCloudData)
    }
}

@MainActor @Suite(.serialized) struct SyncAppDelegateTests {
    @Test func settingsHasNoSyncWithoutTheEntitlement() throws {
        let delegate = AppDelegate.forTesting()
        #expect(!CloudKitStore.isEntitled && CloudKitStore.make() == nil)
        #expect(delegate.syncSettings() == nil)
        #expect(delegate.settingsWindow.actions.sync == nil)
        let entitled = try #require(delegate.syncSettings(isEntitled: true))
        #expect(entitled.owner.status == .off)
        delegate.settingsWindow.close()
    }

    @Test func theSettingsModelBuiltForSyncIsWiredAndMakesNoWindow() throws {
        let delegate = AppDelegate.forTesting()
        #expect(!delegate.settingsModelBuilt && !delegate.settingsWindowBuilt)
        let model = delegate.settingsModel
        #expect(delegate.settingsModelBuilt && !delegate.settingsWindowBuilt)
        #expect(model.microphone.testTake != nil)
        // Unwired, a model has no way to set this and blocks no import.
        let speakers = delegate.fileTranscriptionQueue.identifySpeakers
        #expect(model.applyImportedSpeakers(speakers) == nil)
        #expect(model.importBlocker() == nil)
        delegate.finishLaunch()
        #expect(delegate.launchComplete && !delegate.settingsWindowBuilt)
        #expect(delegate.settingsWindow.model === model)
        delegate.settingsWindow.close()
    }

    @Test func aSyncedLibraryReloadKeepsATypedDraft() throws {
        let delegate = AppDelegate.forTesting()
        let model = delegate.settingsModel
        let phrases = try #require(model.phrases)
        phrases.newPhrase()
        phrases.trigger = "half"
        try delegate.phrases.save(original: nil, phrase: Snippet(trigger: "sig", expansion: "Best"))
        delegate.reloadSyncedLibraries([.phrase, .transform])
        #expect(phrases.trigger == "half" && phrases.items.isEmpty)
        phrases.cancel()
        delegate.reloadSyncedLibraries([.phrase])
        #expect(phrases.items.map(\.trigger) == ["sig"])
    }
}
