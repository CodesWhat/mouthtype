import Foundation
import MouthtypeTestSupport
import Testing
import os
@testable import MouthtypeCore
@testable import MouthtypeMac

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

/// A Mac with real library files, a runner and a transport of its own, on the shared server.
private struct Mac: Sendable {
    let folder: URL
    let words: FileVocabulary
    let phrases: FilePhrases
    let store: FakeCloudStore
    let transport: CloudTransport
    let runner: SyncRunner

    init(_ server: FakeCloudServer, _ clock: Clock, hardware: String, folder: URL = TestScratch.folder("cloud-mac")) throws {
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        words = FileVocabulary(url: folder.appendingPathComponent("dictionary.json"))
        phrases = FilePhrases(url: folder.appendingPathComponent("phrases.json"))
        store = server.store()
        transport = CloudTransport(store: store, folder: folder)
        runner = SyncRunner(folder: folder, stores: [words, phrases], transport: transport, hardwareID: hardware, now: { clock.now() })
    }

    /// Turning sync off and on again, after its data was deleted somewhere else.
    func rejoin() async throws {
        try await transport.forget()
        try await runner.reset()
    }

    func word(_ heard: String, _ written: String) throws { try words.save(heard: heard, written: written) }

    func phrase(_ trigger: String, _ expansion: String) throws {
        let old = try phrases.all().first { $0.trigger == trigger }
        try phrases.save(original: old, phrase: Snippet(trigger: trigger, expansion: expansion))
    }

    func removePhrase(_ trigger: String) throws {
        if let old = try phrases.all().first(where: { $0.trigger == trigger }) { try phrases.remove(old) }
    }

    var wordList: [String: String] { Dictionary(uniqueKeysWithValues: ((try? words.allRules()) ?? []).map { ($0.heard, $0.written) }) }
    var phraseList: [String: String] { Dictionary(uniqueKeysWithValues: ((try? phrases.all()) ?? []).map { ($0.trigger, $0.expansion) }) }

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

private func expectSame(_ macs: Mac..., words: [String: String], phrases: [String: String] = [:], sourceLocation: SourceLocation = #_sourceLocation) {
    for (index, mac) in macs.enumerated() {
        #expect(mac.wordList == words, "mac \(index)", sourceLocation: sourceLocation)
        #expect(mac.phraseList == phrases, "mac \(index)", sourceLocation: sourceLocation)
    }
}

/// SplitMix64, so a failing run can be had again.
private struct Random: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

@Suite struct CloudSyncTests {
    private let server = FakeCloudServer()
    private let clock = Clock()

    private func mac(_ hardware: String) throws -> Mac { try Mac(server, clock, hardware: hardware) }

    @Test func addsEditsAndDeletesReachThreeMacs() async throws {
        let a = try mac("a"), b = try mac("b"), c = try mac("c")
        try a.word("one", "1")
        try a.phrase("p", "first")
        try await syncAll(a, b, c)
        try b.word("two", "2")
        try b.phrase("p", "second")
        try await syncAll(b, c, a)
        expectSame(a, b, c, words: ["one": "1", "two": "2"], phrases: ["p": "second"])
        try c.words.remove(heard: "one")
        try c.removePhrase("p")
        try await syncAll(c, a, b)
        expectSame(a, b, c, words: ["two": "2"])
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
        expectSame(a, b, words: [:], phrases: ["p": "from b"])
    }

    @Test func anEditBeatsADelete() async throws {
        let a = try mac("a"), b = try mac("b"), c = try mac("c")
        try a.phrase("p", "start")
        try await syncAll(a, b, c)
        try a.phrase("p", "edited")
        try await a.runner.notice()
        try b.removePhrase("p")
        try await b.runner.notice()
        try await syncAll(b, a, c)
        expectSame(a, b, c, words: [:], phrases: ["p": "edited"])
    }

    @Test func twoFullMacsAddToEachOtherOnTheirFirstSync() async throws {
        let a = try mac("a"), b = try mac("b")
        for index in 0..<30 {
            try a.word("a\(index)", "A")
            try b.word("b\(index)", "B")
        }
        try a.word("both", "from a")
        try b.word("both", "from b")
        try await syncAll(a, b)
        var all = ["both": "from a"]
        for index in 0..<30 { (all["a\(index)"], all["b\(index)"]) = ("A", "B") }
        expectSame(a, b, words: all)
    }

    @Test func lostRepliesDoNoHarm() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.phrase("p", "start")
        // The first save is the name key's, and the second is the phrase.
        await server.fail(.save, .lostReply)
        await server.fail(.save, .lostReply)
        await #expect(throws: CloudError.offline) { try await a.sync() }
        try await a.sync()
        try await syncAll(a, b)
        expectSame(a, b, words: [:], phrases: ["p": "start"])
        try a.phrase("p", "second")
        await server.fail(.save, .lostReply)
        let report = try await a.sync()
        #expect(report.sendError == CloudError.offline.localizedDescription)
        #expect(report.unsent.count == 1)
        try b.phrase("q", "new")
        try await syncAll(a, b)
        expectSame(a, b, words: [:], phrases: ["p": "second", "q": "new"])
    }

    @Test func anExpiredTokenLosesNothing() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.word("one", "1")
        try await syncAll(a, b)
        try a.words.remove(heard: "one")
        try a.word("two", "2")
        try await a.sync()
        await server.expireTokens()
        try await syncAll(b, a)
        expectSame(a, b, words: ["two": "2"])
    }

    @Test func anEncryptionResetIsFilledAgain() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.word("one", "1")
        try a.word("gone", "x")
        try await syncAll(a, b)
        try a.words.remove(heard: "gone")
        try await syncAll(a, b)
        await server.resetEncryption()
        try await syncAll(b, a)
        expectSame(a, b, words: ["one": "1"])
        // The delete marker went back too, so a Mac that still had the word wouldn't bring it back.
        #expect(await server.items().count == 3)
        let c = try mac("c")
        try await syncAll(c)
        expectSame(c, words: ["one": "1"])
    }

    @Test func deleteFromICloudOnOneMacStopsTheOthersAndTouchesNoLibrary() async throws {
        let a = try mac("a"), b = try mac("b")
        try a.word("one", "1")
        try await syncAll(a, b)
        try await a.transport.deleteAll()
        try await a.runner.reset()
        try b.word("two", "2")
        await #expect(throws: CloudError.deletedElsewhere) { try await b.sync() }
        await #expect(throws: CloudError.deletedElsewhere) { try await b.sync() }
        #expect(await !server.hasZone())
        expectSame(a, words: ["one": "1"])
        expectSame(b, words: ["one": "1", "two": "2"])
    }

    @Test(arguments: [false, true])
    func deletingAndStartingAgainBeforeAnotherMacSyncsBringsNothingBack(relaunching: Bool) async throws {
        let a = try mac("a")
        var b = try mac("b")
        try a.word("one", "1")
        try await syncAll(a, b)
        try await a.transport.deleteAll()
        try await a.runner.reset()
        try a.words.remove(heard: "one")
        try a.word("two", "2")
        try await a.sync()
        let items = await server.items()
        try b.word("three", "3")
        if relaunching { b = try Mac(server, clock, hardware: "b", folder: b.folder) }
        await server.clearLog()
        await #expect(throws: CloudError.deletedElsewhere) { try await b.sync() }
        await #expect(throws: CloudError.deletedElsewhere) { try await b.sync() }
        #expect(await server.count(.save) == 0)
        #expect(await server.items() == items)
        try await a.sync()
        expectSame(a, words: ["two": "2"])
        expectSame(b, words: ["one": "1", "three": "3"])
    }

    enum ResetStop: CaseIterable { case none, relaunch, beforeZone, beforeNames }

    @Test(arguments: ResetStop.allCases)
    func aResetByOneMacLosesNothingOnEither(stop: ResetStop) async throws {
        var a = try mac("a")
        let b = try mac("b")
        try a.word("one", "1")
        try b.phrase("p", "phrase")
        try await syncAll(a, b)
        try a.word("two", "2")
        try b.word("three", "3")
        await server.resetEncryption()
        if stop == .beforeZone || stop == .beforeNames {
            await server.fail(stop == .beforeZone ? .makeZone : .save, .error(.offline))
            await #expect(throws: CloudError.offline) { try await a.sync() }
        }
        if stop != .none { a = try Mac(server, clock, hardware: "a", folder: a.folder) }
        try await syncAll(a, b)
        let words = ["one": "1", "two": "2", "three": "3"]
        expectSame(a, b, words: words, phrases: ["p": "phrase"])
        let new = try mac("c")
        try await new.sync()
        expectSame(new, words: words, phrases: ["p": "phrase"])
    }

    @Test func anAccountSwitchSendsNothingUntilForgotten() async throws {
        let a = try mac("a")
        try a.word("one", "1")
        try await a.sync()
        a.store.signIn("other")
        try a.word("two", "2")
        await #expect(throws: CloudError.accountChanged) { try await a.sync() }
        #expect(await !server.hasZone("other"))
        #expect(await server.items("me").count == 2)
        try await a.transport.forget()
        try await a.runner.reset()
        try await a.sync()
        #expect(await server.items("other").count == 3)
        expectSame(a, words: ["one": "1", "two": "2"])
    }

    @Test func moreThanOneRequestsWorthAllArrives() async throws {
        let a = try mac("a"), b = try mac("b")
        // Written in one go, since each save through the store is a flush to disk.
        let rules = (0..<420).map { ["heard": "w\($0)", "written": "W\($0)"] }
        try JSONEncoder().encode(rules).write(to: a.words.url)
        try #require(a.wordList.count == 420)
        await server.clearLog()
        let report = try await a.sync()
        #expect(report.unsent.isEmpty)
        #expect(await server.requests.map(\.count) == [1, 350, 72])
        await server.set(pageSize: 90)
        try await syncAll(b, a)
        #expect(b.wordList.count == 420)
        #expect(b.wordList == a.wordList)
    }

    @Test func aRandomRunEndsWithEveryMacTheSame() async throws {
        var random = Random(state: 28)
        let macs = [try mac("a"), try mac("b"), try mac("c")]
        var deletes = 0, rejoins = 0
        func sync(_ mac: Mac) async throws {
            do { try await mac.sync() } catch CloudError.deletedElsewhere {
                try await mac.rejoin()
                rejoins += 1
            }
        }
        for _ in 0..<300 {
            let mac = macs.randomElement(using: &random)!
            let key = "k\(Int.random(in: 0..<6, using: &random))", text = "v\(Int.random(in: 0..<1000, using: &random))"
            switch Int.random(in: 0..<16, using: &random) {
            case 0, 1: try mac.word(key, text)
            case 2: try mac.words.remove(heard: key)
            case 3, 4: try mac.phrase(key, text)
            case 5: try mac.removePhrase(key)
            case 6: try await mac.runner.notice()
            case 7: await server.fail(.save, .lostReply, after: Int.random(in: 0..<2, using: &random))
            case 8: await server.fail(.changes, .error(.offline), after: Int.random(in: 0..<3, using: &random))
            case 9: await server.fail(.save, .error(.conflict))
            case 10: await server.expireTokens()
            case 11: await server.set(pageSize: Int.random(in: 1..<8, using: &random), itemLimit: Int.random(in: 2..<8, using: &random))
            case 12:
                if Int.random(in: 0..<6, using: &random) == 0 { await server.resetEncryption() }
            case 13:
                if Int.random(in: 0..<4, using: &random) == 0 {
                    try await mac.transport.deleteAll()
                    try await mac.runner.reset()
                    deletes += 1
                }
            default:
                // An offline fetch fails the run, and so do two refused saves of the names item in a row, which only two faults
                // queued together do. Anything else is a bug.
                do { try await sync(mac) } catch CloudError.offline {} catch CloudError.conflict {}
            }
        }
        await server.clearFaults()
        await server.set()
        // One that rejoins late needs a round to do it, one to send and one for the others to read.
        for _ in 0..<4 {
            for mac in macs { try await sync(mac) }
        }
        // The run did get as far as a delete that another Mac found.
        #expect(deletes > 0 && rejoins > 0, "\(deletes) deletes, \(rejoins) rejoins")
        let words = macs[0].wordList, phrases = macs[0].phraseList
        expectSame(macs[0], macs[1], macs[2], words: words, phrases: phrases)
        // A new Mac gets the same, so iCloud holds what they do.
        let new = try mac("d")
        try await new.sync()
        expectSame(new, words: words, phrases: phrases)
    }
}
