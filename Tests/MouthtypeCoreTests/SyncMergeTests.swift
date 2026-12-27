import Foundation
import Testing
@testable import MouthtypeCore

private let phraseID = SyncID(.phrase, "k")
private let distantPast = SyncRecord.distantPast

/// One record on one Mac. Times are milliseconds and it's 1000 now, so anything noticed during the run is from then. `t` is
/// another Mac and `me` is this one.
struct SyncRuleCase: Sendable, CustomTestStringConvertible {
    enum Outcome: Sendable, Equatable {
        case nothing
        case write(String?)
        /// A nil value is a delete marker.
        case send(String?, at: Int64)
        /// iCloud's side of a conflict is kept: written here and sent back with a version that takes in both.
        case writeAndSend(String?, at: Int64)
    }

    var rule: String
    var memory: SyncRecord?
    var local: String?
    var cloud: SyncRecord?
    var isFirstSync = false
    var expected: Outcome

    var testDescription: String { rule }

    private static let a = syncRecord("a", at: 100, ["t": 1])
    private static let gone = syncRecord(nil, at: 100, ["t": 1])
    private static func mine(_ text: String?, at: Int64) -> SyncRecord { syncRecord(text, at: at, ["me": 5]) }
    private static func theirs(_ text: String?, at: Int64) -> SyncRecord { syncRecord(text, at: at, ["t": 2]) }

    static let all: [SyncRuleCase] = [
        // Noticing
        .init(rule: "unchanged", memory: a, local: "a", cloud: a, expected: .nothing),
        .init(rule: "a different value is an edit", memory: a, local: "b", cloud: a, expected: .send("b", at: 1000)),
        .init(rule: "a value with no record is an edit", local: "b", expected: .send("b", at: 1000)),
        .init(rule: "a value over a marker is an edit", memory: gone, local: "b", cloud: gone, expected: .send("b", at: 1000)),
        .init(rule: "a missing value is a delete", memory: a, cloud: a, expected: .send(nil, at: 1000)),
        .init(rule: "first sync takes iCloud's live record", local: "b", cloud: theirs("c", at: 200), isFirstSync: true, expected: .write("c")),
        .init(rule: "first sync adds what's only here at the distant past", local: "b", isFirstSync: true, expected: .send("b", at: distantPast)),
        .init(rule: "first sync adds over a marker", local: "b", cloud: theirs(nil, at: 900), isFirstSync: true, expected: .send("b", at: distantPast)),
        .init(rule: "first sync, the same on both", local: "b", cloud: theirs("b", at: 200), isFirstSync: true, expected: .nothing),
        .init(rule: "first sync, only there", cloud: theirs("c", at: 200), isFirstSync: true, expected: .write("c")),
        .init(rule: "first sync, a marker and nothing here", cloud: theirs(nil, at: 900), isFirstSync: true, expected: .nothing),
        // Merging
        .init(rule: "no record in iCloud sends memory's", memory: a, local: "a", expected: .send("a", at: 100)),
        .init(rule: "a marker missing from iCloud is sent again", memory: gone, expected: .send(nil, at: 100)),
        .init(rule: "memory covering iCloud sends it", memory: theirs("a", at: 100), local: "a", cloud: syncRecord("old", at: 900, ["t": 1]), expected: .send("a", at: 100)),
        .init(rule: "equal versions are agreed", memory: a, local: "a", cloud: a, expected: .nothing),
        .init(rule: "iCloud covering memory is written, whatever its time", memory: a, local: "a", cloud: theirs("c", at: 50), expected: .write("c")),
        .init(rule: "a covering marker deletes", memory: a, local: "a", cloud: theirs(nil, at: 50), expected: .write(nil)),
        .init(rule: "a covering version with the same value is just kept", memory: a, local: "a", cloud: theirs("a", at: 600), expected: .nothing),
        .init(rule: "no memory takes iCloud's", cloud: theirs("c", at: 600), expected: .write("c")),
        .init(rule: "a marker for a record never here", cloud: theirs(nil, at: 600), expected: .nothing),
        .init(rule: "concurrent, same value, the later time is here", memory: mine("a", at: 700), local: "a", cloud: theirs("a", at: 600), expected: .send("a", at: 700)),
        .init(rule: "concurrent, same value, the later time is there", memory: mine("a", at: 600), local: "a", cloud: theirs("a", at: 700), expected: .send("a", at: 700)),
        .init(rule: "concurrent markers", memory: mine(nil, at: 600), cloud: theirs(nil, at: 700), expected: .send(nil, at: 700)),
        .init(rule: "an edit here beats a later delete", memory: mine("b", at: 200), local: "b", cloud: theirs(nil, at: 900), expected: .send("b", at: 200)),
        .init(rule: "an edit there beats a later delete", memory: mine(nil, at: 900), cloud: theirs("c", at: 200), expected: .writeAndSend("c", at: 200)),
        .init(
            rule: "a delete here that saw the edit there beats it", memory: syncRecord(nil, at: 100, ["me": 5, "t": 2]),
            cloud: syncRecord("c", at: 900, ["t": 2, "u": 1], edit: ["t": 2]), expected: .send(nil, at: 100)),
        .init(
            rule: "a delete there that saw the edit here beats it", memory: syncRecord("b", at: 900, ["me": 5, "u": 1], edit: ["me": 5]), local: "b",
            cloud: syncRecord(nil, at: 100, ["me": 5, "t": 2]), expected: .writeAndSend(nil, at: 100)),
        .init(
            rule: "an edit there that saw the one here beats it, whatever the clocks say", memory: syncRecord("b", at: 900, ["me": 5, "u": 1], edit: ["me": 5]),
            local: "b", cloud: syncRecord("c", at: 100, ["me": 5, "t": 2], edit: ["t": 2]), expected: .writeAndSend("c", at: 100)),
        .init(rule: "the later edit is here", memory: mine("b", at: 700), local: "b", cloud: theirs("c", at: 600), expected: .send("b", at: 700)),
        .init(rule: "the later edit is there", memory: mine("b", at: 600), local: "b", cloud: theirs("c", at: 700), expected: .writeAndSend("c", at: 700)),
        .init(rule: "a tie goes to the later bytes, here", memory: mine("z", at: 600), local: "z", cloud: theirs("c", at: 600), expected: .send("z", at: 600)),
        .init(rule: "a tie goes to the later bytes, there", memory: mine("c", at: 600), local: "c", cloud: theirs("z", at: 600), expected: .writeAndSend("z", at: 600)),
        .init(rule: "a future time isn't clamped", local: "b", cloud: theirs("c", at: 9_000_000), expected: .writeAndSend("c", at: 9_000_000)),
        .init(rule: "one version with two contents is settled like a conflict", memory: a, local: "a", cloud: syncRecord("z", at: 100, ["t": 1]), expected: .writeAndSend("z", at: 100)),
    ]
}

@Suite struct SyncMergeTests {
    private let id = phraseID
    private let now = syncTime(1)

    @Test(arguments: SyncRuleCase.all)
    func oneRule(_ test: SyncRuleCase) {
        var mac = SimulatedMac("me", records: [.phrase: test.local.map { ["k": syncValue($0)] } ?? [:]])
        mac.memory.entries[id] = test.memory.map { SyncEntry($0, isShared: false) }
        if !test.isFirstSync { mac.memory.joinedKinds = [.phrase] }

        let plan = mac.plan(test.cloud.map { [id: $0] } ?? [:], now: now)
        let after = plan.afterSending(accepted: [id], to: plan.afterWriting(verified: Set(plan.writes.map(\.id))))

        var kept = test.cloud
        switch test.expected {
        case .nothing:
            #expect(plan.writes.isEmpty && plan.sends.isEmpty)
        case .write(let value):
            #expect(plan.writes == [SyncWrite(id: id, value: value.map(syncValue))])
            #expect(plan.sends.isEmpty)
        case .send(let value, let time), .writeAndSend(let value, let time):
            if case .writeAndSend = test.expected { #expect(plan.writes == [SyncWrite(id: id, value: value.map(syncValue))]) } else { #expect(plan.writes.isEmpty) }
            #expect(plan.sends.map(\.id) == [id])
            #expect(plan.sends.first?.expected == test.cloud)
            kept = plan.sends.first?.record
            #expect(kept?.value == value.map(syncValue))
            #expect(kept?.editedAt == time)
            // The new version covers both it replaces.
            for older in [test.memory, test.cloud].compactMap({ $0 }) { #expect(kept?.version.covers(older.version) == true) }
            // One that already covers iCloud's goes up as it is.
            var noticed = mac
            noticed.notice(now: now)
            if let mine = noticed.memory.entries[id]?.record, let cloud = test.cloud, mine.version != cloud.version, mine.version.covers(cloud.version) {
                #expect(kept == mine)
            }
        }
        #expect(after.entries[id]?.record == kept)
        #expect(after.entries[id]?.isShared == (kept == nil ? nil : true))
        #expect(after.joinedKinds == [.phrase])
        #expect(plan.held.isEmpty)
    }

    @Test func versionsCoverEachOtherByCounters() {
        let one = SyncVersion(["a": 1])
        let both = SyncVersion(["a": 2, "b": 1])
        #expect(both.covers(one) && !one.covers(both))
        #expect(one.covers(SyncVersion()) && one.covers(one))
        #expect(!SyncVersion(["b": 5]).covers(one) && !one.covers(SyncVersion(["b": 5])))
    }

    // MARK: Noticing

    private func joined(_ records: [String: SyncValue] = [:]) -> SimulatedMac {
        var mac = SimulatedMac("me", records: [.phrase: records])
        mac.memory.joinedKinds = [.phrase]
        return mac
    }

    @Test func noticingKeepsAnEditsTimeWithoutICloud() {
        var mac = joined()
        mac.type(id, "b", at: 1)
        mac.notice(now: syncTime(2))
        #expect(mac.memory.entries[id]?.record.editedAt == 1000)
        #expect(mac.memory.entries[id]?.isShared == false)
        mac.type(id, "c", at: 3)
        #expect(mac.memory.entries[id]?.record.editedAt == 3000)
        mac.type(id, nil, at: 4)
        #expect(mac.memory.entries[id]?.record.value == nil && mac.memory.entries[id]?.record.editedAt == 4000)
    }

    @Test func aNewEntryWaitsForTheFirstMerge() {
        var mac = SimulatedMac("me", records: [.phrase: ["k": syncValue("b")]])
        mac.notice(now: now)
        #expect(mac.memory.entries.isEmpty && mac.memory.joinedKinds.isEmpty)
    }

    @Test func aCounterIsNeverUsedTwice() {
        var mac = joined()
        mac.type(id, "a", at: 5)
        #expect(mac.memory.entries[id]?.record.version.counters == ["me": 5001])
        mac.type(id, "b", at: 1)
        #expect(mac.memory.entries[id]?.record.version.counters == ["me": 5002])
        // A Mac restored from a backup, with its clock behind, finds its own later counter in iCloud.
        var restored = joined(["new": syncValue("n")])
        let cloud = [id: syncRecord("a", at: 100, ["me": 9000, "t": 3])]
        #expect(restored.plan(cloud, now: now).sends.map(\.record.version.counters) == [["me": 9001]])
        restored.memory.entries[id] = SyncEntry(syncRecord("a", at: 100, ["me": 7000]), isShared: true)
        restored.set(id, syncValue("a"))
        restored.notice(now: now)
        #expect(restored.memory.entries[SyncID(.phrase, "new")]?.record.version.counters == ["me": 7001])
    }

    @Test func unreadableAndUnknownKindsAreLeftAsTheyWere() {
        var mac = joined(["k": syncValue("a")])
        mac.notice(now: now)
        let before = mac.memory
        mac.set(id, nil)
        mac.unreadable = [.phrase]
        mac.notice(now: syncTime(2))
        #expect(mac.memory == before)

        let future = SyncKind(rawValue: "future")
        mac.records = [.spelling: [:]]
        let plan = mac.plan([SyncID(future, "new"): syncRecord("b", at: 2, ["t": 1]), id: syncRecord("z", at: 2, ["t": 9])], now: now)
        #expect(plan.writes.isEmpty && plan.sends.isEmpty && plan.held.isEmpty)
        #expect(plan.afterWriting(verified: []).entries == before.entries)
    }

    // MARK: Failures the first build had

    private func pair(_ text: String = "a") -> (a: SimulatedMac, b: SimulatedMac, cloud: [SyncID: SyncRecord]) {
        var cloud: [SyncID: SyncRecord] = [:]
        var a = SimulatedMac("A", records: [.phrase: ["k": syncValue(text)]])
        var b = SimulatedMac("B")
        simulateSync(&a, cloud: &cloud, now: syncTime(100))
        simulateSync(&b, cloud: &cloud, now: syncTime(101))
        return (a, b, cloud)
    }

    private func expectSettled(_ macs: inout [SimulatedMac], _ cloud: inout [SyncID: SyncRecord], at seconds: Double, holds value: String?) {
        #expect(syncUntilSettled(&macs, cloud: &cloud, at: seconds))
        #expect(cloud[id]?.value == value.map(syncValue))
        for mac in macs { #expect(mac.value(id) == value.map(syncValue), "\(mac.memory.macID)") }
    }

    @Test(arguments: [true, false])
    func aDeleteWithTheClockSetBackToAnOlderVersionsTimeSettles(deleterFirst: Bool) {
        var (a, b, cloud) = pair()
        a.type(id, "b", at: 500)
        simulateSync(&a, cloud: &cloud, now: syncTime(501))
        simulateSync(&b, cloud: &cloud, now: syncTime(502))
        a.type(id, nil, at: 100)
        var macs = deleterFirst ? [a, b] : [b, a]
        expectSettled(&macs, &cloud, at: 600, holds: nil)
    }

    @Test func aMacThatMissedManyVersionsTakesTheDelete() {
        var (a, b, cloud) = pair()
        for round in 0..<40 {
            a.type(id, "v\(round)", at: Double(200 + round))
            simulateSync(&a, cloud: &cloud, now: syncTime(Double(200 + round)))
        }
        a.type(id, nil, at: 300)
        var macs = [a, b]
        expectSettled(&macs, &cloud, at: 400, holds: nil)
    }

    @Test(arguments: [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]])
    func theNewestEditWinsWhenTwoMacsTypedTheSameValue(order: [Int]) {
        var cloud: [SyncID: SyncRecord] = [:]
        var macs = ["A", "B", "C"].map { SimulatedMac($0) }
        #expect(syncUntilSettled(&macs, cloud: &cloud, at: 1))
        macs[0].type(id, "x", at: 100)
        macs[2].type(id, "y", at: 200)
        macs[1].type(id, "x", at: 300)
        var ordered = order.map { macs[$0] }
        expectSettled(&ordered, &cloud, at: 400, holds: "x")
    }

    /// The send lands, this Mac never hears, the other deletes the record, and the retry is cut short at each step. Putting
    /// exactly the old value back between the write and its save is the one case the design accepts.
    @Test(arguments: 0...4, ["a", "another"])
    func addingAgainAfterALostReplyAndADeleteSurvives(steps: Int, text: String) {
        var cloud: [SyncID: SyncRecord] = [:]
        var a = SimulatedMac("A", records: [.phrase: ["k": syncValue("a")]])
        var b = SimulatedMac("B")
        simulateSync(&a, cloud: &cloud, now: syncTime(100), answer: { _ in .replyLost })
        simulateSync(&b, cloud: &cloud, now: syncTime(200))
        b.type(id, nil, at: 300)
        simulateSync(&b, cloud: &cloud, now: syncTime(301))

        simulateSync(&a, cloud: &cloud, now: syncTime(400), stopAfter: steps)
        a.relaunch()
        // The delete hasn't been written yet, so let it arrive first.
        if a.value(id) != nil { simulateSync(&a, cloud: &cloud, now: syncTime(401)) }
        a.type(id, text, at: 500)
        var macs = [a, b]
        expectSettled(&macs, &cloud, at: 600, holds: steps == 2 && text == "a" ? nil : text)
    }

    /// B deletes what it saw. C's delete of the older value, which the edit beat, mustn't bring the edit back over B's.
    @Test func aDeleteStaysWhenItsValueBeatAnOlderDeleteAfterAReset() {
        var cloud: [SyncID: SyncRecord] = [:]
        var macs = [SimulatedMac("A", records: [.phrase: ["k": syncValue("x")]]), SimulatedMac("B"), SimulatedMac("C")]
        #expect(syncUntilSettled(&macs, cloud: &cloud, at: 1))
        macs[0].type(id, "v", at: 100)
        simulateSync(&macs[0], cloud: &cloud, now: syncTime(101))
        simulateSync(&macs[1], cloud: &cloud, now: syncTime(102))
        cloud = [:]
        macs[2].type(id, nil, at: 200)
        simulateSync(&macs[2], cloud: &cloud, now: syncTime(201))
        macs[1].type(id, nil, at: 300)
        simulateSync(&macs[0], cloud: &cloud, now: syncTime(400))
        #expect(cloud[id]?.value == syncValue("v"))
        expectSettled(&macs, &cloud, at: 500, holds: nil)
    }

    /// The same when the value is re-versioned by beating another value.
    @Test func aDeleteStaysWhenItsValueBeatAnotherValueAfterAReset() {
        var cloud: [SyncID: SyncRecord] = [:]
        var macs = [SimulatedMac("A", records: [.phrase: ["k": syncValue("x")]]), SimulatedMac("B"), SimulatedMac("C")]
        #expect(syncUntilSettled(&macs, cloud: &cloud, at: 1))
        macs[2].type(id, "w", at: 80)
        macs[0].type(id, "v", at: 100)
        simulateSync(&macs[0], cloud: &cloud, now: syncTime(101))
        simulateSync(&macs[1], cloud: &cloud, now: syncTime(102))
        cloud = [:]
        simulateSync(&macs[2], cloud: &cloud, now: syncTime(201))
        macs[1].type(id, nil, at: 300)
        simulateSync(&macs[0], cloud: &cloud, now: syncTime(400))
        #expect(cloud[id]?.value == syncValue("v"))
        expectSettled(&macs, &cloud, at: 500, holds: nil)
    }

    /// A newer edit of a value stays when the value was re-versioned meanwhile and the newer edit's clock is behind.
    @Test func anEditStaysWhenWhatItReplacedWasReVersionedAndItsClockIsBehind() {
        var cloud: [SyncID: SyncRecord] = [:]
        var macs = [SimulatedMac("A", records: [.phrase: ["k": syncValue("x")]]), SimulatedMac("B"), SimulatedMac("C")]
        #expect(syncUntilSettled(&macs, cloud: &cloud, at: 1))
        macs[2].type(id, "w", at: 80)
        macs[0].type(id, "v", at: 100)
        simulateSync(&macs[0], cloud: &cloud, now: syncTime(101))
        simulateSync(&macs[1], cloud: &cloud, now: syncTime(102))
        cloud = [:]
        simulateSync(&macs[2], cloud: &cloud, now: syncTime(201))
        macs[1].type(id, "after v", at: 50)
        simulateSync(&macs[0], cloud: &cloud, now: syncTime(400))
        #expect(cloud[id]?.value == syncValue("v"))
        expectSettled(&macs, &cloud, at: 500, holds: "after v")
    }

    /// A delete that loses to an edit it never saw still counts against what it did see.
    @Test func aDeleteThatLostStillCoversWhatItRemoved() {
        var cloud: [SyncID: SyncRecord] = [:]
        var macs = [SimulatedMac("A", records: [.phrase: ["k": syncValue("x")]]), SimulatedMac("B"), SimulatedMac("C")]
        #expect(syncUntilSettled(&macs, cloud: &cloud, at: 1))
        macs[2].type(id, "w", at: 80)
        macs[0].type(id, "v", at: 100)
        simulateSync(&macs[0], cloud: &cloud, now: syncTime(101))
        simulateSync(&macs[1], cloud: &cloud, now: syncTime(102))
        cloud = [:]
        simulateSync(&macs[2], cloud: &cloud, now: syncTime(201))
        // B deletes v, meets C's edit and takes it. A still holds v, which is the newer of the two.
        macs[1].type(id, nil, at: 300)
        simulateSync(&macs[1], cloud: &cloud, now: syncTime(301))
        #expect(macs[1].value(id) == syncValue("w"))
        expectSettled(&macs, &cloud, at: 400, holds: "w")
    }

    @Test(arguments: [true, false], [true, false])
    func aDeleteHoldsWhenICloudLosesARecordWhoseReplyWasLost(otherHasIt: Bool, deleterFirst: Bool) {
        var cloud: [SyncID: SyncRecord] = [:]
        var a = SimulatedMac("A", records: [.phrase: ["k": syncValue("a")]])
        var b = SimulatedMac("B")
        simulateSync(&a, cloud: &cloud, now: syncTime(100), answer: { _ in .replyLost })
        if otherHasIt { simulateSync(&b, cloud: &cloud, now: syncTime(200)) }
        a.type(id, nil, at: 300)
        cloud = [:]
        var macs = deleterFirst ? [a, b] : [b, a]
        expectSettled(&macs, &cloud, at: 400, holds: nil)
    }

    // MARK: Holds

    private func spelling(_ index: Int) -> SyncID { SyncID(.spelling, "s\(index)") }

    /// A Mac and iCloud that agree on `count` spellings and one phrase.
    private func synced(_ count: Int) -> (mac: SimulatedMac, cloud: [SyncID: SyncRecord]) {
        var cloud: [SyncID: SyncRecord] = [id: syncRecord("phrase", at: 100, ["t": 1])]
        for index in 0..<count { cloud[spelling(index)] = syncRecord("v\(index)", at: 100, ["t": Int64(2 + index)]) }
        var mac = SimulatedMac("me", records: [.spelling: [:], .phrase: [:]])
        simulateSync(&mac, cloud: &cloud, now: syncTime(200))
        return (mac, cloud)
    }

    private func remove(_ indices: Range<Int>, from mac: inout SimulatedMac) {
        for index in indices { mac.set(spelling(index), nil) }
    }

    private func held(_ indices: Range<Int>) -> [SyncKind: SyncHold] { [.spelling: .manyDeletes(indices.map(spelling).sorted())] }

    @Test(arguments: [(9, 9, false), (10, 10, true), (10, 20, true), (10, 21, false), (25, 25, true), (39, 40, true)])
    func manyDeletesAreHeld(deleted: Int, of count: Int, isHeld: Bool) {
        var (mac, cloud) = synced(count)
        remove(0..<deleted, from: &mac)
        let plan = simulateSync(&mac, cloud: &cloud, now: syncTime(1000)).plan
        #expect(plan.held == (isHeld ? held(0..<deleted) : [:]))
        #expect(plan.sends.count == (isHeld ? 0 : deleted))
        #expect(syncLive(cloud, .spelling).count == (isHeld ? count : count - deleted))
        #expect(cloud.count == count + 1)
    }

    @Test func aTenthDeleteBeforeApplyingRefusesThePlanAndHoldsTheNext() {
        var (mac, cloud) = synced(20)
        let before = cloud
        remove(0..<9, from: &mac)
        let outcome = simulateSync(&mac, cloud: &cloud, now: syncTime(1000), beforeApplying: { self.remove(9..<10, from: &$0) })
        #expect(outcome.plan.sends.count == 9 && outcome.end == .stale)
        #expect(cloud == before)
        #expect(simulateSync(&mac, cloud: &cloud, now: syncTime(1001)).plan.held == held(0..<10))
        #expect(cloud == before)
    }

    @Test func approvalIsForExactIDs() {
        var (mac, cloud) = synced(20)
        let approved = Set((0..<10).map(spelling))
        remove(0..<20, from: &mac)
        #expect(simulateSync(&mac, cloud: &cloud, now: syncTime(1000), approved: approved).plan.held == held(0..<20))
        #expect(syncLive(cloud, .spelling).count == 20)
        #expect(simulateSync(&mac, cloud: &cloud, now: syncTime(1001), approved: Set((0..<20).map(spelling))).plan.held.isEmpty)
        #expect(syncLive(cloud, .spelling).isEmpty && cloud.count == 21)
    }

    @Test(arguments: [0, 3, 25])
    func anUnreadableKindIsHeldAtAnySizeAndCantBeApproved(count: Int) {
        var (mac, cloud) = synced(count)
        mac.unreadable = [.spelling]
        let before = mac.memory
        let plan = simulateSync(&mac, cloud: &cloud, now: syncTime(1000), approved: Set((0..<count).map(spelling))).plan
        #expect(plan.held == [.spelling: .unreadable])
        #expect(plan.sends.isEmpty && plan.writes.isEmpty)
        #expect(mac.memory == before)
    }

    @Test func aHeldKindWritesAndSendsNothingButKeepsEditTimes() {
        var (mac, cloud) = synced(12)
        remove(0..<11, from: &mac)
        mac.set(spelling(11), syncValue("edited here"))
        cloud[spelling(0)] = syncRecord("edited there", at: 300_000, ["t": 100])
        cloud[id] = syncRecord("phrase edited", at: 300_000, ["t": 101])
        let before = cloud

        let plan = simulateSync(&mac, cloud: &cloud, now: syncTime(400)).plan

        #expect(plan.held == held(0..<11))
        #expect(plan.writes.map(\.id) == [id])
        #expect(plan.sends.isEmpty && cloud == before)
        #expect(mac.memory.entries[spelling(11)]?.record.editedAt == 400_000)
        for index in 0..<11 { #expect(mac.memory.entries[spelling(index)]?.record.value != nil) }

        // Approved, the deletes go and the other Mac's edit of one of them wins.
        simulateSync(&mac, cloud: &cloud, now: syncTime(500), approved: Set((0..<11).map(spelling)))
        #expect(mac.records[.spelling] == ["s0": syncValue("edited there"), "s11": syncValue("edited here")])
        #expect(syncLive(cloud, .spelling) == mac.records[.spelling])
    }

    @Test func oneNewEntryDoesntEndAHoldAtExactlyHalf() {
        var (mac, cloud) = synced(20)
        remove(0..<10, from: &mac)
        #expect(simulateSync(&mac, cloud: &cloud, now: syncTime(1000)).plan.held == held(0..<10))
        mac.set(SyncID(.spelling, "new"), syncValue("added"))
        for round in 1...2 { #expect(simulateSync(&mac, cloud: &cloud, now: syncTime(1000 + Double(round))).plan.held == held(0..<10)) }
        #expect(syncLive(cloud, .spelling).count == 20)
    }

    @Test func enoughRecordsBackEndsTheHoldAndNewOnesDont() {
        var (mac, cloud) = synced(12)
        remove(0..<12, from: &mac)
        for index in 0..<30 { mac.set(SyncID(.spelling, "new\(index)"), syncValue("added")) }
        for index in 0..<2 { mac.set(spelling(index), syncValue("v\(index)")) }
        #expect(simulateSync(&mac, cloud: &cloud, now: syncTime(1000)).plan.held == held(2..<12))
        mac.set(spelling(2), syncValue("v2"))
        // Nine deletes are under the threshold.
        let plan = simulateSync(&mac, cloud: &cloud, now: syncTime(1001)).plan
        #expect(plan.held.isEmpty)
        #expect(plan.sends.count == 39)
    }

    @Test func manyMarkersThatArriveAreApplied() {
        var (mac, cloud) = synced(12)
        for index in 0..<12 { cloud[spelling(index)] = syncRecord(nil, at: 300, ["t": Int64(100 + index)]) }
        #expect(simulateSync(&mac, cloud: &cloud, now: syncTime(1000)).plan.held.isEmpty)
        #expect(mac.records[.spelling] == [:])
    }

    /// Markers already in iCloud aren't deletes waiting, whether or not this Mac heard they got there.
    @Test(arguments: [true, false])
    func deletesICloudHasArentHeldAgain(isStopped: Bool) {
        var (mac, cloud) = synced(12)
        let approved = Set((0..<12).map(spelling))
        remove(0..<12, from: &mac)
        if isStopped {
            simulateSync(&mac, cloud: &cloud, now: syncTime(1000), approved: approved, stopAfter: 14)
        } else {
            simulateSync(&mac, cloud: &cloud, now: syncTime(1000), approved: approved, answer: { _ in .replyLost })
        }
        #expect(syncLive(cloud, .spelling).isEmpty)
        #expect(simulateSync(&mac, cloud: &cloud, now: syncTime(1001)).plan.held.isEmpty)
        // And after a reset, markers sent again aren't new deletes.
        cloud = [:]
        #expect(simulateSync(&mac, cloud: &cloud, now: syncTime(1002)).plan.held.isEmpty)
        #expect(cloud.count == 13 && syncLive(cloud, .spelling).isEmpty)
    }

    // MARK: Failures the second review found

    /// The app wrote B's value and stopped before saving. What's typed over it came after it, so deleting that deletes both.
    /// Stopped before the write it looks the same, so B's value goes then too, unseen.
    @Test(arguments: [1, 2])
    func aDeleteStaysAfterAnInterruptedWriteWasTypedOver(steps: Int) {
        var (a, b, cloud) = pair("old")
        b.type(id, "blue", at: 200)
        simulateSync(&b, cloud: &cloud, now: syncTime(201))
        simulateSync(&a, cloud: &cloud, now: syncTime(202), stopAfter: steps)
        a.type(id, "green", at: 300)
        a.type(id, nil, at: 400)
        var macs = [a, b]
        expectSettled(&macs, &cloud, at: 500, holds: nil)
    }

    @Test func aRejectedFirstSyncPlanLeavesNoWriteToMistakeForTheUsers() {
        var cloud = [id: syncRecord("blue", at: 100, ["B": 1])]
        var a = SimulatedMac("A", records: [.phrase: ["k": syncValue("red")]])
        let outcome = simulateSync(&a, cloud: &cloud, now: syncTime(200), beforeApplying: { $0.set(self.id, syncValue("blue")) })
        #expect(outcome.end == .stale)
        // B deletes blue, not having seen that A typed it.
        cloud[id] = syncRecord(nil, at: 300_000, ["B": 2])
        var macs = [a]
        expectSettled(&macs, &cloud, at: 400, holds: "blue")
    }

    /// The kind hasn't joined, so without this the new text would pass for a first-sync entry and iCloud's would replace it.
    @Test func whatsTypedBeforeARejectedFirstSyncPlanIsAnEdit() {
        var cloud = [id: syncRecord("blue", at: 100, ["B": 1])]
        var a = SimulatedMac("A", records: [.phrase: ["k": syncValue("red")]])
        simulateSync(&a, cloud: &cloud, now: syncTime(200), beforeApplying: { $0.set(self.id, syncValue("green")) })
        var macs = [a]
        expectSettled(&macs, &cloud, at: 400, holds: "green")
    }

    @Test func aSendsReplyKeepsWhatWasNoticedMeanwhile() {
        var (mac, cloud) = synced(3)
        mac.set(spelling(0), syncValue("one"))
        mac.set(spelling(1), syncValue("two"))
        simulateSync(&mac, cloud: &cloud, now: syncTime(1000), beforeSending: { mac, _ in mac.type(self.spelling(0), "newer", at: 1001) })
        let entry = mac.memory.entries[spelling(0)]
        #expect(entry?.record.value == syncValue("newer") && entry?.record.editedAt == 1_001_000 && entry?.isShared == false)
        #expect(mac.memory.entries[spelling(1)]?.isShared == true)
    }

    @Test func approvingSomeDeletesDoesntLetTheRestGo() {
        var (mac, cloud) = synced(20)
        remove(0..<19, from: &mac)
        let approved = Set((0..<10).map(spelling))
        #expect(simulateSync(&mac, cloud: &cloud, now: syncTime(1000), approved: approved).plan.held == held(0..<19))
        #expect(syncLive(cloud, .spelling).count == 20)
    }

    @Test func anEntryPutBackWithNewTextCountsTowardTheTotal() {
        var (mac, cloud) = synced(21)
        remove(0..<11, from: &mac)
        #expect(simulateSync(&mac, cloud: &cloud, now: syncTime(1000)).plan.held == held(0..<11))
        mac.set(spelling(0), syncValue("different"))
        #expect(simulateSync(&mac, cloud: &cloud, now: syncTime(1001)).plan.held.isEmpty)
        #expect(syncLive(cloud, .spelling).count == 11)
    }

    @Test func anEditAfterALostReplyStillCountsAsShared() {
        var (mac, cloud) = synced(0)
        for index in 0..<21 { mac.set(spelling(index), syncValue("added")) }
        simulateSync(&mac, cloud: &cloud, now: syncTime(1000), answer: { _ in .replyLost })
        for index in 0..<21 { mac.set(spelling(index), syncValue("edited")) }
        mac.notice(now: syncTime(1001))
        remove(0..<10, from: &mac)
        #expect(simulateSync(&mac, cloud: &cloud, now: syncTime(1002)).plan.held.isEmpty)
    }

    /// The reply is saved over entries edited since their first send, so the sent versions aren't shared and the IDs are.
    @Test func aReplyMarksWhatWasEditedSinceAsShared() {
        var (mac, cloud) = synced(10)
        for index in 10..<25 { mac.set(spelling(index), syncValue("added")) }
        simulateSync(
            &mac, cloud: &cloud, now: syncTime(1000),
            beforeSending: { mac, _ in
                for index in 10..<25 { mac.set(spelling(index), syncValue("edited")) }
                mac.notice(now: syncTime(1001))
            })
        remove(0..<10, from: &mac)
        #expect(mac.memory.noticing(mac.local, now: syncTime(1002)).entries[spelling(0)]?.record.value == nil)
    }

    /// Both Macs added the same key. iCloud has had the ID, whether or not the settled record gets there.
    @Test func aSettledConflictCountsAsShared() {
        var (mac, cloud) = synced(0)
        mac.type(spelling(0), "mine", at: 300)
        cloud[spelling(0)] = syncRecord("theirs", at: 400_000, ["t": 100])
        simulateSync(&mac, cloud: &cloud, now: syncTime(500), answer: { _ in .failed })
        #expect(mac.memory.entries[spelling(0)]?.sharedLive == true)
    }

    @Test func aWriteAStoreRefusesDoesntBlockTheRest() {
        var (mac, cloud) = synced(3)
        cloud[spelling(0)] = syncRecord("refused", at: 300_000, ["t": 100])
        cloud[spelling(1)] = syncRecord("taken", at: 300_000, ["t": 101])
        mac.set(spelling(2), syncValue("mine"))
        simulateSync(&mac, cloud: &cloud, now: syncTime(400), takes: { $0 != self.spelling(0) })
        #expect(mac.value(spelling(0)) == syncValue("v0") && mac.value(spelling(1)) == syncValue("taken"))
        #expect(cloud[spelling(2)]?.value == syncValue("mine"))
        // It's tried again, and what the store kept is never sent as this Mac's.
        let plan = simulateSync(&mac, cloud: &cloud, now: syncTime(500)).plan
        #expect(plan.writes.map(\.id) == [spelling(0)] && plan.sends.isEmpty)
        #expect(mac.value(spelling(0)) == syncValue("refused"))
    }

    /// What the store kept isn't a new edit, so iCloud's still goes over it.
    @Test func aRefusedFirstSyncValueStaysICloudsToReplace() {
        var cloud = [id: syncRecord("theirs", at: 100, ["t": 1])]
        var mac = SimulatedMac("A", records: [.phrase: ["k": syncValue("own")]])
        simulateSync(&mac, cloud: &cloud, now: syncTime(200), takes: { _ in false })
        #expect(mac.memory.joinedKinds == [.phrase] && mac.memory.writing.isEmpty)
        mac.relaunch()
        mac.notice(now: syncTime(300))
        simulateSync(&mac, cloud: &cloud, now: syncTime(400))
        #expect(mac.value(id) == syncValue("theirs") && mac.memory.refused.isEmpty)
    }

    // MARK: Failures the third review found

    /// A's red beat B's blue, but blue never got here, so deleting red doesn't delete it. The plan is either refused by the
    /// reread or cut short before it.
    @Test(arguments: [false, true])
    func aConflictNotYetAppliedDoesntCountAsSeen(isStopped: Bool) {
        var (a, b, cloud) = pair("x")
        b.type(id, "blue", at: 110)
        simulateSync(&b, cloud: &cloud, now: syncTime(111))
        a.type(id, "red", at: 120)
        if isStopped {
            simulateSync(&a, cloud: &cloud, now: syncTime(121), stopAfter: 1)
            a.type(id, nil, at: 122)
        } else {
            #expect(simulateSync(&a, cloud: &cloud, now: syncTime(121), beforeApplying: { $0.set(self.id, nil) }).end == .stale)
        }
        var macs = [a, b]
        expectSettled(&macs, &cloud, at: 200, holds: "blue")
    }

    @Test(arguments: ["own", nil])
    func whatsTypedOverARefusedFirstSyncWriteIsAnEdit(had: String?) {
        var cloud = [id: syncRecord("theirs", at: 100, ["t": 1]), SyncID(.phrase, "other"): syncRecord("other", at: 100, ["t": 2])]
        var mac = SimulatedMac("A", records: [.phrase: had.map { ["k": syncValue($0)] } ?? [:]])
        simulateSync(&mac, cloud: &cloud, now: syncTime(200), takes: { $0 != self.id })
        #expect(mac.value(SyncID(.phrase, "other")) == syncValue("other"))
        mac.relaunch()
        mac.type(id, "typed", at: 300)
        var macs = [mac]
        expectSettled(&macs, &cloud, at: 400, holds: "typed")
    }

    @Test func aKeyAddedAfterARefusedFirstSyncWriteIsAnEdit() {
        let new = SyncID(.phrase, "new")
        var cloud = [id: syncRecord("theirs", at: 100, ["t": 1])]
        var mac = SimulatedMac("A", records: [.phrase: ["k": syncValue("own")]])
        simulateSync(&mac, cloud: &cloud, now: syncTime(200), takes: { _ in false })
        mac.type(new, "typed", at: 300)
        // Another Mac added the same key, earlier.
        cloud[new] = syncRecord("earlier", at: 250_000, ["t": 2])
        var macs = [mac]
        expectSettled(&macs, &cloud, at: 400, holds: "theirs")
        #expect(macs[0].value(new) == syncValue("typed"))
    }

    /// Deleted and put back, the old value is the user's again and no longer iCloud's to replace.
    @Test(arguments: [false, true])
    func aRefusedFirstSyncValueThatChangedIsTheUsers(isPutBack: Bool) {
        var cloud = [id: syncRecord("theirs", at: 100, ["t": 1])]
        var mac = SimulatedMac("A", records: [.phrase: ["k": syncValue("own")]])
        simulateSync(&mac, cloud: &cloud, now: syncTime(200), takes: { _ in false })
        mac.type(id, nil, at: 300)
        if isPutBack { mac.type(id, "own", at: 301) }
        var macs = [mac]
        expectSettled(&macs, &cloud, at: 400, holds: isPutBack ? "own" : "theirs")
    }

    /// A marker, this Mac's or another's, whose last shared state wasn't live adds nothing to the total.
    @Test(arguments: [false, true])
    func aWordUnderASharedMarkerDoesntEndAHold(isOthers: Bool) {
        var (mac, cloud) = synced(20)
        if isOthers {
            cloud[spelling(20)] = syncRecord(nil, at: 300, ["t": 100])
        } else {
            mac.type(spelling(20), "never sent", at: 300)
            mac.type(spelling(20), nil, at: 301)
        }
        simulateSync(&mac, cloud: &cloud, now: syncTime(400))
        remove(0..<10, from: &mac)
        #expect(simulateSync(&mac, cloud: &cloud, now: syncTime(1000)).plan.held == held(0..<10))
        mac.set(spelling(20), syncValue("added"))
        #expect(simulateSync(&mac, cloud: &cloud, now: syncTime(1001)).plan.held == held(0..<10))
        #expect(syncLive(cloud, .spelling).count == 20)
    }

    @Test func anEditOverAnInterruptedWriteKeepsItsSharingHistory() {
        var (mac, cloud) = synced(20)
        cloud[spelling(20)] = syncRecord("theirs", at: 300, ["t": 100])
        simulateSync(&mac, cloud: &cloud, now: syncTime(400), stopAfter: 2)
        mac.type(spelling(20), "edited", at: 500)
        remove(0..<10, from: &mac)
        mac.set(spelling(20), nil)
        #expect(simulateSync(&mac, cloud: &cloud, now: syncTime(1000)).plan.held == [.spelling: .manyDeletes((Array(0..<10) + [20]).map(spelling).sorted())])
        mac.set(spelling(20), syncValue("different"))
        #expect(simulateSync(&mac, cloud: &cloud, now: syncTime(1001)).plan.held.isEmpty)
        #expect(syncLive(cloud, .spelling).count == 11)
    }

    /// Offline there's no iCloud to ask, so an entry has to know from the start whether it's live.
    @Test(arguments: [(20, true), (21, false)])
    func offlineAnIncomingMarkerDoesntCountAsLive(count: Int, isHeld: Bool) {
        var (mac, cloud) = synced(count)
        cloud[spelling(count)] = syncRecord(nil, at: 300, ["t": 100])
        simulateSync(&mac, cloud: &cloud, now: syncTime(400))
        remove(0..<10, from: &mac)
        mac.set(spelling(count), syncValue("added"))
        #expect((mac.memory.noticing(mac.local, now: syncTime(500)).entries[spelling(0)]?.record.value != nil) == isHeld)
    }

    /// An edit keeps what the entry knew, and one over an interrupted write what the incoming record knew.
    @Test(arguments: [false, true])
    func offlineAnEditedWordStillCountsAsLive(isInterrupted: Bool) {
        var (mac, cloud) = synced(isInterrupted ? 20 : 21)
        if isInterrupted {
            cloud[spelling(20)] = syncRecord("theirs", at: 300, ["t": 100])
            simulateSync(&mac, cloud: &cloud, now: syncTime(400), stopAfter: 2)
        }
        mac.type(spelling(20), "edited", at: 500)
        remove(0..<10, from: &mac)
        // 10 of 21 isn't half.
        #expect(mac.memory.noticing(mac.local, now: syncTime(600)).entries[spelling(0)]?.record.value == nil)
    }

    /// The store refused iCloud's side of a conflict, so memory still has this Mac's. What iCloud took comes after that.
    @Test func anAcceptedSendThatCoversWhatsSavedIsShared() {
        var (a, b, cloud) = pair("x")
        b.type(id, "theirs", at: 300)
        simulateSync(&b, cloud: &cloud, now: syncTime(301))
        a.type(id, "mine", at: 200)
        simulateSync(&a, cloud: &cloud, now: syncTime(400), takes: { _ in false })
        #expect(a.memory.entries[id]?.record.value == syncValue("mine") && a.memory.entries[id]?.isShared == true)
    }

    // MARK: Known and not fixed

    /// Two records that have each seen the other's value can't be put in order by versions, so the clocks decide, and a value
    /// deleted since comes back.
    @Test func aDeletedValueComesBackWhenEachSideHasSeenTheOthers() {
        var cloud: [SyncID: SyncRecord] = [:]
        var macs = [SimulatedMac("A", records: [.phrase: ["k": syncValue("x")]]), SimulatedMac("B"), SimulatedMac("C")]
        #expect(syncUntilSettled(&macs, cloud: &cloud, at: 1))
        macs[2].type(id, "older", at: 80)
        macs[0].type(id, "newer", at: 100)
        simulateSync(&macs[0], cloud: &cloud, now: syncTime(101))
        simulateSync(&macs[1], cloud: &cloud, now: syncTime(102))
        cloud = [:]
        simulateSync(&macs[2], cloud: &cloud, now: syncTime(201))
        simulateSync(&macs[0], cloud: &cloud, now: syncTime(300), answer: { _ in .failed })
        macs[1].type(id, nil, at: 400)
        simulateSync(&macs[1], cloud: &cloud, now: syncTime(401))
        #expect(cloud[id]?.value == syncValue("older"))
        expectSettled(&macs, &cloud, at: 500, holds: "newer")
    }

    /// A restored Mac's next counter is past the ones it used before the restore, so its delete covers a value it never saw.
    /// With a new ID, which slice 2 gives it when it can tell, the value stays.
    @Test(arguments: [false, true])
    func aRestoredMacsDeleteCoversWhatItNeverSaw(hasNewID: Bool) {
        var (a, b, cloud) = pair("x")
        let backup = a
        a.type(id, "y", at: 200)
        simulateSync(&a, cloud: &cloud, now: syncTime(201))
        simulateSync(&b, cloud: &cloud, now: syncTime(202))
        a = backup
        if hasNewID { a.memory = a.memory.copied(toMac: "A2") }
        a.type(id, nil, at: 300)
        var macs = [a, b]
        expectSettled(&macs, &cloud, at: 400, holds: hasNewID ? "y" : nil)
    }

    /// The same from before its first sync: the old value it adds again covers what it made since, and beats it.
    @Test(arguments: [false, true])
    func aRestoredMacsFirstSyncEntryCoversWhatItForgot(hasNewID: Bool) {
        var cloud: [SyncID: SyncRecord] = [:]
        var a = SimulatedMac("A", records: [.phrase: ["k": syncValue("x")]])
        var b = SimulatedMac("B")
        let backup = a
        simulateSync(&a, cloud: &cloud, now: syncTime(100))
        simulateSync(&b, cloud: &cloud, now: syncTime(101))
        a.type(id, "y", at: 200)
        simulateSync(&a, cloud: &cloud, now: syncTime(201))
        simulateSync(&b, cloud: &cloud, now: syncTime(202))
        cloud = [:]
        a = backup
        if hasNewID { a.memory = a.memory.copied(toMac: "A2") }
        simulateSync(&a, cloud: &cloud, now: syncTime(300))
        var macs = [a, b]
        expectSettled(&macs, &cloud, at: 400, holds: hasNewID ? "y" : "x")
    }

    // MARK: Off and on, restored and copied Macs

    @Test func aMacTurnedOnAgainWithItsMemoryHonorsDeletesBothWays() {
        var cloud: [SyncID: SyncRecord] = [:]
        var a = SimulatedMac("A", records: [.phrase: ["here": syncValue("1"), "there": syncValue("2"), "kept": syncValue("3")]])
        var b = SimulatedMac("B")
        simulateSync(&a, cloud: &cloud, now: syncTime(100))
        simulateSync(&b, cloud: &cloud, now: syncTime(101))
        // Off on A: it doesn't run while both delete, then starts again from its saved memory.
        a.set(SyncID(.phrase, "here"), nil)
        b.type(SyncID(.phrase, "there"), nil, at: 200)
        simulateSync(&b, cloud: &cloud, now: syncTime(201))
        var macs = [a, b]
        #expect(syncUntilSettled(&macs, cloud: &cloud, at: 300))
        for mac in macs { #expect(mac.records[.phrase] == ["kept": syncValue("3")]) }
    }

    @Test(arguments: [true, false])
    func aRestoredMacLosesNoNewerEdit(restoredFirst: Bool) {
        var (a, b, cloud) = pair()
        let backup = a
        b.type(id, "newer", at: 200)
        simulateSync(&b, cloud: &cloud, now: syncTime(201))
        simulateSync(&a, cloud: &cloud, now: syncTime(202))
        // The whole Mac goes back, stores and memory together.
        var macs = restoredFirst ? [backup, b] : [b, backup]
        expectSettled(&macs, &cloud, at: 300, holds: "newer")
    }

    /// The stores stay and only memory goes back. What iCloud holds matches the stores, so nothing is taken for an older edit.
    @Test func aRestoredMemoryAloneSettles() {
        var (a, b, cloud) = pair()
        let memory = a.memory
        b.type(id, "newer", at: 200)
        b.set(SyncID(.phrase, "added"), syncValue("new"))
        simulateSync(&b, cloud: &cloud, now: syncTime(201))
        simulateSync(&a, cloud: &cloud, now: syncTime(202))
        a.memory = memory
        var macs = [a, b]
        expectSettled(&macs, &cloud, at: 300, holds: "newer")
        #expect(macs[0].records == macs[1].records && macs[0].records[.phrase]?.count == 2)
    }

    @Test(arguments: [true, false])
    func aCopiedMacWithANewIDSettles(copyFirst: Bool) {
        var (a, b, cloud) = pair()
        a.type(SyncID(.phrase, "unsent"), "u", at: 150)
        var copy = a
        copy.memory = a.memory.copied(toMac: "C")
        a.type(SyncID(.phrase, "one"), "from A", at: 200)
        a.type(id, "older", at: 210)
        copy.type(SyncID(.phrase, "two"), "from the copy", at: 220)
        copy.type(id, "newer", at: 230)
        var macs = copyFirst ? [copy, a, b] : [a, copy, b]
        expectSettled(&macs, &cloud, at: 300, holds: "newer")
        #expect(macs[2].records[.phrase] == ["k": syncValue("newer"), "unsent": syncValue("u"), "one": syncValue("from A"), "two": syncValue("from the copy")])
    }

    /// A first sync writes iCloud's value and stops before saving, and the user types over it. The kind hasn't joined, so
    /// without the note it would count as a first-sync entry and be replaced again.
    @Test(arguments: [0, 1, 2])
    func whatsTypedAfterAStoppedFirstSyncIsAnEdit(steps: Int) {
        var cloud = [id: syncRecord("theirs", at: 100, ["t": 1])]
        var mac = SimulatedMac("A", records: [.phrase: ["k": syncValue("own")]])
        simulateSync(&mac, cloud: &cloud, now: syncTime(200), stopAfter: steps)
        #expect(mac.memory.joinedKinds.isEmpty)
        mac.relaunch()
        mac.type(id, "typed", at: 300)
        var macs = [mac]
        expectSettled(&macs, &cloud, at: 400, holds: steps == 0 ? "theirs" : "typed")
    }

    // MARK: Applying

    @Test func aPlanStopsApplyingWhenAKindItTouchesHasChanged() {
        var (mac, cloud) = synced(3)
        cloud[spelling(0)] = syncRecord("edited", at: 300, ["t": 100])
        let plan = mac.plan(cloud, now: syncTime(1000))
        #expect(plan.stillApplies(to: mac.local))
        mac.set(id, syncValue("a kind the plan leaves alone"))
        #expect(plan.stillApplies(to: mac.local))
        mac.set(spelling(1), syncValue("typed meanwhile"))
        #expect(!plan.stillApplies(to: mac.local))
        mac.set(spelling(1), syncValue("v1"))
        mac.unreadable = [.spelling]
        #expect(!plan.stillApplies(to: mac.local))
    }

    /// The plan was refused because the user typed the very value it was about to write. That's still their edit.
    @Test func typingTheIncomingValueBeforeApplyingIsAnEdit() {
        var (mac, cloud) = synced(3)
        cloud[spelling(0)] = syncRecord("incoming", at: 300_000, ["t": 100])
        let outcome = simulateSync(&mac, cloud: &cloud, now: syncTime(1000), beforeApplying: { $0.set(self.spelling(0), syncValue("incoming")) })
        #expect(outcome.end == .stale)
        mac.notice(now: syncTime(1001))
        #expect(mac.memory.entries[spelling(0)]?.record.editedAt == 1_001_000)
    }

    @Test func onlyAcceptedSendsAreShared() {
        var (mac, cloud) = synced(3)
        mac.set(spelling(0), syncValue("one"))
        mac.set(spelling(1), syncValue("two"))
        simulateSync(&mac, cloud: &cloud, now: syncTime(1000), answer: { $0 == self.spelling(1) ? .failed : .saved })
        #expect(mac.memory.entries[spelling(0)]?.isShared == true)
        #expect(mac.memory.entries[spelling(1)]?.isShared == false)
        #expect(simulateSync(&mac, cloud: &cloud, now: syncTime(1001)).plan.sends.map(\.id) == [spelling(1)])
    }
}

/// Stops one run after every step it takes and checks what the next run makes of it.
@Suite struct SyncCrashTests {
    private func id(_ key: String) -> SyncID { SyncID(.spelling, key) }

    /// A Mac with three records to send and three to write: nine steps.
    private func start() -> (mac: SimulatedMac, cloud: [SyncID: SyncRecord]) {
        var cloud: [SyncID: SyncRecord] = [:]
        for (index, key) in ["edited-here", "removed-here", "edited-there", "removed-there"].enumerated() { cloud[id(key)] = syncRecord("base", at: 100, ["t": Int64(index + 1)]) }
        var mac = SimulatedMac("me", records: [.spelling: [:]])
        simulateSync(&mac, cloud: &cloud, now: syncTime(200))
        mac.set(id("added-here"), syncValue("new here"))
        mac.set(id("edited-here"), syncValue("edit here"))
        mac.set(id("removed-here"), nil)
        mac.notice(now: syncTime(500))
        cloud[id("edited-there")] = syncRecord("edit there", at: 600_000, ["t": 10])
        cloud[id("removed-there")] = syncRecord(nil, at: 600_000, ["t": 11])
        cloud[id("added-there")] = syncRecord("new there", at: 600_000, ["t": 12])
        return (mac, cloud)
    }

    @Test(arguments: 0...9)
    func everyChangeArrives(steps: Int) {
        var (mac, cloud) = start()
        let outcome = simulateSync(&mac, cloud: &cloud, now: syncTime(1000), stopAfter: steps)
        #expect(outcome.plan.writes.count == 3 && outcome.plan.sends.count == 3)
        #expect(outcome.end == (steps < 9 ? .stopped : .finished))
        var macs = [mac]
        #expect(syncUntilSettled(&macs, cloud: &cloud, at: 2000))
        let arrived = ["added-here": "new here", "edited-here": "edit here", "edited-there": "edit there", "added-there": "new there"]
        #expect(macs[0].records[.spelling] == arrived.mapValues(syncValue))
        #expect(macs[0].records[.spelling] == syncLive(cloud, .spelling))
        #expect(macs[0].memory.entries.mapValues(\.record) == cloud)
        for entry in macs[0].memory.entries.values { #expect(entry.isShared) }
    }

    /// Writes made and not saved: a later delete on another Mac still holds.
    @Test(arguments: 0...9)
    func aDeleteOnAnotherMacOfSomethingJustWrittenStays(steps: Int) {
        var (mac, cloud) = start()
        simulateSync(&mac, cloud: &cloud, now: syncTime(1000), stopAfter: steps)
        for key in ["edited-there", "added-there"] {
            var version = cloud[id(key)]?.version.counters ?? [:]
            version["t", default: 0] += 100
            cloud[id(key)] = syncRecord(nil, at: 1_200_000, version)
        }
        var macs = [mac]
        #expect(syncUntilSettled(&macs, cloud: &cloud, at: 2000))
        for key in ["edited-there", "added-there"] { #expect(macs[0].value(id(key)) == nil && cloud[id(key)]?.value == nil, "\(key)") }
    }
}

@Suite struct SyncStorageTests {
    private var memory: SyncMemory {
        var mac = SimulatedMac("A", records: [.phrase: ["mine": syncValue("m"), "k": syncValue("own")]])
        let plan = mac.plan([SyncID(.phrase, "k"): syncRecord("theirs", at: 1, ["t": 1]), SyncID(.phrase, "gone"): syncRecord(nil, at: SyncRecord.distantPast, ["t": 2])], now: syncTime(12.3456789))
        return plan.beforeWriting
    }

    @Test func memoryRoundTripsWithAnUnfinishedRun() throws {
        let memory = memory
        #expect(!memory.writing.isEmpty && !memory.entries.isEmpty)
        #expect(SyncMemory.decode(try memory.encoded()) == .usable(memory))
        #expect(try memory.encoded() == memory.encoded())
    }

    @Test func aNewerFormatIsReportedAsSuch() {
        #expect(SyncMemory.decode(Data(#"{"format":2,"somethingElse":true}"#.utf8)) == .newerVersion(2))
    }

    @Test(arguments: [
        "", "{}", "[]", "not json", #"{"format":0,"macID":"A","lastCounter":0,"joinedKinds":[],"entries":[],"writing":[]}"#, #"{"format":1}"#,
        #"{"macID":"A","lastCounter":0,"joinedKinds":[],"entries":[],"writing":[]}"#,
    ])
    func damagedDataIsUnreadableNotEmpty(text: String) {
        #expect(SyncMemory.decode(Data(text.utf8)) == .unreadable)
    }

    @Test func aRepeatedIDIsUnreadable() {
        let row = #"{"id":{"kind":"phrase","key":"k"},"value":{"isShared":true,"sharedLive":true,"record":{"editedAt":1,"edit":{"counters":{"A":1}},"version":{"counters":{"A":1}}}}}"#
        let once = #"{"format":1,"macID":"A","lastCounter":1,"joinedKinds":[],"writing":[],"refused":[],"entries":[\#(row)]}"#
        let twice = #"{"format":1,"macID":"A","lastCounter":1,"joinedKinds":[],"writing":[],"refused":[],"entries":[\#(row),\#(row)]}"#
        guard case .usable = SyncMemory.decode(Data(once.utf8)) else {
            Issue.record("a single row should read")
            return
        }
        #expect(SyncMemory.decode(Data(twice.utf8)) == .unreadable)
    }
}
