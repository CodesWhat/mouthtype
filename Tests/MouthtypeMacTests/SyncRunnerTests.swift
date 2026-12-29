import Darwin
import Foundation
import MouthtypeTestSupport
import Testing
import os
@testable import MouthtypeCore
@testable import MouthtypeMac

/// iCloud: it saves a record only over the one the sender expected.
private actor FakeCloud: SyncTransport {
    struct Offline: Error {}

    var records: [SyncID: SyncRecord] = [:]
    var fetches = 0
    var isDown = false
    var losesReplies = false
    var duringFetch: (@Sendable () async throws -> Void)?
    var duringSend: (@Sendable () async throws -> Void)?

    func set(isDown: Bool = false, losesReplies: Bool = false) {
        self.isDown = isDown
        self.losesReplies = losesReplies
    }

    func during(fetch: (@Sendable () async throws -> Void)? = nil, send: (@Sendable () async throws -> Void)? = nil) {
        duringFetch = fetch
        duringSend = send
    }

    func fetch() async throws -> [SyncID: SyncRecord] {
        fetches += 1
        if isDown { throw Offline() }
        try await duringFetch?()
        return records
    }

    func send(_ sends: [SyncSend]) async throws -> Set<SyncID> {
        try await duringSend?()
        var accepted: Set<SyncID> = []
        for send in sends where records[send.id] == send.expected {
            records[send.id] = send.record
            accepted.insert(send.id)
        }
        if losesReplies { throw Offline() }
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

private typealias Calls = OSAllocatedUnfairLock<Int>

extension OSAllocatedUnfairLock where State == Int {
    fileprivate func next() -> Int {
        withLock {
            $0 += 1
            return $0
        }
    }
}

/// A Mac with real files in a folder of its own.
private struct Mac: Sendable {
    let folder: URL
    let words: FileVocabulary
    let phrases: FilePhrases
    let transforms: CustomTransformStore
    let runner: SyncRunner

    init(
        _ cloud: FakeCloud, _ clock: Clock, hardware: String, folder: URL = TestScratch.folder("sync-mac"),
        canApply: @escaping @Sendable () async -> Bool = { true }
    ) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.folder = folder
        words = FileVocabulary(url: folder.appendingPathComponent("dictionary.json"))
        phrases = FilePhrases(url: folder.appendingPathComponent("phrases.json"))
        transforms = CustomTransformStore(url: folder.appendingPathComponent("custom-transforms.json"))
        runner = SyncRunner(
            folder: folder, stores: [words, phrases, transforms], transport: cloud, hardwareID: hardware, now: { clock.now() },
            canApply: canApply)
    }

    func word(_ heard: String, _ written: String) throws { try words.save(heard: heard, written: written) }

    func phrase(_ trigger: String, _ expansion: String) throws {
        let old = try phrases.all().first { $0.trigger == trigger }
        try phrases.save(original: old, phrase: Snippet(trigger: trigger, expansion: expansion))
    }

    var wordList: [String: String] { Dictionary(uniqueKeysWithValues: ((try? words.allRules()) ?? []).map { ($0.heard, $0.written) }) }
    var phraseList: [String: String] { Dictionary(uniqueKeysWithValues: ((try? phrases.all()) ?? []).map { ($0.trigger, $0.expansion) }) }
    var transformList: [String: String] { Dictionary(uniqueKeysWithValues: ((try? transforms.all()) ?? []).map { ($0.name, $0.instruction) }) }

    var memoryURL: URL { folder.appendingPathComponent("sync-memory.json") }

    var memory: SyncMemory? {
        guard let data = try? Data(contentsOf: memoryURL), case .usable(let memory) = SyncMemory.decode(data) else { return nil }
        return memory
    }

    @discardableResult
    func sync(approved: Set<SyncID> = []) async throws -> SyncReport {
        try #require(try await runner.sync(approved: approved))
    }
}

private func syncAll(_ macs: Mac...) async throws {
    for _ in 0..<2 {
        for mac in macs { try await mac.sync() }
    }
}

private func expectSame(_ macs: Mac..., words: [String: String]? = nil, phrases: [String: String]? = nil, transforms: [String: String]? = nil) {
    for (index, mac) in macs.enumerated() {
        if let words { #expect(mac.wordList == words, "mac \(index)") }
        if let phrases { #expect(mac.phraseList == phrases, "mac \(index)") }
        if let transforms { #expect(mac.transformList == transforms, "mac \(index)") }
    }
}

/// Whether someone holds the library lock.
private func isLocked(_ folder: URL) -> Bool {
    let descriptor = open(folder.appendingPathComponent(LibraryLock.fileName).path, O_RDWR)
    guard descriptor >= 0 else { return false }
    defer { close(descriptor) }
    return flock(descriptor, LOCK_EX | LOCK_NB) != 0
}

private enum Library: CaseIterable {
    case spellings, phrases, transforms
}

extension Mac {
    fileprivate func url(of library: Library) -> URL {
        switch library {
        case .spellings: words.url
        case .phrases: phrases.url
        case .transforms: transforms.url
        }
    }

    fileprivate func add(_ name: String, to library: Library) throws {
        switch library {
        case .spellings: try word(name, name)
        case .phrases: try phrase(name, name)
        case .transforms: try transforms.save(name: name, instruction: name)
        }
    }

    fileprivate func remove(_ name: String, from library: Library) throws {
        switch library {
        case .spellings: try words.remove(heard: name)
        case .phrases: try phrases.remove(Snippet(trigger: name, expansion: name))
        case .transforms: try transforms.remove(id: #require(try transforms.all().first { $0.name == name }).id)
        }
    }

    fileprivate func names(in library: Library) -> Set<String> {
        switch library {
        case .spellings: Set(wordList.keys)
        case .phrases: Set(phraseList.keys)
        case .transforms: Set(transformList.keys)
        }
    }

    fileprivate var markers: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("sync-started-") }.sorted()
    }

    fileprivate var memoryBytes: Data? { try? Data(contentsOf: memoryURL) }
}

@Suite struct SyncRunnerTests {
    private let cloud = FakeCloud()
    private let clock = Clock()

    private func mac(_ hardware: String) throws -> Mac { try Mac(cloud, clock, hardware: hardware) }

    @Test func firstSyncAddsBothSidesAndICloudWinsASharedKey() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.word("mouth type", "Mouthtype")
        try a.word("both", "From A")
        try a.phrase("sig", "A")
        try a.transforms.save(name: "Bullets", instruction: "Make a list")
        try b.word("both", "From B")
        try b.word("only b", "B")
        try await syncAll(a, b)
        expectSame(
            a, b, words: ["mouth type": "Mouthtype", "both": "From A", "only b": "B"], phrases: ["sig": "A"],
            transforms: ["Bullets": "Make a list"])
    }

    @Test func addsEditsAndDeletesReachThreeMacs() async throws {
        let a = try mac("a"), b = try mac("b"), c = try mac("c")
        try a.word("one", "1")
        try a.phrase("p", "first")
        try a.transforms.save(name: "T", instruction: "x")
        try await syncAll(a, b, c)
        try b.word("two", "2")
        try b.phrase("p", "second")
        try await syncAll(b, c, a)
        expectSame(a, b, c, words: ["one": "1", "two": "2"], phrases: ["p": "second"], transforms: ["T": "x"])
        try c.words.remove(heard: "one")
        try c.phrases.remove(Snippet(trigger: "p", expansion: "second"))
        try c.transforms.remove(id: c.transforms.all()[0].id)
        try await syncAll(c, a, b)
        expectSame(a, b, c, words: ["two": "2"], phrases: [:], transforms: [:])
    }

    @Test func theLaterOfTwoEditsWins() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.phrase("p", "start")
        try await syncAll(a, b)
        try a.phrase("p", "from a")
        try await a.runner.notice()
        try b.phrase("p", "from b")
        try await b.runner.notice()
        try await syncAll(b, a)
        expectSame(a, b, phrases: ["p": "from b"])
    }

    @Test func noticingKeepsAnEditsTimeWithoutICloud() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.phrase("p", "start")
        try await syncAll(a, b)
        await cloud.set(isDown: true)
        try a.phrase("p", "from a")
        await #expect(throws: FakeCloud.Offline.self) { try await a.sync() }
        try await a.runner.notice()
        try b.phrase("p", "from b")
        try await b.runner.notice()
        await cloud.set()
        // A syncs last, and its edit is still the older.
        try await syncAll(b, a)
        expectSame(a, b, phrases: ["p": "from b"])
    }

    @Test func manyDeletesAreHeldUntilApproved() async throws {
        let a = try mac("a"), b = try mac("b")
        for index in 0..<12 { try a.word("w\(index)", "W") }
        try await syncAll(a, b)
        for index in 0..<12 { try a.words.remove(heard: "w\(index)") }
        let report = try await a.sync()
        guard case .manyDeletes(let ids) = report.held[.spelling] else { Issue.record("not held \(report)"); return }
        #expect(ids.count == 12)
        try await b.sync()
        #expect(b.wordList.count == 12)
        #expect(try await a.sync(approved: Set(ids)).held.isEmpty)
        let applied = try await b.sync()
        #expect(applied.applied == Set(ids))
        expectSame(a, b, words: [:])
        #expect(b.words.status == .loaded(count: 0))
    }

    @Test func anEditDuringARunIsntOverwritten() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.phrase("p", "start")
        try await syncAll(a, b)
        try a.phrase("p", "from a")
        try await a.sync()
        let typed = OSAllocatedUnfairLock(initialState: false)
        await b.runner.onStep { step in
            guard step == .savedBeforeWriting,
                !typed.withLock({
                    let was = $0; $0 = true; return was
                })
            else { return }
            try b.phrase("p", "typed during the run")
            try b.word("new", "New")
        }
        let report = try await b.sync()
        #expect(!report.isStale)
        try await syncAll(a, b)
        expectSame(a, b, words: ["new": "New"], phrases: ["p": "typed during the run"])
    }

    @Test func somethingTypedDuringAFirstSyncIsKept() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.phrase("p", "from a")
        try await a.sync()
        try b.phrase("p", "before")
        let typed = OSAllocatedUnfairLock(initialState: false)
        await b.runner.onStep { step in
            guard step == .savedBeforeWriting,
                !typed.withLock({
                    let was = $0; $0 = true; return was
                })
            else { return }
            try b.phrase("p", "typed during the run")
        }
        try await b.sync()
        try await syncAll(a, b)
        expectSame(a, b, phrases: ["p": "typed during the run"])
    }

    /// Nothing is noted for an entry both sides already agree on, so only the dropped plan's memory says the user typed it.
    @Test func anAgreedEntryChangedDuringAFirstSyncIsKept() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.phrase("p", "same")
        try await a.sync()
        try b.phrase("p", "same")
        try b.phrase("q", "only here")
        let typed = OSAllocatedUnfairLock(initialState: false)
        await b.runner.onStep { step in
            guard step == .savedBeforeWriting,
                !typed.withLock({
                    let was = $0; $0 = true; return was
                })
            else { return }
            try b.phrase("p", "typed during the run")
        }
        try await b.sync()
        try await syncAll(a, b)
        expectSame(a, b, phrases: ["p": "typed during the run", "q": "only here"])
    }

    @Test func aStoreThatKeepsChangingIsLeftForTheNextRun() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.phrase("p", "from a")
        try await a.sync()
        let count = OSAllocatedUnfairLock(initialState: 0)
        await b.runner.onStep { step in
            guard step == .savedBeforeWriting else { return }
            let number = count.withLock {
                $0 += 1; return $0
            }
            try b.phrase("local", "\(number)")
        }
        let before = await cloud.fetches
        let report = try await b.sync()
        #expect(report.isStale && report.applied.isEmpty)
        #expect(await cloud.fetches - before == 4)
        #expect(b.phraseList == ["local": "4"])
    }

    @Test func syncHoldsTheLockOnlyWhileItWrites() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.phrase("p", "x")
        try a.word("w", "W")
        try await syncAll(a, b)
        try a.phrase("p", "y")
        try await a.sync()
        try b.phrase("q", "to send")
        try FileManager.default.removeItem(at: b.words.url)
        let seen = OSAllocatedUnfairLock(initialState: [String]())
        await b.runner.onStep { step in seen.withLock { $0.append("\(step) \(isLocked(b.folder))") } }
        let fetches = Calls(initialState: 0), sends = Calls(initialState: 0)
        await cloud.during(
            fetch: {
                _ = fetches.next()
                #expect(!isLocked(b.folder))
            },
            send: {
                _ = sends.next()
                #expect(!isLocked(b.folder))
            })
        try await b.sync()
        #expect(fetches.withLock { $0 } == 1 && sends.withLock { $0 } == 1)
        let steps = seen.withLock { $0 }
        for step in [SyncRunner.Step.putBack(.spelling), .wrote(.phrase)] { #expect(steps.contains("\(step) true")) }
        #expect(steps.contains("savedBeforeWriting false") && steps.contains("savedAfterWriting false"))
    }

    /// B stops partway through taking A's changes and sending its own. A changes the same things again before B runs
    /// again, and those later changes win: B never takes what it had written for something its user typed.
    @Test(arguments: [
        SyncRunner.Step.savedBeforeWriting, .wrote(.spelling), .wrote(.phrase), .wrote(.transform), .savedAfterWriting, .sent,
        .savedAfterSending,
    ])
    func aStopAfterAnyStepLosesNothing(_ stop: SyncRunner.Step) async throws {
        let a = try mac("a"), b = try mac("b")
        try a.word("w", "0")
        try a.phrase("p", "0")
        let transform = try a.transforms.save(name: "T", instruction: "0")
        try await syncAll(a, b)

        try a.word("w", "1")
        try a.phrase("p", "1")
        try a.transforms.save(name: "T", instruction: "1", replacing: transform.id)
        try await a.sync()
        try b.phrase("mine", "b")
        await b.runner.onStep { if $0 == stop { throw Stopped() } }
        await #expect(throws: Stopped.self) { try await b.sync() }
        await b.runner.onStep { _ in }

        try a.word("w", "2")
        try a.phrase("p", "2")
        try a.transforms.save(name: "T", instruction: "2", replacing: transform.id)
        try await a.sync()
        try await syncAll(b, a)
        expectSame(a, b, words: ["w": "2"], phrases: ["p": "2", "mine": "b"], transforms: ["T": "2"])
    }

    @Test func aLostReplyLosesNothing() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.phrase("p", "1")
        await cloud.set(losesReplies: true)
        let report = try await a.sync()
        #expect(report.unsent == [SyncID(.phrase, "p")] && report.sendError != nil)
        await cloud.set()
        try await b.sync()
        try a.phrases.remove(Snippet(trigger: "p", expansion: "1"))
        try await syncAll(a, b)
        expectSame(a, b, phrases: [:])
    }

    @Test func aCopiedMacTakesANewID() async throws {
        let a = try mac("a")
        try a.phrase("p", "1")
        try await a.sync()
        let folder = TestScratch.folder("sync-copy")
        try FileManager.default.copyItem(at: a.folder, to: folder)
        let copy = try Mac(cloud, clock, hardware: "new hardware", folder: folder)
        try await copy.runner.notice()
        let id = try #require(copy.memory?.macID)
        #expect(id != a.memory?.macID)
        #expect(copy.memory?.entries == a.memory?.entries)
        try await copy.sync()
        #expect(copy.memory?.macID == id)
        let saved = try String(contentsOf: copy.memoryURL, encoding: .utf8)
        #expect(!saved.contains("new hardware"))
        let records = await cloud.records
        #expect(!records.values.contains { "\($0)".contains("new hardware") })
    }

    /// Noticing first gives the restored Mac counters above iCloud's, which mustn't hide that it went back.
    @Test(arguments: [false, true])
    func aRestoredMacTakesANewID(noticesFirst: Bool) async throws {
        let a = try mac("a"), b = try mac("b")
        try a.phrase("p", "old")
        try await syncAll(a, b)
        let id = try #require(a.memory?.macID)
        let backup = TestScratch.folder("sync-backup")
        try FileManager.default.copyItem(at: a.folder, to: backup)
        try a.phrase("p", "new")
        try await syncAll(a, b)

        try FileManager.default.removeItem(at: a.folder)
        try FileManager.default.copyItem(at: backup, to: a.folder)
        let restored = try Mac(cloud, clock, hardware: "a", folder: a.folder)
        if noticesFirst {
            try restored.phrase("added", "offline")
            try await restored.runner.notice()
            #expect(restored.memory?.macID == id)
        }
        try await restored.sync()
        #expect(restored.memory?.macID != id)
        try await syncAll(restored, b)
        expectSame(restored, b, phrases: noticesFirst ? ["p": "new", "added": "offline"] : ["p": "new"])
    }

    @Test(arguments: [false, true])
    func aMissingFileIsFilledAgain(noticesFirst: Bool) async throws {
        let a = try mac("a"), b = try mac("b")
        try a.word("one", "1")
        try a.word("two", "2")
        try a.phrase("p", "x")
        try a.transforms.save(name: "T", instruction: "x")
        try await syncAll(a, b)
        for name in ["dictionary.json", "phrases.json", "custom-transforms.json"] {
            try FileManager.default.removeItem(at: a.folder.appendingPathComponent(name))
        }
        if noticesFirst {
            await cloud.set(isDown: true)
            try await a.runner.notice()
            expectSame(a, words: ["one": "1", "two": "2"], phrases: ["p": "x"], transforms: ["T": "x"])
            await cloud.set()
        }
        try await syncAll(a, b)
        expectSame(a, b, words: ["one": "1", "two": "2"], phrases: ["p": "x"], transforms: ["T": "x"])
    }

    @Test func anUnreadableFileIsLeftAloneAndHeld() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.phrase("p", "x")
        try await syncAll(a, b)
        try Data("broken".utf8).write(to: b.phrases.url)
        try a.phrase("q", "y")
        try await a.sync()
        let report = try await b.sync()
        #expect(report.held == [.phrase: .unreadable])
        #expect(try String(contentsOf: b.phrases.url, encoding: .utf8) == "broken")
        try await a.sync()
        #expect(a.phraseList == ["p": "x", "q": "y"])
    }

    @Test func aRefusedValueIsReportedAndKeptInICloud() async throws {
        let a = try mac("a"), b = try mac("b")
        let long = String(repeating: "x", count: 200)
        try Data("[{\"heard\":\"a\",\"written\":\"\(long)\"},{\"heard\":\"b\",\"written\":\"B\"}]".utf8).write(to: a.words.url)
        try await a.sync()
        let report = try await b.sync()
        #expect(report.refused == [SyncID(.spelling, "a")] && report.applied == [SyncID(.spelling, "b")])
        try await syncAll(b, a)
        #expect(a.wordList == ["a": long, "b": "B"])
        #expect(b.wordList == ["b": "B"])
    }

    @Test func applyingCanBePutOff() async throws {
        let isBusy = OSAllocatedUnfairLock(initialState: false)
        let a = try mac("a")
        let b = try Mac(cloud, clock, hardware: "b", canApply: { !isBusy.withLock { $0 } })
        try a.phrase("p", "0")
        try await syncAll(a, b)
        try a.phrase("p", "1")
        try await a.sync()
        isBusy.withLock { $0 = true }
        try b.word("typed", "Typed")
        let report = try await b.sync()
        #expect(report.isPutOff && report.applied.isEmpty)
        #expect(b.phraseList == ["p": "0"])
        #expect(b.memory?.entries[SyncID(.spelling, "typed")] != nil)
        isBusy.withLock { $0 = false }
        try await syncAll(b, a)
        expectSame(a, b, words: ["typed": "Typed"], phrases: ["p": "1"])
    }

    @Test func aCallDuringARunAsksForOneMore() async throws {
        let a = try mac("a")
        try a.phrase("p", "0")
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let cloud = cloud
        await cloud.during(fetch: {
            guard
                calls.withLock({
                    $0 += 1; return $0
                }) == 1
            else { return }
            for _ in 0..<2 {
                let queued = try await a.runner.sync()
                #expect(queued == nil)
            }
        })
        try await a.sync()
        #expect(await cloud.fetches == 2)
        await cloud.during()
        try await a.sync()
        #expect(await cloud.fetches == 3)
    }

    @Test func aDeleteMadeWhileOffReachesTheOthers() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.word("w", "W")
        try a.word("kept", "K")
        try await syncAll(a, b)
        await a.runner.turnOff()
        try a.words.remove(heard: "w")
        let memory = a.memoryBytes
        let fetches = await cloud.fetches
        #expect(try await a.runner.sync() == nil)
        try await a.runner.notice()
        #expect(await cloud.fetches == fetches)
        #expect(a.memoryBytes == memory && memory != nil)
        await a.runner.turnOn()
        try await syncAll(a, b)
        expectSame(a, b, words: ["kept": "K"])
    }

    @Test(arguments: [false, true])
    func turningOffDuringAFetchSavesNothing(onAgainAtOnce: Bool) async throws {
        let asked = Calls(initialState: 0)
        let a = try Mac(
            cloud, clock, hardware: "a",
            canApply: {
                _ = asked.next()
                return true
            })
        try a.phrase("p", "0")
        try await a.sync()
        try a.phrase("p", "1")
        let memory = a.memoryBytes
        let records = await cloud.records
        let calls = OSAllocatedUnfairLock(initialState: 0)
        await cloud.during(fetch: {
            guard
                calls.withLock({
                    $0 += 1; return $0
                }) == 1
            else { return }
            // Asked for before turning off, so it doesn't start.
            _ = try await a.runner.sync()
            await a.runner.turnOff()
            if onAgainAtOnce { await a.runner.turnOn() }
        })
        try await a.sync()
        // Only the first run asked whether it could apply.
        #expect(calls.withLock { $0 } == 1 && asked.withLock { $0 } == 1)
        #expect(a.memoryBytes == memory)
        #expect(await cloud.records == records)
    }

    @Test func turningOffDuringASendSavesNothingMore() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.word("w", "W")
        let saved = OSAllocatedUnfairLock<Data?>(initialState: nil)
        await cloud.during(send: {
            saved.withLock { $0 = a.memoryBytes }
            await a.runner.turnOff()
        })
        try await a.sync()
        #expect(a.memoryBytes == saved.withLock { $0 })
        await cloud.during()
        // The send went through unrecorded, and a delete made now still counts.
        try a.words.remove(heard: "w")
        await a.runner.turnOn()
        try await b.sync()
        try await syncAll(a, b)
        expectSame(a, b, words: [:])
    }

    @Test(arguments: [false, true])
    func aResetDeletesTheMemoryAndMarkersAndNothingElse(duringSend: Bool) async throws {
        let a = try mac("a")
        try a.phrase("p", "0")
        try await a.sync()
        try a.phrase("p", "1")
        try a.word("new", "New")
        #expect(a.markers == ["sync-started-spelling"])
        let files = try FileManager.default.contentsOfDirectory(atPath: a.folder.path).sorted()
        // The marker goes to the memory before a run gets as far as fetching, so leave another.
        let reset: @Sendable () async throws -> Void = {
            try SyncMarker.noteStart(of: a.transforms.url, kind: .transform)
            try await a.runner.reset()
        }
        await cloud.during(fetch: duringSend ? nil : reset, send: duringSend ? reset : nil)
        try await a.sync()
        #expect(a.memory == nil && a.markers.isEmpty)
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: a.folder.path).sorted()
                == files.filter { !$0.hasPrefix("sync-started-") && $0 != "sync-memory.json" })
        #expect(a.phraseList == ["p": "1"] && a.wordList == ["new": "New"])
        // It isn't off: the next run starts over.
        await cloud.during()
        try await a.sync()
        #expect(a.memory != nil)
    }

    /// The file is gone and something is saved before sync looks, so the file there now holds only what was just saved.
    @Test(arguments: Library.allCases, [false, true])
    private func aSaveAfterALostFileDeletesNothing(_ library: Library, noticesFirst: Bool) async throws {
        let a = try mac("a"), b = try mac("b")
        try a.add("one", to: library)
        try a.add("two", to: library)
        try await syncAll(a, b)
        try FileManager.default.removeItem(at: a.url(of: library))
        try a.add("three", to: library)
        #expect(a.markers.count == 1)
        if noticesFirst {
            try await a.runner.notice()
            #expect(a.markers.isEmpty)
        }
        try await syncAll(a, b)
        for mac in [a, b] { #expect(mac.names(in: library) == ["one", "two", "three"]) }
        #expect(a.markers.isEmpty)
    }

    @Test func openingALostDictionaryDeletesNothing() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.word("one", "1")
        try a.word("two", "2")
        try await syncAll(a, b)
        try FileManager.default.removeItem(at: a.words.url)
        try a.words.createIfMissing()
        try await syncAll(a, b)
        for mac in [a, b] { #expect(Set(mac.wordList.keys) == ["one", "two", "mouth type", "super whisper"]) }
    }

    @Test(arguments: [
        SyncRunner.Step.putBack(.spelling), .putBack(.phrase), .putBack(.transform), .savedBeforeWriting, .wrote(.spelling), .wrote(.phrase),
        .wrote(.transform), .savedAfterWriting, .sent, .savedAfterSending,
    ])
    func aStopAfterAnyStepAfterALostFileDeletesNothing(_ stop: SyncRunner.Step) async throws {
        let a = try mac("a"), b = try mac("b")
        for library in Library.allCases {
            try a.add("one", to: library)
            try a.add("two", to: library)
        }
        try await syncAll(a, b)
        for library in Library.allCases { try b.add("from b", to: library) }
        try await b.sync()
        for library in Library.allCases {
            try FileManager.default.removeItem(at: a.url(of: library))
            try a.add("three", to: library)
        }
        let stopped = OSAllocatedUnfairLock(initialState: false)
        await a.runner.onStep { step in
            guard step == stop else { return }
            stopped.withLock { $0 = true }
            throw Stopped()
        }
        await #expect(throws: Stopped.self) { try await a.sync() }
        #expect(stopped.withLock { $0 })
        await a.runner.onStep { _ in }
        try await syncAll(a, b)
        for mac in [a, b] {
            for library in Library.allCases { #expect(mac.names(in: library) == ["one", "two", "three", "from b"], "\(library)") }
        }
        #expect(a.markers.isEmpty)
    }

    @Test func theMarkerStaysUntilEverythingIsBack() async throws {
        let a = try mac("a")
        try a.word("one", "1")
        try await a.sync()
        try FileManager.default.removeItem(at: a.words.url)
        try a.word("two", "2")
        let seen = OSAllocatedUnfairLock(initialState: false)
        await a.runner.onStep { step in
            guard step == .putBack(.spelling) else { return }
            seen.withLock { $0 = true }
            #expect(a.markers == ["sync-started-spelling"])
            #expect(a.wordList == ["one": "1", "two": "2"])
            #expect(isLocked(a.folder))
            throw Stopped()
        }
        await #expect(throws: Stopped.self) { try await a.runner.notice() }
        #expect(seen.withLock { $0 })
        await a.runner.onStep { _ in }
        try await a.runner.notice()
        #expect(a.markers.isEmpty && a.wordList == ["one": "1", "two": "2"])
    }

    /// B's library was empty when it joined, so its first save there starts the file. That's an edit, and the later one wins.
    @Test func aFirstSaveInAnEmptyLibraryBeatsAnOlderValue() async throws {
        let a = try mac("a"), b = try mac("b")
        try await b.sync()
        try a.phrase("p", "old")
        try await a.sync()
        try b.phrase("p", "new")
        #expect(b.markers == ["sync-started-phrase"])
        try await syncAll(b, a)
        expectSame(a, b, phrases: ["p": "new"])
        #expect(b.markers.isEmpty)
    }

    @Test func whatIsSavedAfterALossIsKeptOverWhatMemoryHeld() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.phrase("p", "old")
        try a.phrase("q", "kept")
        try await syncAll(a, b)
        try FileManager.default.removeItem(at: a.phrases.url)
        try a.phrase("p", "new")
        try await syncAll(a, b)
        expectSame(a, b, phrases: ["p": "new", "q": "kept"])
    }

    enum Change: CaseIterable {
        case delete, edit, add
    }

    @Test(arguments: Change.allCases, [false, true])
    func anUnsentChangeOutlivesALostFile(_ change: Change, recreated: Bool) async throws {
        let a = try mac("a"), b = try mac("b")
        try a.phrase("kept", "1")
        try a.phrase("changed", "1")
        try await syncAll(a, b)
        var expected = ["kept": "1", "changed": "1"]
        switch change {
        case .delete:
            try a.phrases.remove(Snippet(trigger: "changed", expansion: "1"))
            expected["changed"] = nil
        case .edit:
            try a.phrase("changed", "2")
            expected["changed"] = "2"
        case .add:
            try a.phrase("added", "1")
            expected["added"] = "1"
        }
        try await a.runner.notice()
        try FileManager.default.removeItem(at: a.phrases.url)
        if recreated {
            try a.phrase("fresh", "1")
            expected["fresh"] = "1"
        }
        try await syncAll(a, b)
        expectSame(a, b, phrases: expected)
        #expect(a.markers.isEmpty)
    }

    /// Longer than the app lets anyone type, but the file held them.
    @Test func whatOnlyAHandCouldHaveWrittenIsPutBack() async throws {
        let a = try mac("a")
        let long = String(repeating: "x", count: 600)
        try Data("[{\"heard\":\"a\",\"written\":\"\(long)\"}]".utf8).write(to: a.words.url)
        try Data("{\"version\":1,\"transforms\":[{\"id\":\"t\",\"name\":\"Clean up\",\"instruction\":\"\(long)\"}]}".utf8)
            .write(to: a.transforms.url)
        try await a.sync()
        try FileManager.default.removeItem(at: a.words.url)
        try FileManager.default.removeItem(at: a.transforms.url)
        try await a.runner.notice()
        #expect(a.wordList == ["a": long])
        #expect(a.transformList == ["Clean up": long])
        #expect(a.markers.isEmpty)
    }

    @Test func whatCantAllBePutBackHoldsTheKindAndKeepsTheMarker() async throws {
        let a = try mac("a"), b = try mac("b")
        let big = String(repeating: "b", count: 16_000)
        for index in 0..<64 { try a.phrase("big \(index)", big) }
        try await syncAll(a, b)
        try FileManager.default.removeItem(at: a.phrases.url)
        try a.phrase("new 1", big)
        try a.phrase("new 2", big)
        try a.word("w", "W")
        let file = try Data(contentsOf: a.phrases.url)
        let report = try await a.sync()
        #expect(report.held == [.phrase: .unreadable])
        #expect(a.markers == ["sync-started-phrase"])
        #expect(try Data(contentsOf: a.phrases.url) == file)
        try await b.sync()
        #expect(b.phraseList.count == 64 && b.wordList == ["w": "W"])
        // With room again, they all go back.
        for index in 1...2 { try a.phrases.remove(Snippet(trigger: "new \(index)", expansion: big)) }
        try await syncAll(a, b)
        #expect(a.phraseList.count == 64 && b.phraseList.count == 64 && a.markers.isEmpty)
    }

    @Test func aSaveThatCantBeMarkedWritesNothingAndDeletesNothing() async throws {
        let a = try mac("a"), b = try mac("b")
        let words = ["one": "1", "two": "2", "three": "3"]
        for (heard, written) in words { try a.word(heard, written) }
        try await syncAll(a, b)
        try FileManager.default.removeItem(at: a.words.url)
        let marker = SyncMarker.url(.spelling, in: a.folder)
        // A link into a folder that isn't there: writing through it fails.
        try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: a.folder.appendingPathComponent("nowhere/marker"))
        #expect(throws: FileVocabulary.WriteError.failed(SyncMarker.Failed().localizedDescription)) { try a.word("four", "4") }
        #expect(!FileManager.default.fileExists(atPath: a.words.url.path))
        // Nor can sync put them back, so it leaves the kind alone.
        let report = try await a.sync()
        #expect(report.held == [.spelling: .unreadable])
        try await b.sync()
        #expect(b.wordList == words)
        try FileManager.default.removeItem(at: marker)
        try a.word("four", "4")
        try await syncAll(a, b)
        expectSame(a, b, words: words.merging(["four": "4"]) { $1 })
    }

    /// The records match what the plan read, and the marker alone ends it.
    @Test func aMarkerSeenBeforeWritingStartsOver() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.phrase("p", "from a")
        try await a.sync()
        let tries = Calls(initialState: 0)
        await b.runner.onStep { step in
            guard step == .savedBeforeWriting, tries.next() == 1 else { return }
            try Data().write(to: SyncMarker.url(.phrase, in: b.folder))
        }
        let report = try await b.sync()
        #expect(tries.withLock { $0 } == 2)
        #expect(!report.isStale && b.phraseList == ["p": "from a"] && b.markers.isEmpty)
    }

    /// Only the phrases have something to write, so for the others the records alone wouldn't end the plan.
    @Test(arguments: Library.allCases)
    private func aFileThatGoesBeforeWritingStartsOver(_ library: Library) async throws {
        let a = try mac("a"), b = try mac("b")
        for each in Library.allCases { try a.add("one", to: each) }
        try await syncAll(a, b)
        try a.add("two", to: .phrases)
        try await a.sync()
        let tries = Calls(initialState: 0)
        await b.runner.onStep { step in
            guard step == .savedBeforeWriting, tries.next() == 1 else { return }
            try FileManager.default.removeItem(at: b.url(of: library))
        }
        let report = try await b.sync()
        #expect(tries.withLock { $0 } == 2 && !report.isStale)
        for mac in [a, b] {
            if mac.folder == b.folder { try await syncAll(a, b) }
            #expect(mac.names(in: .phrases) == ["one", "two"])
            #expect(mac.names(in: .spellings) == ["one"] && mac.names(in: .transforms) == ["one"])
        }
    }

    /// The file didn't exist, so what's typed starts it and marks it, with the first sync still going.
    @Test func somethingTypedIntoANewFileDuringAFirstSyncIsKept() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.word("w", "from a")
        try await a.sync()
        let tries = Calls(initialState: 0)
        await b.runner.onStep { step in
            guard step == .savedBeforeWriting, tries.next() == 1 else { return }
            try b.word("w", "typed during the run")
            #expect(b.markers == ["sync-started-spelling"])
        }
        try await b.sync()
        try await syncAll(a, b)
        expectSame(a, b, words: ["w": "typed during the run"])
    }

    @Test func aWriteThatCantBeConfirmedEndsTheRunBeforeSending() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.phrase("p", "0")
        try await syncAll(a, b)
        try a.phrase("p", "1")
        try await a.sync()
        try b.word("mine", "B")
        let records = await cloud.records
        // The dictionary was just started, and is flushed before the run uses it.
        await #expect(throws: SyncStop.unconfirmed) {
            try await SyncFile.$onLibraryFlush.withValue({ $0.lastPathComponent != "phrases.json" }) { try await b.sync() }
        }
        #expect(await cloud.records == records)
        #expect(b.memory?.writing.isEmpty == false)
        #expect(b.phraseList == ["p": "1"])
        // What sync had written isn't taken for something typed.
        try a.phrase("p", "2")
        try await a.sync()
        try await syncAll(b, a)
        expectSame(a, b, words: ["mine": "B"], phrases: ["p": "2"])
    }

    /// The new file reads back, so only the flush tells that it isn't on the disk.
    @Test func anUnconfirmedWriteIsntUsedUntilItsFlushed() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.phrase("p", "0")
        try await syncAll(a, b)
        try a.phrase("p", "1")
        try await a.sync()
        try b.word("mine", "B")
        let records = await cloud.records
        let fetches = Calls(initialState: 0)
        await cloud.during(fetch: {
            guard fetches.next() == 1 else { return }
            let queued = try await b.runner.sync()
            #expect(queued == nil)
        })
        func expectKept(_ run: @Sendable () async throws -> Void) async throws {
            await #expect(throws: SyncStop.unconfirmed) {
                try await SyncFile.$onLibraryFlush.withValue({ $0.lastPathComponent != "phrases.json" }) { try await run() }
            }
            #expect(await cloud.records == records)
            #expect(b.memory?.writing.keys.map(\.kind) == [.phrase])
        }
        try await expectKept { try await b.sync() }
        // The queued pass ran, and was stopped too.
        #expect(fetches.withLock { $0 } == 2)
        try await expectKept { try await b.sync() }
        try await expectKept { try await b.runner.notice() }
        try await b.sync()
        #expect(b.memory?.writing.isEmpty == true)
        try a.phrase("p", "2")
        try await a.sync()
        try await syncAll(b, a)
        expectSame(a, b, words: ["mine": "B"], phrases: ["p": "2"])
    }

    @Test func theSecondOfTwoLibrariesThatCantBeConfirmedKeepsBothNotes() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.word("w", "0")
        try a.phrase("p", "0")
        try await syncAll(a, b)
        try a.word("w", "1")
        try a.phrase("p", "1")
        try await a.sync()
        try b.transforms.save(name: "Mine", instruction: "x")
        let records = await cloud.records
        for _ in 0..<2 {
            await #expect(throws: SyncStop.unconfirmed) {
                try await SyncFile.$onLibraryFlush.withValue({ $0.lastPathComponent != "phrases.json" }) { try await b.sync() }
            }
            #expect(await cloud.records == records)
            #expect(Set((b.memory?.writing.keys.map(\.kind)) ?? []) == [.spelling, .phrase])
        }
        try await b.sync()
        try a.word("w", "2")
        try a.phrase("p", "2")
        try await a.sync()
        try await syncAll(b, a)
        expectSame(a, b, words: ["w": "2"], phrases: ["p": "2"], transforms: ["Mine": "x"])
    }

    @Test func aPutBackThatCantBeConfirmedIsFinishedNextTime() async throws {
        let a = try mac("a")
        try a.phrase("p", "0")
        try await a.sync()
        try FileManager.default.removeItem(at: a.phrases.url)
        // The second time nothing is missing, and the marker still waits for a flush.
        for _ in 0..<2 {
            await #expect(throws: SyncStop.unconfirmed) {
                try await SyncFile.$onLibraryFlush.withValue({ _ in false }) { try await a.runner.notice() }
            }
            #expect(a.markers == ["sync-started-phrase"])
        }
        try await a.runner.notice()
        #expect(a.markers.isEmpty && a.phraseList == ["p": "0"])
    }

    @Test func aCallWhileOffKeepsNothing() async throws {
        let a = try mac("a")
        for index in 0..<12 { try a.word("w\(index)", "W") }
        try await a.sync()
        for index in 0..<12 { try a.words.remove(heard: "w\(index)") }
        let ids = Set((0..<12).map { SyncID(.spelling, "w\($0)") })
        await a.runner.turnOff()
        #expect(try await a.runner.sync(approved: ids) == nil)
        await a.runner.turnOn()
        #expect(try await a.sync().held[.spelling] != nil)
    }

    @Test func aCallWhileOffDuringASendQueuesNothing() async throws {
        let a = try mac("a")
        for index in 0..<12 { try a.word("w\(index)", "W") }
        try await a.sync()
        for index in 0..<12 { try a.words.remove(heard: "w\(index)") }
        try a.phrase("p", "to send")
        let ids = Set((0..<12).map { SyncID(.spelling, "w\($0)") })
        let sends = Calls(initialState: 0)
        await cloud.during(send: {
            guard sends.next() == 1 else { return }
            await a.runner.turnOff()
            let queued = try await a.runner.sync(approved: ids)
            #expect(queued == nil)
            await a.runner.turnOn()
        })
        let fetches = await cloud.fetches
        try await a.sync()
        #expect(sends.withLock { $0 } == 1)
        #expect(await cloud.fetches - fetches == 1)
        #expect(try await a.sync().held[.spelling] != nil)
    }

    @Test(arguments: [false, true])
    func anErrorFromARunThatWasStoppedIsntReported(isReset: Bool) async throws {
        let asked = Calls(initialState: 0)
        let a = try Mac(
            cloud, clock, hardware: "a",
            canApply: {
                _ = asked.next()
                return true
            })
        try a.phrase("p", "0")
        await cloud.during(fetch: {
            if isReset { try await a.runner.reset() } else { await a.runner.turnOff() }
            throw FakeCloud.Offline()
        })
        #expect(try await a.runner.sync() == SyncReport())
        #expect(asked.withLock { $0 } == 0 && a.memory == nil)
        await a.runner.turnOn()
        await cloud.during(send: {
            if isReset { try await a.runner.reset() } else { await a.runner.turnOff() }
            throw FakeCloud.Offline()
        })
        let report = try await a.sync()
        #expect(report.sendError == nil && report.unsent.isEmpty)
        #expect((a.memory == nil) == isReset)
    }

    @Test func turningOffWhileAskingToApplySavesNothing() async throws {
        let a = try mac("a")
        try a.phrase("p", "0")
        try await a.sync()
        let off = OSAllocatedUnfairLock<SyncRunner?>(initialState: nil)
        let b = try Mac(
            cloud, clock, hardware: "b",
            canApply: {
                await off.withLock { $0 }?.turnOff()
                return true
            })
        off.withLock { $0 = b.runner }
        try await b.sync()
        #expect(b.memory == nil && b.phraseList.isEmpty)
    }

    @Test func eachPassHasItsOwnReport() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.phrase("p", "from a")
        try await a.sync()
        try b.phrase("q", "from b")
        let sends = Calls(initialState: 0)
        await cloud.during(send: {
            guard sends.next() == 1 else { return }
            let queued = try await b.runner.sync()
            #expect(queued == nil)
        })
        let fetches = await cloud.fetches
        let report = try await b.sync()
        #expect(await cloud.fetches - fetches == 2)
        #expect(report.applied.isEmpty && b.phraseList == ["p": "from a", "q": "from b"])
    }

    @Test func aResetThatCantGetTheLockDeletesNothing() async throws {
        let a = try mac("a")
        try a.phrase("p", "0")
        try await a.sync()
        await a.runner.wait(forLock: .milliseconds(50))
        let held = try HeldLock(a.folder)
        await #expect(throws: LibraryLock.Busy.self) { try await a.runner.reset() }
        held.release()
        #expect(a.memory != nil)
    }

    /// As a save that stops after the marker and before the file leaves it.
    @Test func aMarkerWithoutItsFileDeletesNothing() async throws {
        let a = try mac("a"), b = try mac("b")
        for library in Library.allCases { try a.add("one", to: library) }
        try await syncAll(a, b)
        for library in Library.allCases { try FileManager.default.removeItem(at: a.url(of: library)) }
        try SyncMarker.noteStart(of: a.words.url, kind: .spelling)
        try SyncMarker.noteStart(of: a.phrases.url, kind: .phrase)
        try SyncMarker.noteStart(of: a.transforms.url, kind: .transform)
        #expect(a.markers.count == 3)
        try await syncAll(a, b)
        for mac in [a, b] {
            for library in Library.allCases { #expect(mac.names(in: library) == ["one"], "\(library)") }
        }
        #expect(a.markers.isEmpty)
    }

    @Test(arguments: Library.allCases)
    private func emptyingAListIsARealDelete(_ library: Library) async throws {
        let a = try mac("a"), b = try mac("b")
        try a.add("one", to: library)
        try a.add("two", to: library)
        try await syncAll(a, b)
        try a.remove("one", from: library)
        try a.remove("two", from: library)
        #expect(a.markers.isEmpty)
        #expect(FileManager.default.fileExists(atPath: a.url(of: library).path))
        try await syncAll(a, b)
        for mac in [a, b] { #expect(mac.names(in: library).isEmpty) }
    }

    @Test(arguments: [("garbage", SyncStop.unreadableMemory), (#"{"format":2}"#, SyncStop.newerMemory(2))])
    func aBrokenOrNewerMemoryStopsSyncAndIsKept(_ text: String, _ reason: SyncStop) async throws {
        let a = try mac("a")
        try a.phrase("p", "0")
        try Data(text.utf8).write(to: a.memoryURL)
        await #expect(throws: reason) { try await a.sync() }
        await #expect(throws: reason) { try await a.runner.notice() }
        #expect(try String(contentsOf: a.memoryURL, encoding: .utf8) == text)
        #expect(await cloud.records.isEmpty)
    }

    @Test func onlyTheUserCanReadTheMemory() async throws {
        let a = try mac("a")
        try a.phrase("p", "0")
        for _ in 0..<2 {
            try await a.sync()
            let permissions = try FileManager.default.attributesOfItem(atPath: a.memoryURL.path)[.posixPermissions] as? Int
            #expect(permissions == 0o600)
        }
    }

    @Test func syncStopsWhenTheLockIsNeverLetGo() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.phrase("p", "0")
        try await a.sync()
        await b.runner.wait(forLock: .milliseconds(50))
        let descriptor = open(b.folder.appendingPathComponent(LibraryLock.fileName).path, O_RDWR | O_CREAT, S_IRUSR | S_IWUSR)
        #expect(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
        // A wait with no limit would hang here, so let go in the end and fail.
        let rescue = DispatchWorkItem { _ = flock(descriptor, LOCK_UN) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: rescue)
        defer {
            rescue.cancel()
            close(descriptor)
        }
        await #expect(throws: SyncStop.noLock) { try await b.sync() }
        #expect(!FileManager.default.fileExists(atPath: b.phrases.url.path))
        #expect(b.memory == nil)
    }

    @Test func syncDoesntRunWithoutTheLock() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.phrase("p", "0")
        try await a.sync()
        try FileManager.default.createSymbolicLink(
            at: b.folder.appendingPathComponent(LibraryLock.fileName), withDestinationURL: b.folder.appendingPathComponent("nowhere/lock"))
        await #expect(throws: SyncStop.noLock) { try await b.sync() }
        await #expect(throws: SyncStop.noLock) { try await b.runner.notice() }
        #expect(!FileManager.default.fileExists(atPath: b.phrases.url.path))
        #expect(b.memory == nil)
    }

    /// A's edit is noticed while A waits on iCloud, and B's comes after it.
    @Test(arguments: [false, true])
    func aNoticeWhileWaitingOnICloudKeepsTheEditsTime(duringSend: Bool) async throws {
        let a = try mac("a"), b = try mac("b")
        try a.word("w", "0")
        try await syncAll(a, b)
        try a.word("other", "to send")
        let calls = Calls(initialState: 0), isSaved = OSAllocatedUnfairLock(initialState: false)
        let typed: @Sendable () async throws -> Void = {
            guard calls.next() == 1 else { return }
            let before = a.memory?.entries[SyncID(.spelling, "w")]
            try a.word("w", "from a")
            try await a.runner.notice()
            let after = a.memory?.entries[SyncID(.spelling, "w")]
            isSaved.withLock { $0 = after != before }
            try b.word("w", "from b, later")
            try await b.sync()
        }
        await cloud.during(fetch: duringSend ? nil : typed, send: duringSend ? typed : nil)
        try await a.sync()
        #expect(isSaved.withLock { $0 }, "saved before the wait was over")
        await cloud.during()
        try await syncAll(a, b)
        expectSame(a, b, words: ["w": "from b, later", "other": "to send"])
    }

    /// What a dropped plan rereads goes into memory, so it's flushed first.
    @Test func aRereadThatCantBeFlushedIsntNoted() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.phrase("p", "from a")
        try await a.sync()
        try b.phrase("p", "before")
        await b.runner.onStep { step in
            if step == .savedBeforeWriting { try b.phrase("p", "typed during the run") }
        }
        await #expect(throws: SyncStop.unconfirmed) {
            try await SyncFile.$onLibraryFlush.withValue({ _ in false }) { try await b.sync() }
        }
        #expect(b.memory?.entries[SyncID(.phrase, "p")] == nil)
    }
}

extension SyncRunnerTests {
    /// The batch check has passed, so only the store's own read can tell that its file has gone.
    @Test(arguments: [Library.phrases, .transforms])
    private func aFileThatGoesJustBeforeItsWriteIsntStartedAgain(_ library: Library) async throws {
        let a = try mac("a"), b = try mac("b")
        for each in Library.allCases { try a.add("one", to: each) }
        try await syncAll(a, b)
        for each in Library.allCases { try a.add("two", to: each) }
        try await a.sync()
        let earlier: SyncKind = library == .phrases ? .spelling : .phrase
        await b.runner.onStep { step in
            if step == .wrote(earlier) { try FileManager.default.removeItem(at: b.url(of: library)) }
        }
        await #expect(throws: SyncStop.self) { try await b.sync() }
        #expect(!FileManager.default.fileExists(atPath: b.url(of: library).path))
        await b.runner.onStep { _ in }
        try await syncAll(b, a)
        for mac in [a, b] {
            for each in Library.allCases { #expect(mac.names(in: each) == ["one", "two"]) }
        }
    }

    /// The notice can't save while the run waits, and both fetches fail. The edit still keeps the time it was noticed.
    @Test func aNoticeDuringAFailingRunKeepsTheEditsTime() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.word("w", "0")
        try await syncAll(a, b)
        try a.word("w", "from a")
        let calls = Calls(initialState: 0)
        await cloud.during(fetch: {
            guard calls.next() == 1 else { throw FakeCloud.Offline() }
            try await a.runner.notice()
            throw FakeCloud.Offline()
        })
        await #expect(throws: FakeCloud.Offline.self) { try await a.sync() }
        #expect(calls.withLock { $0 } == 2)
        await cloud.during()
        try b.word("w", "from b, later")
        try await b.sync()
        try await syncAll(a, b)
        expectSame(a, b, words: ["w": "from b, later"])
    }

    /// The edit is noticed before the retry goes to iCloud, so what another Mac does while it's there is later.
    @Test func aChangeNoticedDuringAWriteIsOlderThanOneMadeDuringTheRetry() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.word("w", "0")
        try await syncAll(a, b)
        try a.word("other", "to send")
        let calls = Calls(initialState: 0), writes = Calls(initialState: 0)
        await cloud.during(fetch: {
            switch calls.next() {
            case 1: try await a.runner.notice()
            case 2:
                try b.word("w", "from b, later")
                try await b.sync()
            default: break
            }
        })
        await a.runner.onStep { step in
            guard step == .savedBeforeWriting, writes.next() == 1 else { return }
            try a.word("w", "from a")
        }
        try await a.sync()
        await cloud.during()
        try await syncAll(a, b)
        expectSame(a, b, words: ["w": "from b, later", "other": "to send"])
    }

    /// A store told the plan's records leaves a different file alone, bytes and all.
    @Test(arguments: Library.allCases)
    private func aFileReplacedJustBeforeItsWriteKeepsItsBytes(_ library: Library) throws {
        let a = try mac("a"), b = try mac("b")
        try a.add("one", to: library)
        try b.add("other", to: library)
        let store: any SyncStore =
            switch library {
            case .spellings: a.words
            case .phrases: a.phrases
            case .transforms: a.transforms
            }
        guard case .records(let expected) = store.syncState() else {
            Issue.record("The library couldn't be read.")
            return
        }
        let replacement = try Data(contentsOf: b.url(of: library))
        try replacement.write(to: a.url(of: library))
        let write = SyncWrite(id: SyncID(store.syncKind, try #require(expected.keys.first)), value: nil)
        #expect(throws: SyncStop.changed) { try store.syncApply([write], over: expected, restoring: false) }
        #expect(try Data(contentsOf: a.url(of: library)) == replacement)
    }

    @Test(arguments: Library.allCases)
    private func aMarkerThatCantBeWrittenOverIsUsedAsItIs(_ library: Library) async throws {
        let a = try mac("a")
        try a.add("one", to: library)
        try await a.sync()
        try FileManager.default.removeItem(at: a.url(of: library))
        let kind: SyncKind =
            switch library {
            case .spellings: .spelling
            case .phrases: .phrase
            case .transforms: .transform
            }
        let marker = SyncMarker.url(kind, in: a.folder)
        #expect(FileManager.default.createFile(atPath: marker.path, contents: nil, attributes: [.posixPermissions: 0o400]))
        try a.add("two", to: library)
        try await a.sync()
        #expect(a.names(in: library) == ["one", "two"] && a.markers.isEmpty)
    }
}
