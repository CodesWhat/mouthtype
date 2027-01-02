import Foundation
import MouthtypeTestSupport
import Testing
import os
@testable import MouthtypeCore

private struct Device {
    let folder = TestScratch.folder("cloud")
    let store: FakeCloudStore
    let transport: CloudTransport

    init(_ server: FakeCloudServer, account: String = "me") {
        store = server.store(account)
        transport = CloudTransport(store: store, folder: folder)
    }

    var stateURL: URL { folder.appendingPathComponent(CloudTransport.stateFileName) }
    var state: String? { try? String(contentsOf: stateURL, encoding: .utf8) }
}

private func record(_ text: String?, at: Int64 = 1_000, by mac: String = "a", _ counter: Int64 = 1) -> SyncRecord {
    let version = SyncVersion([mac: counter])
    return SyncRecord(text.map { SyncValue(Data($0.utf8)) }, editedAt: at, edit: version, version: version)
}

private func new(_ id: SyncID, _ record: SyncRecord) -> SyncSend { SyncSend(id: id, record: record, expected: nil) }

private func phrase(_ key: String) -> SyncID { SyncID(.phrase, key) }

private func many(_ count: Int, kind: SyncKind = .phrase, prefix: String = "k", bytes: Int = 1) -> [SyncSend] {
    (0..<count).map { new(SyncID(kind, prefix + String(format: "%04d", $0)), record(String(repeating: "v", count: bytes))) }
}

/// Holds whoever arrives until it's opened.
private actor Gate {
    private var held: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    private(set) var arrivals = 0

    func pass() async {
        arrivals += 1
        if isOpen { return }
        await withCheckedContinuation { held.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in held { waiter.resume() }
        held = []
    }
}

private func wait(until condition: () async -> Bool) async throws {
    let clock = ContinuousClock()
    let end = clock.now + .seconds(20)
    while !(await condition()), clock.now < end { try await Task.sleep(for: .milliseconds(2)) }
    #expect(await condition())
}

@Suite struct CloudTransportTests {
    private let server = FakeCloudServer()

    @Test func theFirstFetchMakesTheZoneAndTheNameKey() async throws {
        let a = Device(server)
        #expect(try await a.transport.fetch().isEmpty)
        #expect(await server.count(.makeZone) == 1)
        #expect(await Set(server.items().keys) == [CloudTransport.namesItem])
        #expect(await server.items()[CloudTransport.namesItem]?.payload.count == 32)
        #expect(a.state?.contains("\"joined\":true") == true)
        #expect(a.state?.contains("\"me\"") == false)
        #expect(try await a.transport.fetch().isEmpty)
        #expect(await server.count(.makeZone) == 1)
    }

    @Test func whatOneSendsAnotherReadsExactly() async throws {
        let a = Device(server), b = Device(server)
        _ = try await a.transport.fetch()
        let records: [SyncID: SyncRecord] = [
            phrase("oldest"): record("x", at: SyncRecord.distantPast), phrase("newest"): record("y", at: Int64.max),
            phrase("gone"): record(nil, at: 5), phrase("empty"): record(""),
            SyncID(SyncKind(rawValue: "later"), "kind"): SyncRecord(
                SyncValue(Data([0, 255])), editedAt: -1, edit: SyncVersion(["a": Int64.max]), version: SyncVersion(["a": Int64.max, "b": 2])),
        ]
        #expect(try await a.transport.send(records.map { new($0.key, $0.value) }) == Set(records.keys))
        #expect(try await b.transport.fetch() == records)
    }

    @Test func namesAndTheOpenFieldSayNothingAboutTheRecord() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        let ids = [
            SyncID(.appRule, "com.apple.mail"), SyncID(.siteRule, "example.com"), SyncID(.spelling, "mouth type"),
            SyncID(.contextMember, "removed:work:key:com.apple.mail"),
        ]
        _ = try await a.transport.send(ids.map { new($0, record("secret words")) })
        let items = await server.offered
        #expect(items.filter { $0.name != CloudTransport.namesItem }.count == 4)
        for item in items where item.name != CloudTransport.namesItem {
            #expect(item.name.count == 64 && item.name.allSatisfy(\.isHexDigit))
            #expect(item.format == CloudTransport.format)
            for id in ids {
                for text in [id.kind.rawValue, id.key, "mail", "example", "mouth", "secret"] { #expect(!item.name.contains(text)) }
            }
        }
        // A plain hash of the ID could be checked against a list of apps or words.
        let key = try #require(await server.items()[CloudTransport.namesItem]?.payload)
        for id in ids {
            #expect(await server.items()[CloudTransport.name(id, key: key)] != nil)
            #expect(CloudTransport.name(id, key: key) != CloudTransport.name(id, key: Data(repeating: 0, count: 32)))
        }
        #expect(CloudTransport.name(SyncID(.phrase, "ab"), key: key) != CloudTransport.name(SyncID(SyncKind(rawValue: "phrasea"), "b"), key: key))
    }

    @Test func equalIDsHaveOneName() async throws {
        let key = Data(repeating: 7, count: 32)
        #expect(phrase("caf\u{E9}") == phrase("cafe\u{301}"))
        #expect(CloudTransport.name(phrase("caf\u{E9}"), key: key) == CloudTransport.name(phrase("cafe\u{301}"), key: key))
    }

    @Test func theNameKeyIsDifferentForEveryZone() async throws {
        let a = Device(server, account: "one"), b = Device(server, account: "two")
        _ = try await a.transport.fetch()
        _ = try await b.transport.fetch()
        let one = await server.items("one")[CloudTransport.namesItem]?.payload
        #expect(await server.items("two")[CloudTransport.namesItem]?.payload != one)
    }

    @Test func theMacThatLosesTheRaceForTheNameKeyReadsTheWinners() async throws {
        let a = Device(server), b = Device(server)
        _ = try await a.store.makeZone()
        let gate = Gate()
        await server.onCall { if $0 == .save { await gate.pass() } }
        let first = Task { try await a.transport.fetch() }
        let second = Task { try await b.transport.fetch() }
        try await wait { await gate.arrivals == 2 }
        await gate.open()
        _ = try await (first.value, second.value)
        await server.onCall(nil)
        #expect(await server.items().count == 1)
        _ = try await a.transport.send([new(phrase("p"), record("v"))])
        #expect(try await b.transport.fetch().keys.map(\.key) == ["p"])
    }

    @Test func pagesAllComeInBeforeAnyCount() async throws {
        let a = Device(server), b = Device(server)
        _ = try await a.transport.fetch()
        _ = try await b.transport.fetch()
        _ = try await b.transport.send(many(7))
        await server.set(pageSize: 2)
        await server.clearLog()
        await server.fail(.changes, .error(.offline), after: 2)
        await #expect(throws: CloudError.offline) { try await a.transport.fetch() }
        let start = await server.readTokens.first
        // Nothing from the first two pages is cached, so a record A hasn't read still counts as one iCloud doesn't have.
        let saves = await server.count(.save)
        _ = try await a.transport.send([new(phrase("k0000"), record("mine", by: "b"))])
        #expect(await server.count(.save) == saves + 1)
        await server.clearLog()
        #expect(try await a.transport.fetch().count == 7)
        #expect(await server.readTokens.first == start)
        #expect(await server.count(.changes) == 4)
    }

    @Test func laterFetchesReadOnlyWhatChanged() async throws {
        let a = Device(server), b = Device(server)
        _ = try await a.transport.fetch()
        _ = try await b.transport.fetch()
        _ = try await a.transport.send(many(3))
        #expect(try await b.transport.fetch().count == 3)
        await server.clearLog()
        #expect(try await b.transport.fetch().count == 3)
        let tokens = await server.readTokens
        #expect(tokens.count == 1 && tokens.first != Data?.none)
    }

    @Test func aRecordGoesOnlyWhileItIsWhatWasExpected() async throws {
        let a = Device(server), b = Device(server)
        _ = try await a.transport.fetch()
        let id = phrase("p"), first = record("first"), second = record("second", by: "b", 2)
        #expect(try await a.transport.send([new(id, first)]) == [id])
        _ = try await b.transport.fetch()
        #expect(try await b.transport.send([SyncSend(id: id, record: second, expected: first)]) == [id])
        _ = try await a.transport.fetch()
        await server.clearLog()
        // A's cache has B's record and its tag now, so only the check holds back a plan made from the first one.
        let stale = SyncSend(id: id, record: record("stale", by: "a", 3), expected: first)
        #expect(try await a.transport.send([stale]).isEmpty)
        #expect(try await a.transport.send([new(id, record("new"))]).isEmpty)
        #expect(await server.count(.save) == 0)
        #expect(try await a.transport.send([SyncSend(id: id, record: record("third"), expected: second), new(phrase("q"), first)]).count == 2)
    }

    @Test func aRecordThatMovedSinceTheFetchIsRefusedByItsTag() async throws {
        let a = Device(server), b = Device(server)
        _ = try await a.transport.fetch()
        let id = phrase("p"), first = record("first")
        _ = try await a.transport.send([new(id, first)])
        _ = try await b.transport.fetch()
        _ = try await b.transport.send([SyncSend(id: id, record: record("b", by: "b"), expected: first)])
        #expect(try await a.transport.send([SyncSend(id: id, record: record("a"), expected: first)]).isEmpty)
        #expect(try await a.transport.fetch()[id] == record("b", by: "b"))
        // The record alone is saved again, so only its own tag can refuse it.
        let key = try #require(await server.items()[CloudTransport.namesItem]?.payload)
        await server.put(try #require(await server.items()[CloudTransport.name(id, key: key)]))
        #expect(try await a.transport.send([SyncSend(id: id, record: record("c"), expected: record("b", by: "b"))]).isEmpty)
    }

    @Test func twoMacsThatReadTheSameTakeTurnsToSave() async throws {
        let a = Device(server), b = Device(server)
        _ = try await a.transport.fetch()
        _ = try await b.transport.fetch()
        #expect(try await a.transport.send([new(phrase("p"), record("a"))]) == [phrase("p")])
        #expect(try await b.transport.send([new(phrase("q"), record("b"))]).isEmpty)
        #expect(await server.items().count == 2)
        _ = try await b.transport.fetch()
        #expect(try await b.transport.send([new(phrase("q"), record("b"))]) == [phrase("q")])
    }

    @Test func nothingGoesIntoAZoneMadeAgainSinceTheRead() async throws {
        let a = Device(server), b = Device(server)
        _ = try await a.transport.fetch()
        _ = try await b.transport.fetch()
        try await b.transport.deleteAll()
        _ = try await b.transport.fetch()
        // A new record has no tag of its own to be refused by, and its name is from the old key.
        #expect(try await a.transport.send([new(phrase("p"), record("a"))]).isEmpty)
        #expect(await server.items().keys.map { $0 } == [CloudTransport.namesItem])
        #expect(try await Device(server).transport.fetch().isEmpty)
    }

    @Test func nothingIsSentBeforeAFetch() async throws {
        let a = Device(server), b = Device(server)
        _ = try await a.transport.fetch()
        await server.clearLog()
        #expect(try await b.transport.send([new(phrase("p"), record("v"))]).isEmpty)
        #expect(await server.log.isEmpty)
    }

    @Test func aRecordTooBigIsLeftOutAndTheRestGo() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        let big = new(phrase("big"), record(String(repeating: "x", count: 700_000)))
        #expect(try await a.transport.send([big, new(phrase("small"), record("v"))]) == [phrase("small")])
        #expect(await server.offered.allSatisfy { $0.payload.count <= CloudTransport.payloadLimit })
    }

    @Test func requestsKeepToTheCountAndTheSize() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        await server.clearLog()
        #expect(try await a.transport.send(many(351)).count == 351)
        var requests = await server.requests
        #expect(requests.map(\.count) == [350, 3])
        #expect(requests.allSatisfy { $0.first == CloudTransport.namesItem })
        await server.clearLog()
        #expect(try await a.transport.send(many(4, prefix: "big", bytes: 400_000)).count == 4)
        requests = await server.requests
        #expect(requests.map(\.count) == [3, 3])
    }

    @Test func contextMembersStayTogetherWhenARequestIsSplit() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        await server.clearLog()
        let rules = many(300, kind: .appRule, prefix: "a"), members = many(100, kind: .contextMember, prefix: "app:")
        #expect(try await a.transport.send(members + rules).count == 400)
        #expect(await server.requests.map(\.count) == [301, 101])
    }

    @Test func removedMarksGoAfterEveryMember() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        await server.clearLog()
        let marks = many(10, kind: .contextMember, prefix: "removed:work:")
        let sites = many(360, kind: .contextMember, prefix: "site:")
        _ = try await a.transport.send(marks + sites)
        let key = try #require(await server.items()[CloudTransport.namesItem]?.payload)
        let requests = await server.requests
        #expect(requests.allSatisfy { $0.first == CloudTransport.namesItem })
        let order = requests.flatMap { $0.dropFirst() }
        #expect(order == (sites + marks).map { CloudTransport.name($0.id, key: key) })
    }

    @Test func aRequestTooBigForTheServerIsHalved() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        await server.set(itemLimit: 3)
        await server.clearLog()
        #expect(try await a.transport.send(many(10)).count == 10)
        #expect(await server.requests.count { $0.count <= 3 && $0.first == CloudTransport.namesItem } >= 5)
        #expect(try await a.transport.fetch().count == 10)
        await server.set(itemLimit: 0)
        #expect(try await a.transport.send(many(4, prefix: "z")).isEmpty)
    }

    @Test func aRecordICloudRefusesAsTooLargeDoesNotStopTheRest() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        await server.set(byteLimit: 100_000)
        let big = new(phrase("m"), record(String(repeating: "x", count: 200_000)))
        #expect(try await a.transport.send([new(phrase("a"), record("v")), big, new(phrase("z"), record("v"))]) == [phrase("a"), phrase("z")])
        #expect(try await a.transport.fetch().keys.map(\.key).sorted() == ["a", "z"])
        #expect(try await a.transport.send([big, new(phrase("next"), record("v"))]) == [phrase("next")])
    }

    @Test func aCancelStopsBeforeTheNextRequest() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        await server.clearLog()
        let gate = Gate()
        await server.onCall { if $0 == .save { await gate.pass() } }
        let send = Task { try await a.transport.send(many(800)) }
        try await wait { await gate.arrivals == 1 }
        send.cancel()
        await gate.open()
        #expect(try await send.value == Set(many(349).map(\.id)))
        #expect(await server.count(.save) == 1)
    }

    @Test func aCancelWithNothingTakenIsThrown() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        await server.set(itemLimit: 1)
        await server.clearLog()
        let gate = Gate()
        await server.onCall { if $0 == .save { await gate.pass() } }
        // The first request is too large, so it's halved and the cancel is seen before either half.
        let send = Task { try await a.transport.send(many(4)) }
        try await wait { await gate.arrivals == 1 }
        send.cancel()
        await gate.open()
        await #expect(throws: CancellationError.self) { try await send.value }
        #expect(await server.count(.save) == 1)
    }

    @Test func everyRequestOfASendCarriesTheNamesItem() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        await server.clearLog()
        #expect(try await a.transport.send(many(800)).count == 800)
        #expect(await server.requests.map(\.count) == [350, 350, 103])
        // And the next send without a read in between.
        #expect(try await a.transport.send(many(1, prefix: "z")).count == 1)
        #expect(try await a.transport.fetch().count == 801)
    }

    @Test(arguments: [CloudError.conflict, .full, .offline])
    func aFailedRequestStopsTheRestAndKeepsWhatWasTaken(error: CloudError) async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        await server.clearLog()
        await server.fail(.save, .error(error), after: 1)
        let taken = try await a.transport.send(many(800))
        #expect(taken == Set(many(349).map(\.id)))
        #expect(await server.count(.save) == 2)
    }

    @Test func aFailureWithNothingTakenIsThrownButAConflictIsNot() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        await server.fail(.save, .error(.full))
        await #expect(throws: CloudError.full) { try await a.transport.send(many(1)) }
        await server.fail(.save, .error(.conflict))
        #expect(try await a.transport.send(many(1)).isEmpty)
    }

    @Test func aLostReplyLeavesTheCacheForTheNextReadToCorrect() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        await server.fail(.save, .lostReply)
        await #expect(throws: CloudError.offline) { try await a.transport.send([new(phrase("p"), record("v"))]) }
        #expect(try await a.transport.fetch() == [phrase("p"): record("v")])
        #expect(try await a.transport.send([SyncSend(id: phrase("p"), record: record("w"), expected: record("v"))]) == [phrase("p")])
    }

    @Test func anotherAccountIsNeverReadOrWritten() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        let state = a.state
        a.store.signIn("other")
        await server.clearLog()
        await #expect(throws: CloudError.accountChanged) { try await a.transport.send([new(phrase("p"), record("v"))]) }
        await #expect(throws: CloudError.accountChanged) { try await a.transport.fetch() }
        // The fetch dropped what was read, so there's nothing left to send over.
        #expect(try await a.transport.send([new(phrase("p"), record("v"))]).isEmpty)
        await #expect(throws: CloudError.accountChanged) { try await a.transport.deleteAll() }
        #expect(await server.log.allSatisfy { $0 == .account })
        #expect(a.state == state)
        // A relaunch knows too.
        let relaunched = CloudTransport(store: a.store, folder: a.folder)
        await #expect(throws: CloudError.accountChanged) { try await relaunched.fetch() }
        try await relaunched.forget()
        #expect(try await relaunched.fetch().isEmpty)
        #expect(await server.hasZone("other"))
    }

    @Test func anAccountSwitchedPartWayThroughAReadKeepsNothing() async throws {
        let a = Device(server), b = Device(server, account: "other")
        _ = try await a.transport.fetch()
        _ = try await b.transport.fetch()
        _ = try await b.transport.send(many(2))
        let store = a.store
        await server.onCall { if $0 == .changes { store.signIn("other") } }
        await #expect(throws: CloudError.accountChanged) { try await a.transport.fetch() }
        await server.onCall(nil)
        a.store.signIn("me")
        #expect(try await a.transport.fetch().isEmpty)
    }

    @Test func aZoneThatHasGoneIsNotMadeAgain() async throws {
        let a = Device(server), b = Device(server)
        _ = try await a.transport.fetch()
        _ = try await b.transport.fetch()
        try await a.transport.deleteAll()
        await server.clearLog()
        await #expect(throws: CloudError.deletedElsewhere) { try await b.transport.fetch() }
        #expect(try await b.transport.send([new(phrase("p"), record("v"))]).isEmpty)
        #expect(await server.count(.save) == 0)
        let relaunched = CloudTransport(store: b.store, folder: b.folder)
        await #expect(throws: CloudError.deletedElsewhere) { try await relaunched.fetch() }
        #expect(await server.count(.makeZone) == 0)
        #expect(await !server.hasZone())
    }

    @Test func dataDeletedInSettingsIsNotBroughtBack() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        await server.deleteFromSettings()
        await server.clearLog()
        await #expect(throws: CloudError.deletedElsewhere) { try await a.transport.fetch() }
        #expect(await server.count(.makeZone) == 0)
        // Turning sync off and on again.
        try await a.transport.forget()
        #expect(try await a.transport.fetch().isEmpty)
        #expect(try await a.transport.send([new(phrase("p"), record("v"))]) == [phrase("p")])
    }

    @Test func aMacThatHasNotJoinedStartsAfreshAfterADeleteInSettings() async throws {
        await server.deleteFromSettings()
        let a = Device(server)
        #expect(try await a.transport.fetch().isEmpty)
        #expect(await server.hasZone())
        #expect(await server.count(.makeZone) == 1)
    }

    @Test(arguments: [false, true])
    func dataDeletedAndStartedAgainIsNotJoined(relaunching: Bool) async throws {
        let a = Device(server), b = Device(server)
        _ = try await a.transport.fetch()
        _ = try await a.transport.send([new(phrase("old"), record("v"))])
        _ = try await b.transport.fetch()
        try await a.transport.deleteAll()
        _ = try await a.transport.fetch()
        _ = try await a.transport.send([new(phrase("new"), record("v"))])
        let items = await server.items(), state = b.state
        let transport = relaunching ? CloudTransport(store: b.store, folder: b.folder) : b.transport
        await server.clearLog()
        for _ in 0..<2 {
            await #expect(throws: CloudError.deletedElsewhere) { try await transport.fetch() }
            #expect(try await transport.send([new(phrase("old"), record("v"))]).isEmpty)
        }
        #expect(await server.count(.save) == 0)
        #expect(await server.items() == items)
        #expect(b.state == state)
    }

    /// Its token may still be taken by the new zone, so the key is checked before what's cached is.
    @Test func anotherKeyInALaterReadCountsAsDeleted() async throws {
        let a = Device(server), b = Device(server)
        _ = try await a.transport.fetch()
        _ = try await a.transport.send(many(2))
        _ = try await b.transport.fetch()
        await server.put(CloudItem(name: CloudTransport.namesItem, format: 1, payload: Data(repeating: 1, count: 32)))
        await #expect(throws: CloudError.deletedElsewhere) { try await b.transport.fetch() }
        // One that never joined finds records that don't go by the key.
        await #expect(throws: CloudError.unreadable) { try await Device(server).transport.fetch() }
    }

    /// A Mac part way through a reset may still fill an empty zone, so it can lose that race.
    @Test func aRaceForTheNamesItemLostToAnotherKeyCountsAsDeleted() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        await server.resetEncryption()
        await server.fail(.save, .error(.offline))
        await #expect(throws: CloudError.offline) { try await a.transport.fetch() }
        let server = server
        let winner = CloudItem(name: CloudTransport.namesItem, format: 1, payload: Data(repeating: 1, count: 32))
        await server.onCall { if $0 == .save { await server.put(winner) } }
        await server.clearLog()
        await #expect(throws: CloudError.deletedElsewhere) { try await a.transport.fetch() }
        // The save was tried and refused, and the winner's key came from the read after it.
        #expect(await server.count(.save) == 1)
        #expect(await server.requests == [[CloudTransport.namesItem]])
        #expect(await server.log.drop { $0 != .save }.contains(.changes))
        #expect(await server.items()[CloudTransport.namesItem]?.payload == winner.payload)
    }

    @Test(arguments: [FakeCloudServer.Call.deleteZone, .makeZone, .save])
    func aDeleteInSettingsStopsAMacPartWayThroughAReset(stoppedAt: FakeCloudServer.Call) async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        await server.resetEncryption()
        await server.fail(stoppedAt, .error(.offline))
        await #expect(throws: CloudError.offline) { try await a.transport.fetch() }
        #expect(a.state?.contains("\"joined\":false") == true)
        await server.deleteFromSettings()
        try await expectStopped(a, a.transport)
    }

    @Test func aDeleteInSettingsDuringAResetStopsIt() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        await server.resetEncryption()
        let server = server
        // Between the read that finds the reset and the delete that answers it.
        await server.onCall { if $0 == .deleteZone { await server.deleteFromSettings() } }
        await server.clearLog()
        await #expect(throws: CloudError.deletedElsewhere) { try await a.transport.fetch() }
        #expect(await server.count(.deleteZone) == 1)
        #expect(await server.count(.makeZone) == 0)
        await server.onCall(nil)
        await #expect(throws: CloudError.zoneDeletedByUser) { try await a.store.deleteZone(of: "me") }
        try await expectStopped(a, a.transport)
    }

    /// Stopped, after a relaunch too, until sync is turned off and on.
    private func expectStopped(_ a: Device, _ transport: CloudTransport) async throws {
        await server.clearLog()
        for transport in [transport, CloudTransport(store: a.store, folder: a.folder)] {
            await #expect(throws: CloudError.deletedElsewhere) { try await transport.fetch() }
            #expect(try await transport.send(many(1)).isEmpty)
        }
        #expect(await server.count(.makeZone) == 0)
        #expect(await server.count(.save) == 0)
        #expect(await !server.hasZone())
        #expect(a.state?.contains("\"joined\":true") == true)
        #expect(a.state?.contains("\"key\"") == true)
        try await transport.forget()
        #expect(try await transport.fetch().isEmpty)
        #expect(try await transport.send(many(1)).count == 1)
    }

    @Test func aResetByAMacWithNoKeyCarriesOnOverADeleteInSettings() async throws {
        let a = Device(server), b = Device(server)
        _ = try await a.transport.fetch()
        await server.resetEncryption()
        let server = server
        await server.onCall { if $0 == .deleteZone { await server.deleteFromSettings() } }
        #expect(try await b.transport.fetch().isEmpty)
        #expect(await server.hasZone())
    }

    @Test func deleteAllAfterADeleteInSettingsIsNoError() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        await server.deleteFromSettings()
        try await a.transport.deleteAll()
        #expect(a.state == nil)
    }

    /// Without a cap this would go on for as long as the other Mac does.
    @Test(.timeLimit(.minutes(1)))
    func aZoneReplacedAfterEveryNamesSaveEndsTheFetch() async throws {
        let a = Device(server)
        let server = server
        await server.onCall { if $0 == .changes { await server.replaceZone() } }
        await #expect(throws: CloudError.conflict) { try await a.transport.fetch() }
        #expect(await server.count(.save) == 1)
    }

    enum Since: CaseIterable { case sameToken, expiredToken, relaunch }

    @Test(arguments: Since.allCases)
    func aJoinedMacNeverFillsAnEmptyZone(since: Since) async throws {
        let a = Device(server), b = Device(server)
        _ = try await a.transport.fetch()
        _ = try await a.transport.send(many(1))
        _ = try await a.transport.fetch()
        if since == .sameToken {
            // The token still works, so the empty zone is found in a later read.
            for name in await server.items().keys { await server.remove(name) }
        } else {
            _ = try await b.transport.fetch()
            try await b.transport.deleteAll()
            await server.fail(.save, .error(.offline))
            await #expect(throws: CloudError.offline) { try await b.transport.fetch() }
        }
        let transport = since == .relaunch ? CloudTransport(store: a.store, folder: a.folder) : a.transport
        let state = a.state
        await server.clearLog()
        for _ in 0..<2 {
            await #expect(throws: CloudError.deletedElsewhere) { try await transport.fetch() }
            #expect(try await transport.send(many(1)).isEmpty)
        }
        #expect(await server.count(.save) == 0)
        #expect(await server.items().isEmpty)
        #expect(a.state == state)
        guard since != .sameToken else { return }
        // The one that started again finishes, under another key.
        _ = try await b.transport.fetch()
        await #expect(throws: CloudError.deletedElsewhere) { try await transport.fetch() }
    }

    @Test func aMacStoppedPartWayThroughItsFirstReadStartsOver() async throws {
        let a = Device(server), b = Device(server)
        _ = try await a.transport.fetch()
        await server.fail(.changes, .error(.offline), after: 1)
        await server.set(pageSize: 1)
        _ = try await a.transport.send(many(2))
        await #expect(throws: CloudError.offline) { try await b.transport.fetch() }
        #expect(b.state == nil)
        #expect(try await b.transport.fetch().count == 2)
        #expect(b.state?.contains("\"key\"") == true)
    }

    @Test func aZoneThatGoesAsSoonAsItsMadeIsNotMadeTwice() async throws {
        let a = Device(server)
        await server.fail(.changes, .error(.zoneMissing))
        await server.fail(.changes, .error(.zoneMissing))
        await #expect(throws: CloudError.zoneMissing) { try await a.transport.fetch() }
        #expect(await server.count(.makeZone) == 1)
        #expect(a.state == nil)
    }

    /// Stopped after makeZone, or after a names save it never heard about.
    @Test(arguments: [FakeCloudServer.Call.changes, .save])
    func aFirstMacStoppedBeforeItReadTheKeyCarriesOn(call: FakeCloudServer.Call) async throws {
        let a = Device(server)
        await server.fail(call, call == .save ? .lostReply : .error(.offline), after: call == .changes ? 1 : 0)
        await #expect(throws: CloudError.offline) { try await a.transport.fetch() }
        #expect(await server.hasZone())
        #expect(a.state == nil)
        let relaunched = CloudTransport(store: a.store, folder: a.folder)
        #expect(try await relaunched.fetch().isEmpty)
        #expect(a.state?.contains("\"joined\":true") == true)
        #expect(a.state?.contains("\"key\"") == true)
        #expect(try await relaunched.send(many(1)).count == 1)
    }

    /// The account is switched as each of these calls arrives, which still goes to the account it started on.
    @Test(arguments: [FakeCloudServer.Call.account, .changes], [false, true])
    func aSwitchEarlyInAFetchSavesAndMakesNothing(during call: FakeCloudServer.Call, joined: Bool) async throws {
        let a = Device(server), other = Device(server, account: "other")
        if joined { _ = try await a.transport.fetch() }
        let state = a.state
        for otherHasZone in [false, true] {
            if otherHasZone { _ = try await other.transport.fetch() }
            let store = a.store
            await server.onCall { if $0 == call { store.signIn("other") } }
            await server.clearLog()
            await #expect(throws: CloudError.accountChanged) { try await a.transport.fetch() }
            await server.onCall(nil)
            #expect(a.state == state)
            #expect(await server.count(.makeZone) == 0)
            #expect(await server.count(.save) == 0)
            #expect(await server.hasZone("other") == otherHasZone)
            a.store.signIn("me")
        }
        #expect(try await a.transport.fetch().isEmpty)
    }

    /// As the read finds the reset, or as the delete that answers it finds the data already deleted in settings.
    @Test(arguments: [FakeCloudServer.Call.changes, .deleteZone])
    func aSwitchDuringAResetDeletesNothingElsewhere(during call: FakeCloudServer.Call) async throws {
        let a = Device(server), other = Device(server, account: "other")
        _ = try await a.transport.fetch()
        _ = try await other.transport.fetch()
        _ = try await other.transport.send(many(2))
        await server.resetEncryption()
        let state = a.state, items = await server.items("other")
        let server = server, store = a.store
        await server.onCall {
            guard $0 == call else { return }
            if call == .deleteZone { await server.deleteFromSettings() }
            store.signIn("other")
        }
        await #expect(throws: CloudError.accountChanged) { try await a.transport.fetch() }
        #expect(await server.items("other") == items)
        if call == .changes {
            #expect(await server.count(.deleteZone) == 0)
            #expect(a.state == state)
        } else {
            // Saved before the switch as part way through, and left like that.
            #expect(a.state?.contains("\"joined\":false") == true)
        }
    }

    /// After the check and before the delete gets there, for "Delete from iCloud" and for the reset.
    @Test(arguments: [false, true])
    func aSwitchJustBeforeADeleteDeletesNothing(resetting: Bool) async throws {
        let a = Device(server), other = Device(server, account: "other")
        _ = try await a.transport.fetch()
        _ = try await a.transport.send(many(1))
        _ = try await other.transport.fetch()
        _ = try await other.transport.send(many(2))
        if resetting { await server.resetEncryption() }
        let state = a.state, items = await server.items(), otherItems = await server.items("other")
        let store = a.store
        await server.onCall { if $0 == .deleteZone { store.signIn("other") } }
        await server.clearLog()
        await #expect(throws: CloudError.accountChanged) {
            if resetting { _ = try await a.transport.fetch() } else { try await a.transport.deleteAll() }
        }
        #expect(await server.count(.deleteZone) == 1)
        #expect(await server.count(.makeZone) == 0)
        #expect(await server.items() == items)
        #expect(await server.items("other") == otherItems)
        // A reset saves that it's part way through before it deletes.
        #expect(a.state == (resetting ? state?.replacingOccurrences(of: "\"joined\":true", with: "\"joined\":false") : state))
    }

    @Test func aResetThatFindsOtherDataStaysStoppedWhenThatGoesToo() async throws {
        let a = Device(server), b = Device(server)
        _ = try await a.transport.fetch()
        await server.resetEncryption()
        await server.fail(.deleteZone, .error(.offline))
        await #expect(throws: CloudError.offline) { try await a.transport.fetch() }
        #expect(a.state?.contains("\"joined\":false") == true)
        // Another Mac, with no key of this data's, starts new data.
        _ = try await b.transport.fetch()
        await #expect(throws: CloudError.deletedElsewhere) { try await a.transport.fetch() }
        #expect(a.state?.contains("\"joined\":true") == true)
        try await b.transport.deleteAll()
        try await expectStopped(a, a.transport)
    }

    @Test(.timeLimit(.minutes(1))) func aZoneStillMissingAfterAResetMadeItIsLeftForTheNextRun() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        _ = try await a.transport.send(many(3))
        await server.resetEncryption()
        // The first read finds the reset, and the next two find no zone.
        for _ in 1...2 { await server.fail(.changes, .error(.zoneMissing), after: 1) }
        await #expect(throws: CloudError.zoneMissing) { try await a.transport.fetch() }
        #expect(await server.count(.makeZone) == 3)
        #expect(try await a.transport.fetch().isEmpty)
        #expect(try await a.transport.send(many(3)).count == 3)
    }

    @Test func anEncryptionResetStartsAgainWithTheSameKey() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        _ = try await a.transport.send(many(3))
        let key = await server.items()[CloudTransport.namesItem]?.payload
        await server.resetEncryption()
        #expect(try await a.transport.fetch().isEmpty)
        #expect(await server.items().count == 1)
        #expect(await server.items()[CloudTransport.namesItem]?.payload == key)
        #expect(try await a.transport.send(many(3)).count == 3)
    }

    enum ResetStop: CaseIterable { case none, relaunch, delete, make, read, names, lostNames }

    @Test(arguments: ResetStop.allCases)
    func otherMacsCarryOnAfterAResetByOneThatKnowsTheKey(stop: ResetStop) async throws {
        let a = Device(server), b = Device(server)
        _ = try await a.transport.fetch()
        _ = try await a.transport.send(many(2))
        _ = try await b.transport.fetch()
        await server.resetEncryption()
        var transport = a.transport
        if stop == .relaunch { transport = CloudTransport(store: a.store, folder: a.folder) }
        let call: FakeCloudServer.Call? = [.delete: .deleteZone, .make: .makeZone, .read: .changes, .names: .save, .lostNames: .save][stop]
        if let call {
            // The first read is the one that finds the reset.
            await server.fail(call, stop == .lostNames ? .lostReply : .error(.offline), after: stop == .read ? 1 : 0)
            let first = transport
            await #expect(throws: CloudError.offline) { try await first.fetch() }
            transport = CloudTransport(store: a.store, folder: a.folder)
        }
        let key = await server.items()[CloudTransport.namesItem]?.payload
        #expect(try await transport.fetch().isEmpty)
        if stop == .lostNames { #expect(await server.items()[CloudTransport.namesItem]?.payload == key) }
        #expect(try await transport.send(many(2)).count == 2)
        #expect(try await b.transport.fetch().count == 2)
        #expect(try await b.transport.send(many(1, prefix: "z")).count == 1)
        #expect(try await transport.fetch().count == 3)
    }

    @Test func aResetByAMacThatNeverHadTheKeyStartsOtherData() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        let key = await server.items()[CloudTransport.namesItem]?.payload
        await server.resetEncryption()
        #expect(try await Device(server).transport.fetch().isEmpty)
        #expect(await server.items()[CloudTransport.namesItem]?.payload != key)
        await #expect(throws: CloudError.deletedElsewhere) { try await a.transport.fetch() }
    }

    @Test(arguments: [FakeCloudServer.Call.deleteZone, .makeZone])
    func aResetStoppedHalfWayIsFinishedNextTime(call: FakeCloudServer.Call) async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        await server.resetEncryption()
        await server.fail(call, .error(.offline))
        await #expect(throws: CloudError.offline) { try await a.transport.fetch() }
        #expect(try await a.transport.fetch().isEmpty)
        #expect(await server.hasZone())
    }

    @Test func anExpiredTokenReadsEverythingAgainOnce() async throws {
        let a = Device(server), b = Device(server)
        _ = try await a.transport.fetch()
        _ = try await b.transport.fetch()
        _ = try await b.transport.send(many(3))
        #expect(try await a.transport.fetch().count == 3)
        let key = try #require(await server.items()[CloudTransport.namesItem]?.payload)
        await server.remove(CloudTransport.name(phrase("k0001"), key: key))
        await server.expireTokens()
        await server.clearLog()
        #expect(try await a.transport.fetch().keys.map(\.key).sorted() == ["k0000", "k0002"])
        #expect(await server.readTokens.last == Data?.none)
        await server.fail(.changes, .error(.expiredToken))
        await server.fail(.changes, .error(.expiredToken))
        await #expect(throws: CloudError.expiredToken) { try await a.transport.fetch() }
    }

    @Test func aRemovedRecordLeavesTheCache() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        _ = try await a.transport.send(many(2))
        _ = try await a.transport.fetch()
        let key = try #require(await server.items()[CloudTransport.namesItem]?.payload)
        await server.remove(CloudTransport.name(phrase("k0001"), key: key))
        #expect(try await a.transport.fetch().keys.map(\.key) == ["k0000"])
    }

    enum Damage: CaseIterable { case notJSON, noPayload, wrongName, oldFormat, shortKey, keyGone }

    @Test(arguments: Damage.allCases)
    func anItemThatCantBeReadStopsTheFetch(damage: Damage) async throws {
        let a = Device(server), b = Device(server)
        _ = try await a.transport.fetch()
        _ = try await a.transport.send(many(2))
        _ = try await b.transport.fetch()
        let key = try #require(await server.items()[CloudTransport.namesItem]?.payload)
        let good = try #require(await server.items()[CloudTransport.name(phrase("k0000"), key: key)])
        var bad = good
        switch damage {
        case .notJSON: bad.payload = Data("nonsense".utf8)
        case .noPayload: bad.payload = Data()
        case .wrongName: bad.name = String(repeating: "0", count: 64)
        case .oldFormat: bad.format = 0
        case .shortKey: bad = CloudItem(name: CloudTransport.namesItem, format: 1, payload: Data([1]))
        case .keyGone: break
        }
        if damage == .keyGone { await server.remove(CloudTransport.namesItem) } else { await server.put(bad) }
        await #expect(throws: CloudError.unreadable) { try await b.transport.fetch() }
        // A Mac reading it all for the first time sees the same.
        await #expect(throws: CloudError.unreadable) { try await Device(server).transport.fetch() }
        // Nothing was taken from the failed read.
        await server.clearLog()
        await #expect(throws: CloudError.unreadable) { try await b.transport.fetch() }
        #expect(await server.readTokens.first != Data?.none)
    }

    @Test func aNewerFormatStopsTheFetch() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        await server.put(CloudItem(name: "something", format: 2, payload: Data()))
        await #expect(throws: CloudError.newerFormat) { try await a.transport.fetch() }
        await #expect(throws: CloudError.newerFormat) { try await Device(server).transport.fetch() }
    }

    @Test func aStateFileThatCantBeReadStopsSyncAndIsNotReplaced() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        try Data("nonsense".utf8).write(to: a.stateURL)
        await server.clearLog()
        let relaunched = CloudTransport(store: a.store, folder: a.folder)
        await #expect(throws: CloudError.unreadable) { try await relaunched.fetch() }
        #expect(await server.count(.changes) == 0)
        #expect(a.state == "nonsense")
        // Which account it was can't be told, so nothing is deleted.
        await #expect(throws: CloudError.unreadable) { try await relaunched.deleteAll() }
        #expect(await server.count(.deleteZone) == 0)
        #expect(await server.hasZone())
        #expect(a.state == "nonsense")
        try await relaunched.forget()
        #expect(a.state == nil)
        try await relaunched.deleteAll()
        #expect(await !server.hasZone())
    }

    @Test func theStateFileIsReplacedAndNeverWrittenInPlace() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        // A second name for the file as it is now keeps its number, which a replacement doesn't.
        let kept = a.folder.appendingPathComponent("kept")
        try FileManager.default.linkItem(at: a.stateURL, to: kept)
        func number(_ url: URL) throws -> Int { try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int) }
        await server.resetEncryption()
        _ = try await a.transport.fetch()
        #expect(try number(a.stateURL) != number(kept))
    }

    @Test func deleteAllDeletesTheZoneAndForgets() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        _ = try await a.transport.send(many(2))
        try await a.transport.deleteAll()
        #expect(await !server.hasZone())
        #expect(a.state == nil)
        #expect(try await a.transport.send(many(2, prefix: "z")).isEmpty)
        // A missing zone counts as deleted.
        try await a.transport.deleteAll()
        #expect(try await a.transport.fetch().isEmpty)
        #expect(await server.hasZone())
    }

    @Test func aDeleteThatFailsForgetsNothing() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        await server.fail(.deleteZone, .error(.offline))
        await #expect(throws: CloudError.offline) { try await a.transport.deleteAll() }
        #expect(a.state != nil)
    }

    @Test func aFailedMemoryResetLeavesTheOldZoneIdentityForRetry() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        let stateURL = a.stateURL, server = server
        let state = try #require(a.state)
        await #expect(throws: CloudError.unavailable) {
            try await a.transport.deleteAll {
                #expect(await !server.hasZone())
                #expect(try String(contentsOf: stateURL, encoding: .utf8) == state)
                throw CloudError.unavailable
            }
        }
        #expect(a.state == state)
        #expect(try await a.transport.send(many(1)).isEmpty)
        try await a.transport.deleteAll()
        #expect(a.state == nil)
    }

    @Test func forgetLeavesICloudAlone() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        _ = try await a.transport.send(many(2))
        await server.clearLog()
        try await a.transport.forget()
        #expect(await server.log.isEmpty)
        #expect(a.state == nil)
        #expect(await server.items().count == 3)
        await server.clearLog()
        #expect(try await a.transport.fetch().count == 2)
        #expect(await server.readTokens.first == Data?.none)
    }

    @Test(arguments: [false, true])
    func oneThingHappensAtATime(forgetting: Bool) async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        await server.clearLog()
        let gate = Gate()
        await server.onCall { if $0 == .changes { await gate.pass() } }
        let fetch = Task { try await a.transport.fetch() }
        try await wait { await gate.arrivals == 1 }
        let other = Task { if forgetting { try await a.transport.forget() } else { try await a.transport.deleteAll() } }
        // Long enough for it to get in, if nothing held it back.
        try await Task.sleep(for: .milliseconds(100))
        #expect(await server.count(.deleteZone) == 0)
        #expect(a.state != nil)
        await gate.open()
        _ = try await fetch.value
        try await other.value
        #expect(a.state == nil)
        await server.clearLog()
        #expect(try await a.transport.send(many(1)).isEmpty)
        #expect(await server.log.isEmpty)
    }

    @Test func aCancelledWaiterDoesNotHoldUpTheRest() async throws {
        let a = Device(server)
        _ = try await a.transport.fetch()
        await server.clearLog()
        let gate = Gate()
        await server.onCall { if $0 == .changes { await gate.pass() } }
        let first = Task { try await a.transport.fetch() }
        try await wait { await gate.arrivals == 1 }
        let second = Task { try await a.transport.deleteAll() }
        try await Task.sleep(for: .milliseconds(50))
        let third = Task { try await a.transport.fetch() }
        second.cancel()
        await gate.open()
        _ = try await first.value
        await #expect(throws: CancellationError.self) { try await second.value }
        _ = try await third.value
        #expect(await server.count(.deleteZone) == 0)
        #expect(try await a.transport.fetch().isEmpty)
    }
}
