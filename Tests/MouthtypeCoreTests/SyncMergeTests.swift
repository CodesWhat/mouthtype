import Foundation
import Testing
@testable import MouthtypeCore

/// One record. The base was agreed at 100 and `now` is 1000.
struct SyncRuleCase: Sendable, CustomTestStringConvertible {
    enum Agreed: Sendable, Equatable {
        case none, marker
        case value(String)
    }

    enum Cloud: Sendable, Equatable {
        case missing
        case record(String?, at: Double)
    }

    /// How iCloud's version relates to the base's: made from it, made from an older one without seeing it, added from nothing,
    /// added by a Mac's first sync, made from the change that's here, or the one the base's replaced.
    enum History: Sendable { case follows, split, fresh, firstSync, fromMine, older }

    enum Outcome: Sendable, Equatable {
        case nothing
        case write(String?)
        /// A nil value is a delete marker.
        case send(String?, at: Double)
    }

    var name: String
    var base: Agreed = .none
    var local: String?
    var noticed: Double = 500
    var cloud: Cloud = .missing
    var history: History = .follows
    var isFirstSync = false
    var expected: Outcome

    var testDescription: String { name }

    private static let a = Agreed.value("a")
    private static let same = Cloud.record("a", at: 100)

    static let all: [SyncRuleCase] = [
        .init(name: "unchanged", base: a, local: "a", cloud: same, expected: .nothing),
        .init(name: "edited here", base: a, local: "b", cloud: same, expected: .send("b", at: 500)),
        .init(name: "added here", local: "b", expected: .send("b", at: 500)),
        .init(name: "deleted here", base: a, cloud: same, expected: .send(nil, at: 500)),
        .init(name: "edited here before the base's time", base: a, local: "b", noticed: 50, cloud: same, expected: .send("b", at: 50)),
        .init(name: "edited there", base: a, local: "a", cloud: .record("c", at: 600), expected: .write("c")),
        .init(name: "edited there by a slow clock", base: a, local: "a", cloud: .record("c", at: 50), expected: .write("c")),
        .init(name: "added there", cloud: .record("c", at: 600), expected: .write("c")),
        .init(name: "deleted there", base: a, local: "a", cloud: .record(nil, at: 600), expected: .write(nil)),
        .init(name: "same edit on both", base: a, local: "b", cloud: .record("b", at: 600), expected: .nothing),
        .init(name: "same add on both", local: "b", cloud: .record("b", at: 600), expected: .nothing),
        .init(name: "deleted on both", base: a, cloud: .record(nil, at: 600), expected: .nothing),
        .init(name: "a marker for a record never here", cloud: .record(nil, at: 600), expected: .nothing),
        .init(name: "added here over a marker", local: "b", cloud: .record(nil, at: 600), expected: .send("b", at: 500)),
        .init(name: "added again here", base: .marker, local: "b", cloud: .record(nil, at: 100), expected: .send("b", at: 500)),
        .init(name: "added again there", base: .marker, cloud: .record("c", at: 600), expected: .write("c")),
        .init(name: "edit beats a delete there", base: a, local: "b", noticed: 200, cloud: .record(nil, at: 900), expected: .send("b", at: 200)),
        .init(name: "edit beats a delete here", base: a, noticed: 900, cloud: .record("c", at: 200), expected: .write("c")),
        .init(name: "newer edit is here", base: a, local: "b", noticed: 700, cloud: .record("c", at: 600), expected: .send("b", at: 700)),
        .init(name: "newer edit is there", base: a, local: "b", noticed: 600, cloud: .record("c", at: 700), expected: .write("c")),
        .init(name: "newer of two adds", local: "b", noticed: 700, cloud: .record("c", at: 600), expected: .send("b", at: 700)),
        .init(name: "a tie goes to the later bytes, here", base: a, local: "z", noticed: 600, cloud: .record("c", at: 600), expected: .send("z", at: 600)),
        .init(name: "a tie goes to the later bytes, there", base: a, local: "c", noticed: 600, cloud: .record("z", at: 600), expected: .write("z")),
        .init(name: "a future time there counts as now", base: a, local: "z", noticed: 2000, cloud: .record("c", at: 5000), expected: .send("z", at: 1000)),
        .init(name: "a future time here counts as now", base: a, local: "c", noticed: 5000, cloud: .record("z", at: 2000), expected: .write("z")),
        .init(name: "saved again there with the same bytes, then deleted here", base: a, cloud: .record("a", at: 300), expected: .write("a")),
        .init(name: "saved again there with the same bytes, later than an edit here", base: a, local: "b", noticed: 200, cloud: .record("a", at: 300), expected: .write("a")),
        .init(name: "first sync, iCloud wins a shared key", local: "b", noticed: 900, cloud: .record("c", at: 200), isFirstSync: true, expected: .write("c")),
        .init(name: "first sync, only here", local: "b", isFirstSync: true, expected: .send("b", at: 500)),
        .init(name: "first sync, only there", cloud: .record("c", at: 100), isFirstSync: true, expected: .write("c")),
        .init(name: "first sync, the same on both", local: "b", cloud: .record("b", at: 100), isFirstSync: true, expected: .nothing),
        .init(name: "first sync, an entry here beats a marker", local: "b", noticed: 200, cloud: .record(nil, at: 900), isFirstSync: true, expected: .send("b", at: 200)),
        .init(name: "first sync, a marker and nothing here", cloud: .record(nil, at: 900), isFirstSync: true, expected: .nothing),
        .init(name: "missing from iCloud", base: a, local: "a", expected: .send("a", at: 100)),
        .init(name: "missing from iCloud and edited here", base: a, local: "b", expected: .send("b", at: 500)),
        .init(name: "missing from iCloud and deleted here", base: a, expected: .send(nil, at: 500)),
        .init(name: "a marker missing from iCloud", base: .marker, expected: .send(nil, at: 100)),
        .init(name: "a marker missing from iCloud, added again here", base: .marker, local: "b", expected: .send("b", at: 500)),
        .init(name: "an older copy there", base: a, local: "a", cloud: .record("old", at: 60), history: .older, expected: .send("a", at: 100)),
        .init(name: "an older copy there with a later time", base: a, local: "a", cloud: .record("old", at: 900), history: .older, expected: .send("a", at: 100)),
        .init(name: "an older copy there of something deleted", base: .marker, cloud: .record("old", at: 60), history: .older, expected: .send(nil, at: 100)),
        .init(name: "split history, newer there", base: a, local: "a", cloud: .record("c", at: 600), history: .split, expected: .write("c")),
        .init(name: "split history, newer here", base: a, local: "a", cloud: .record("c", at: 60), history: .split, expected: .send("a", at: 100)),
        .init(name: "split history, a value beats a marker there", base: a, local: "a", cloud: .record(nil, at: 600), history: .split, expected: .send("a", at: 100)),
        .init(name: "split history, a value beats a marker here", base: .marker, cloud: .record("c", at: 60), history: .split, expected: .write("c")),
        .init(name: "deleted there after an add here had arrived", local: "b", cloud: .record(nil, at: 300), history: .fromMine, expected: .write(nil)),
        .init(name: "edited there after an edit here had arrived", base: a, local: "b", cloud: .record("c", at: 300), history: .fromMine, expected: .write("c")),
        .init(name: "added from nothing there, later", base: a, local: "a", cloud: .record("c", at: 600), history: .fresh, expected: .write("c")),
        .init(name: "a first sync's entry there, later", base: a, local: "a", cloud: .record("c", at: 600), history: .firstSync, expected: .send("a", at: 100)),
        .init(name: "a first sync's entry there, over a delete agreed here", base: .marker, cloud: .record("c", at: 60), history: .firstSync, expected: .write("c")),
        .init(name: "a first sync's entry there, later than an edit here", base: a, local: "b", cloud: .record("c", at: 600), history: .firstSync, expected: .send("b", at: 500)),
        .init(name: "a first sync's entry there, later than an add here", local: "b", cloud: .record("c", at: 600), history: .firstSync, expected: .send("b", at: 500)),
        .init(name: "a first sync's entry there, a delete here", base: a, cloud: .record("c", at: 600), history: .firstSync, expected: .write("c")),
    ]
}

@Suite struct SyncMergeTests {
    private let id = SyncID(.phrase, "k")
    private let now = syncTime(1000)

    @Test(arguments: SyncRuleCase.all)
    func oneRecord(_ test: SyncRuleCase) {
        var last: SyncRecord?
        switch test.base {
        case .none: break
        case .marker: last = syncRecord(nil, at: 100)
        case .value(let text): last = syncRecord(text, at: 100)
        }
        var theirs: SyncRecord?
        if case .record(let text, let time) = test.cloud {
            var earlier: [Double] = []
            if test.history == .split { earlier = [20] }
            if test.history == .fromMine { earlier = [test.noticed] }
            if test.history == .follows, last != nil, time != 100 { earlier = [100] }
            theirs = syncRecord(text, at: time, after: earlier)
            theirs?.predatesSync = test.history == .firstSync
            if test.history == .older { last?.history = [syncTime(time)] }
        }
        var base = SyncBase(syncedKinds: test.isFirstSync ? [] : [.phrase])
        base.entries[id] = last
        let local: SyncLocalState = [.phrase: .records(test.local.map { ["k": syncValue($0)] } ?? [:])]
        var earlier = SyncNoticed()
        if test.local.map(syncValue) != last?.value { earlier.changes[id] = SyncChange(test.local.map(syncValue), noticedAt: syncTime(test.noticed)) }

        let plan = SyncMerge.merge(base: base, local: local, noticed: earlier, remote: theirs.map { [id: $0] } ?? [:], now: now)

        var next = theirs
        switch test.expected {
        case .nothing:
            #expect(plan.writes.isEmpty && plan.sends.isEmpty)
        case .write(let value):
            #expect(plan.writes == [SyncWrite(id: id, value: value.map(syncValue), expected: test.local.map(syncValue))])
            #expect(plan.sends.isEmpty)
        case .send(let value, let time):
            #expect(plan.writes.isEmpty)
            #expect(plan.sends.map(\.id) == [id])
            #expect(plan.sends.first?.expected == theirs)
            next = plan.sends.first?.record
            #expect(next?.value == value.map(syncValue))
            #expect(next?.editedAt == syncTime(time))
            // Only what was here before the first sync is marked as that.
            #expect(next?.predatesSync == (test.isFirstSync && last == nil))
            // The new version remembers both it replaces.
            for older in [last, theirs].compactMap({ $0 }) where older.editedAt != syncTime(time) { #expect(next?.history.contains(older.editedAt) == true) }
        }
        #expect(plan.afterSending.base.entries[id] == next)
        #expect(plan.afterSending.base.syncedKinds == [.phrase])
        #expect(plan.afterSending.noticed == SyncNoticed())
        #expect(plan.held.isEmpty)
    }

    // MARK: Notice

    private func noticed(_ value: String?, base: SyncBase, earlier: SyncNoticed, at seconds: Double) -> SyncNoticed {
        let local: SyncLocalState = [.phrase: .records(value.map { ["k": syncValue($0)] } ?? [:])]
        return SyncMerge.notice(base: base, local: local, earlier: earlier, now: syncTime(seconds))
    }

    @Test func aChangeKeepsItsTimeUntilItsValueChanges() {
        let base = SyncBase(entries: [id: syncRecord("a", at: 1)], syncedKinds: [.phrase])
        var seen = noticed("b", base: base, earlier: SyncNoticed(), at: 10)
        seen = noticed("b", base: base, earlier: seen, at: 20)
        #expect(seen.changes == [id: SyncChange(syncValue("b"), noticedAt: syncTime(10))])
        seen = noticed("c", base: base, earlier: seen, at: 30)
        #expect(seen.changes == [id: SyncChange(syncValue("c"), noticedAt: syncTime(30))])
        seen = noticed(nil, base: base, earlier: seen, at: 40)
        #expect(seen.changes == [id: SyncChange(nil, noticedAt: syncTime(40))])
        #expect(noticed("a", base: base, earlier: seen, at: 50).changes.isEmpty)
    }

    @Test func withNoBaseNothingIsADelete() {
        let seen = noticed("b", base: SyncBase(), earlier: SyncNoticed(), at: 10)
        #expect(noticed(nil, base: SyncBase(), earlier: seen, at: 20).changes.isEmpty)
    }

    @Test func aTimeInTheFutureComesBackToNow() {
        let base = SyncBase(entries: [id: syncRecord("a", at: 1)], syncedKinds: [.phrase])
        let ahead = noticed("b", base: base, earlier: SyncNoticed(), at: 5000)
        #expect(noticed("b", base: base, earlier: ahead, at: 100).changes[id]?.noticedAt == syncTime(100))
    }

    @Test func unreadableAndUnknownKindsKeepWhatWasNoticed() {
        let earlier = SyncNoticed(changes: [id: SyncChange(syncValue("b"), noticedAt: syncTime(10))])
        let base = SyncBase(entries: [id: syncRecord("a", at: 1)], syncedKinds: [.phrase])
        #expect(SyncMerge.notice(base: base, local: [.phrase: .unreadable], earlier: earlier, now: now) == earlier)
        #expect(SyncMerge.notice(base: base, local: [:], earlier: earlier, now: now) == earlier)
    }

    // MARK: Holds

    /// A Mac and iCloud that agree on `count` spellings and one phrase.
    private func synced(_ count: Int) -> (mac: SimulatedMac, cloud: [SyncID: SyncRecord]) {
        var cloud: [SyncID: SyncRecord] = [id: syncRecord("phrase", at: 100)]
        for index in 0..<count { cloud[spelling(index)] = syncRecord("v\(index)", at: 100) }
        var mac = SimulatedMac(records: [.spelling: [:], .phrase: [:]])
        var copy = cloud
        simulateSync(&mac, cloud: &copy, now: syncTime(200))
        return (mac, cloud)
    }

    private func spelling(_ index: Int) -> SyncID { SyncID(.spelling, "s\(index)") }

    private func remove(_ count: Int, from mac: inout SimulatedMac) {
        for index in 0..<count { mac.set(spelling(index), nil) }
    }

    @Test(arguments: [(9, 9, false), (10, 10, true), (10, 20, true), (10, 21, false), (25, 25, true), (39, 40, true)])
    func manyDeletesAreHeld(deleted: Int, of count: Int, isHeld: Bool) {
        var (mac, cloud) = synced(count)
        remove(deleted, from: &mac)
        let plan = simulateSync(&mac, cloud: &cloud, now: now).plan
        #expect(plan?.held == (isHeld ? [.spelling: .manyDeletes] : [:]))
        #expect(plan?.sends.count == (isHeld ? 0 : deleted))
        #expect(syncLive(cloud, .spelling).count == (isHeld ? count : count - deleted))
        #expect(cloud.count == count + 1)
    }

    @Test(arguments: [0, 3, 25])
    func anUnreadableKindIsHeldAtAnySizeAndCantBeConfirmed(count: Int) {
        var (mac, cloud) = synced(count)
        mac.unreadable = [.spelling]
        let before = mac.saved.base
        let plan = simulateSync(&mac, cloud: &cloud, now: now, confirmed: [.spelling]).plan
        #expect(plan?.held == [.spelling: .unreadable])
        #expect(plan?.sends.isEmpty == true && plan?.writes.isEmpty == true)
        #expect(mac.saved.base == before)
    }

    @Test func confirmingSendsTheDeletesAsMarkers() {
        var (mac, cloud) = synced(12)
        remove(12, from: &mac)
        let plan = simulateSync(&mac, cloud: &cloud, now: now, confirmed: [.spelling]).plan
        #expect(plan?.held.isEmpty == true)
        #expect(syncLive(cloud, .spelling).isEmpty)
        #expect(cloud.count == 13)
        #expect(mac.saved.base.entries == cloud)
    }

    @Test func aHeldKindIsLeftAloneAndTheOthersGoOn() {
        var (mac, cloud) = synced(12)
        remove(12, from: &mac)
        syncElsewhere(&cloud, spelling(0), "edited", at: 300)
        syncElsewhere(&cloud, spelling(1), nil, at: 300)
        syncElsewhere(&cloud, SyncID(.spelling, "new"), "added", at: 300)
        syncElsewhere(&cloud, id, "phrase edited", at: 300)
        let spellings = mac.saved.base.entries.filter { $0.key.kind == .spelling }
        let before = cloud

        let plan = simulateSync(&mac, cloud: &cloud, now: now).plan

        #expect(plan?.held == [.spelling: .manyDeletes])
        #expect(plan?.writes.map(\.id) == [id])
        #expect(plan?.sends.isEmpty == true)
        #expect(cloud == before)
        #expect(mac.saved.base.entries.filter { $0.key.kind == .spelling } == spellings)

        // Confirmed, the deletes go, and the edit and the add from the other Mac arrive.
        simulateSync(&mac, cloud: &cloud, now: now, confirmed: [.spelling])
        #expect(mac.records[.spelling] == ["s0": syncValue("edited"), "new": syncValue("added")])
        #expect(syncLive(cloud, .spelling) == mac.records[.spelling])
    }

    @Test func newRecordsDontEndTheHold() {
        var (mac, cloud) = synced(12)
        remove(12, from: &mac)
        simulateSync(&mac, cloud: &cloud, now: now)
        for index in 0..<30 { mac.set(SyncID(.spelling, "new\(index)"), syncValue("added")) }
        let plan = simulateSync(&mac, cloud: &cloud, now: now).plan
        #expect(plan?.held == [.spelling: .manyDeletes])
        #expect(plan?.sends.isEmpty == true)
        #expect(syncLive(cloud, .spelling).count == 12)
    }

    @Test func enoughRecordsBackEndsTheHold() {
        var (mac, cloud) = synced(12)
        remove(12, from: &mac)
        for index in 0..<2 { mac.set(spelling(index), syncValue("v\(index)")) }
        #expect(simulateSync(&mac, cloud: &cloud, now: now).plan?.held == [.spelling: .manyDeletes])
        mac.set(spelling(2), syncValue("v2"))
        let plan = simulateSync(&mac, cloud: &cloud, now: now).plan
        #expect(plan?.held.isEmpty == true)
        #expect(plan?.sends.count == 9)
        #expect(syncLive(cloud, .spelling).count == 3)
    }

    @Test func manyMarkersThatArriveAreAppliedWithoutAHold() {
        var (mac, cloud) = synced(12)
        for index in 0..<12 { syncElsewhere(&cloud, spelling(index), nil, at: 300) }
        let plan = simulateSync(&mac, cloud: &cloud, now: now).plan
        #expect(plan?.held.isEmpty == true)
        #expect(mac.records[.spelling] == [:])
    }

    @Test func deletesICloudAlreadyHasArentHeld() {
        var (mac, cloud) = synced(12)
        remove(12, from: &mac)
        for index in 0..<12 { syncElsewhere(&cloud, spelling(index), nil, at: 300) }
        let plan = simulateSync(&mac, cloud: &cloud, now: now).plan
        #expect(plan?.held.isEmpty == true)
        #expect(plan?.sends.isEmpty == true && plan?.writes.isEmpty == true)
    }

    // MARK: Reset

    /// Two Macs that have agreed, then one has moved on: it edited `edited` and deleted `deleted`. The other hasn't run since.
    private func oneBehind() -> (ahead: SimulatedMac, behind: SimulatedMac, cloud: [SyncID: SyncRecord]) {
        var cloud: [SyncID: SyncRecord] = [:]
        var ahead = SimulatedMac(records: [.phrase: ["kept": syncValue("k"), "edited": syncValue("old"), "deleted": syncValue("gone")]])
        var behind = SimulatedMac(records: [.phrase: [:]])
        ahead.notice(now: syncTime(100))
        simulateSync(&ahead, cloud: &cloud, now: syncTime(100))
        simulateSync(&behind, cloud: &cloud, now: syncTime(200))
        ahead.set(SyncID(.phrase, "edited"), syncValue("new"))
        ahead.set(SyncID(.phrase, "deleted"), nil)
        simulateSync(&ahead, cloud: &cloud, now: syncTime(300))
        return (ahead, behind, cloud)
    }

    @Test(arguments: [true, false])
    func aResetLosesNothingWhicheverMacRunsFirst(behindFirst: Bool) {
        var (ahead, behind, cloud) = oneBehind()
        cloud = [:]
        for round in 0..<2 {
            for isBehind in [behindFirst, !behindFirst] {
                if isBehind {
                    simulateSync(&behind, cloud: &cloud, now: syncTime(400 + Double(round)))
                } else {
                    simulateSync(&ahead, cloud: &cloud, now: syncTime(400 + Double(round)))
                }
            }
        }
        let expected = ["kept": syncValue("k"), "edited": syncValue("new")]
        #expect(ahead.records[.phrase] == expected)
        #expect(behind.records[.phrase] == expected)
        #expect(syncLive(cloud, .phrase) == expected)
        #expect(cloud[SyncID(.phrase, "deleted")] != nil)
    }

    @Test(arguments: ["kept", "edited", "deleted"])
    func aPartialResetLosesNothing(missing: String) {
        var (ahead, behind, cloud) = oneBehind()
        cloud[SyncID(.phrase, missing)] = nil
        simulateSync(&behind, cloud: &cloud, now: syncTime(400))
        simulateSync(&ahead, cloud: &cloud, now: syncTime(500))
        simulateSync(&behind, cloud: &cloud, now: syncTime(600))
        let expected = ["kept": syncValue("k"), "edited": syncValue("new")]
        #expect(ahead.records[.phrase] == expected)
        #expect(behind.records[.phrase] == expected)
        #expect(syncLive(cloud, .phrase) == expected)
    }

    @Test(arguments: [true, false])
    func aSyncedMacsNewEntryAfterAResetStillWins(newFirst: Bool) {
        var (ahead, behind, cloud) = oneBehind()
        cloud = [:]
        // `behind` synced long ago and adds a key the other also has, having lost track of it.
        behind.saved.base.entries[SyncID(.phrase, "edited")] = nil
        behind.set(SyncID(.phrase, "edited"), syncValue("newest"))
        if newFirst { simulateSync(&behind, cloud: &cloud, now: syncTime(400)) }
        simulateSync(&ahead, cloud: &cloud, now: syncTime(500))
        simulateSync(&behind, cloud: &cloud, now: syncTime(600))
        simulateSync(&ahead, cloud: &cloud, now: syncTime(700))
        #expect(ahead.value(SyncID(.phrase, "edited")) == syncValue("newest"))
        #expect(behind.value(SyncID(.phrase, "edited")) == syncValue("newest"))
    }

    /// The joiner's first run is stopped before it sends, so the next one mustn't take its entry for a fresh edit.
    @Test func aStoppedFirstSyncStillCountsAsOne() throws {
        var (ahead, _, cloud) = oneBehind()
        cloud = [:]
        var joiner = SimulatedMac(records: [.phrase: ["edited": syncValue("its own")]])
        simulateSync(&joiner, cloud: &cloud, now: syncTime(400), stopAfter: 5)
        #expect(joiner.saved.base.syncedKinds == [.phrase])
        #expect(cloud.isEmpty)
        try joiner.relaunch()
        simulateSync(&joiner, cloud: &cloud, now: syncTime(450))
        #expect(cloud[SyncID(.phrase, "edited")]?.predatesSync == true)
        simulateSync(&ahead, cloud: &cloud, now: syncTime(500))
        simulateSync(&joiner, cloud: &cloud, now: syncTime(600))
        #expect(ahead.value(SyncID(.phrase, "edited")) == syncValue("new"))
        #expect(joiner.value(SyncID(.phrase, "edited")) == syncValue("new"))
    }

    @Test(arguments: [true, false])
    func aMacJoiningAfterAResetDoesntReplaceWhatTheOthersHad(joinerFirst: Bool) {
        var (ahead, _, cloud) = oneBehind()
        cloud = [:]
        var joiner = SimulatedMac(records: [.phrase: ["edited": syncValue("its own")]])
        if joinerFirst { simulateSync(&joiner, cloud: &cloud, now: syncTime(400)) }
        simulateSync(&ahead, cloud: &cloud, now: syncTime(500))
        simulateSync(&joiner, cloud: &cloud, now: syncTime(600))
        #expect(ahead.value(SyncID(.phrase, "edited")) == syncValue("new"))
        #expect(joiner.value(SyncID(.phrase, "edited")) == syncValue("new"))
        #expect(cloud[SyncID(.phrase, "edited")]?.value == syncValue("new"))
    }

    @Test func markersSentAgainAfterAResetArentHeld() {
        var (mac, cloud) = synced(12)
        remove(12, from: &mac)
        simulateSync(&mac, cloud: &cloud, now: now, confirmed: [.spelling])
        cloud = [:]
        let plan = simulateSync(&mac, cloud: &cloud, now: now).plan
        #expect(plan?.held.isEmpty == true)
        #expect(cloud.count == 13 && syncLive(cloud, .spelling).isEmpty)
    }

    /// A send lands without this Mac hearing, another Mac deletes the record, and the note of the send is gone. Sending it
    /// again under the same time would leave two Macs overwriting each other for good.
    @Test func aDeletedSendIsntSentAgainWhenItsNoteIsLost() {
        var cloud: [SyncID: SyncRecord] = [:]
        var mac = SimulatedMac(records: [.phrase: ["k": syncValue("mine")]])
        var other = SimulatedMac(records: [.phrase: [:]])
        simulateSync(&mac, cloud: &cloud, now: syncTime(100), stopAfter: 6)
        #expect(cloud[id]?.value == syncValue("mine"))
        simulateSync(&other, cloud: &cloud, now: syncTime(200))
        other.set(id, nil)
        simulateSync(&other, cloud: &cloud, now: syncTime(300))
        mac.saved.noticed = SyncNoticed(changes: mac.saved.noticed.changes)
        simulateSync(&mac, cloud: &cloud, now: syncTime(400))
        #expect(mac.value(id) == nil)
        #expect(cloud[id]?.value == nil)
        #expect(simulateSync(&other, cloud: &cloud, now: syncTime(500)).plan?.sends.isEmpty == true)
    }

    @Test func aRecordsHistoryIsCapped() {
        var cloud: [SyncID: SyncRecord] = [:]
        var mac = SimulatedMac(records: [.phrase: [:]])
        for round in 0..<40 {
            mac.set(id, syncValue("v\(round)"))
            simulateSync(&mac, cloud: &cloud, now: syncTime(Double(100 + round)))
        }
        #expect(cloud[id]?.history == (107..<139).map { syncTime(Double($0)) })
    }

    // MARK: Unknown kinds

    @Test func anUnknownKindIsKeptAndNeverTouched() {
        let future = SyncKind(rawValue: "future")
        let kept = SyncID(future, "old")
        let other = SyncID(future, "new")
        let base = SyncBase(entries: [kept: syncRecord("a", at: 1)], syncedKinds: [future])
        let remote = [other: syncRecord("b", at: 2)]

        let plan = SyncMerge.merge(base: base, local: [.phrase: .records([:])], noticed: SyncNoticed(), remote: remote, now: now)

        #expect(plan.writes.isEmpty && plan.sends.isEmpty && plan.held.isEmpty)
        #expect(plan.afterSending.base.entries == base.entries)
        #expect(plan.afterSending.base.syncedKinds == [future, .phrase])
    }

    // MARK: Changes during a run

    @Test func aPlanStopsApplyingWhenARecordItWritesHasChanged() {
        var (mac, cloud) = synced(3)
        syncElsewhere(&cloud, SyncID(.spelling, "s0"), "edited", at: 300)
        let plan = SyncMerge.merge(base: mac.saved.base, local: mac.local, noticed: mac.saved.noticed, remote: cloud, now: now)
        #expect(plan.stillApplies(to: mac.local))
        mac.set(SyncID(.spelling, "s1"), syncValue("typed meanwhile"))
        #expect(plan.stillApplies(to: mac.local))
        mac.set(SyncID(.spelling, "s0"), syncValue("typed meanwhile"))
        #expect(!plan.stillApplies(to: mac.local))
        mac.set(SyncID(.spelling, "s0"), syncValue("v0"))
        mac.unreadable = [.spelling]
        #expect(!plan.stillApplies(to: mac.local))
    }

    @Test func aPlanDoesntWriteIntoAKindThatHasLostRecords() {
        var (mac, cloud) = synced(12)
        for index in 0..<5 { syncElsewhere(&cloud, SyncID(.spelling, "new\(index)"), "added", at: 300) }
        let outcome = simulateSync(&mac, cloud: &cloud, now: now, beforeApplying: { self.remove(12, from: &$0) })
        #expect(outcome.end == .stale)
        #expect(simulateSync(&mac, cloud: &cloud, now: now).plan?.held == [.spelling: .manyDeletes])
        #expect(syncLive(cloud, .spelling).count == 17)
    }

    @Test func aSendIsRefusedWhenICloudMovedOnAndTheNextRunMerges() {
        var (mac, cloud) = synced(3)
        mac.set(SyncID(.spelling, "s0"), syncValue("here"))
        mac.notice(now: syncTime(300))
        let outcome = simulateSync(&mac, cloud: &cloud, now: now, beforeSending: { _, cloud in syncElsewhere(&cloud, SyncID(.spelling, "s0"), "there", at: 400) })
        #expect(outcome.end == .refused)
        simulateSync(&mac, cloud: &cloud, now: now)
        #expect(mac.value(SyncID(.spelling, "s0")) == syncValue("there"))
        #expect(cloud[SyncID(.spelling, "s0")]?.value == syncValue("there"))
    }
}

/// Stops one run after every step it takes and checks what the next run makes of it.
@Suite struct SyncCrashTests {
    private let added = SyncID(.spelling, "added-here")
    private let edited = SyncID(.spelling, "edited-here")
    private let removed = SyncID(.spelling, "removed-here")
    private let changedThere = SyncID(.spelling, "edited-there")
    private let gone = SyncID(.spelling, "removed-there")
    private let addedThere = SyncID(.spelling, "added-there")

    private var sent: [SyncID] { [added, edited, removed] }
    private var written: [SyncID] { [addedThere, changedThere, gone] }

    // Steps: 1 notice; 2, 3 save; 4-6 write (in ID order); 7, 8 save; 9-11 send (in ID order); 12, 13 save.
    private let baseAfterWritingStep = 7
    private let baseAfterSendingStep = 12

    private func writeStep(_ id: SyncID) -> Int { 4 + written.firstIndex(of: id)! }
    private func sendStep(_ id: SyncID) -> Int { 9 + sent.firstIndex(of: id)! }

    private func start() -> (mac: SimulatedMac, cloud: [SyncID: SyncRecord]) {
        var cloud: [SyncID: SyncRecord] = [:]
        for id in [edited, removed, changedThere, gone] { cloud[id] = syncRecord("base", at: 100) }
        var mac = SimulatedMac(records: [.spelling: [:]])
        simulateSync(&mac, cloud: &cloud, now: syncTime(200))
        mac.set(added, syncValue("new here"))
        mac.set(edited, syncValue("edit here"))
        mac.set(removed, nil)
        mac.notice(now: syncTime(500))
        syncElsewhere(&cloud, changedThere, "edit there", at: 600)
        syncElsewhere(&cloud, gone, nil, at: 600)
        syncElsewhere(&cloud, addedThere, "new there", at: 600)
        return (mac, cloud)
    }

    /// Stops a run after `steps`, lets `meanwhile` happen, then runs to the end after a relaunch.
    private func interrupted(after steps: Int, _ meanwhile: (inout SimulatedMac, inout [SyncID: SyncRecord]) -> Void) throws -> (SimulatedMac, [SyncID: SyncRecord]) {
        var (mac, cloud) = start()
        simulateSync(&mac, cloud: &cloud, now: syncTime(1000), stopAfter: steps)
        try mac.relaunch()
        meanwhile(&mac, &cloud)
        mac.notice(now: syncTime(1500))
        simulateSync(&mac, cloud: &cloud, now: syncTime(2000))
        #expect(mac.records[.spelling] == syncLive(cloud, .spelling), "stopped after \(steps)")
        #expect(mac.saved.base.entries == cloud, "stopped after \(steps)")
        #expect(mac.saved.noticed == SyncNoticed(), "stopped after \(steps)")
        return (mac, cloud)
    }

    @Test func theStepsAreAsNumbered() {
        var (mac, cloud) = start()
        let outcome = simulateSync(&mac, cloud: &cloud, now: syncTime(1000))
        #expect(outcome.steps == 13)
        #expect(outcome.plan?.writes.map(\.id) == written)
        #expect(outcome.plan?.sends.map(\.id) == sent)
    }

    @Test(arguments: 0...13)
    func everyChangeArrives(steps: Int) throws {
        let (mac, _) = try interrupted(after: steps) { _, _ in }
        #expect(mac.records[.spelling] == [added.key: syncValue("new here"), edited.key: syncValue("edit here"), changedThere.key: syncValue("edit there"), addedThere.key: syncValue("new there")])
    }

    @Test(arguments: 0...13)
    func aLaterEditOnAnotherMacWins(steps: Int) throws {
        let ids = sent + written
        let (mac, _) = try interrupted(after: steps) { _, cloud in
            for id in ids { syncElsewhere(&cloud, id, "later", at: 1200) }
        }
        for id in ids { #expect(mac.value(id) == syncValue("later"), "\(id.key)") }
    }

    @Test(arguments: 0...13)
    func aLaterEditHereWins(steps: Int) throws {
        let ids = sent + written
        let (mac, _) = try interrupted(after: steps) { mac, _ in
            for id in ids { mac.set(id, syncValue("later")) }
        }
        for id in ids { #expect(mac.value(id) == syncValue("later"), "\(id.key)") }
    }

    @Test(arguments: 0...13)
    func aLaterDeleteOnAnotherMacOfSomethingWrittenHereStays(steps: Int) throws {
        let (mac, cloud) = try interrupted(after: steps) { _, cloud in
            syncElsewhere(&cloud, changedThere, nil, at: 1200)
            syncElsewhere(&cloud, addedThere, nil, at: 1200)
        }
        for id in [changedThere, addedThere] { #expect(mac.value(id) == nil && cloud[id]?.value == nil, "\(id.key)") }
    }

    @Test(arguments: 0...13)
    func aLaterDeleteHereOfSomethingSentStays(steps: Int) throws {
        let (mac, cloud) = try interrupted(after: steps) { mac, _ in
            mac.set(added, nil)
            mac.set(edited, nil)
        }
        // Before the edit was sent, iCloud still holds what the delete was made against.
        for id in [added, edited] { #expect(mac.value(id) == nil && cloud[id]?.value == nil, "\(id.key)") }
    }

    /// The send lands, this Mac never hears, and the other Mac deletes the record. Its marker was made from what was sent, so
    /// the delete holds.
    @Test(arguments: 0...13)
    func aDeleteOnAnotherMacOfSomethingJustSentStays(steps: Int) throws {
        for id in [added, edited] where steps >= sendStep(id) {
            let (mac, cloud) = try interrupted(after: steps) { _, cloud in syncElsewhere(&cloud, id, nil, at: 1200) }
            #expect(mac.value(id) == nil && cloud[id]?.value == nil, "\(id.key)")
        }
    }

    @Test(arguments: 0...13)
    func anEditThenADeleteOnAnotherMacOfSomethingJustSentStays(steps: Int) throws {
        for id in [added, edited] where steps >= sendStep(id) {
            let (mac, cloud) = try interrupted(after: steps) { _, cloud in
                syncElsewhere(&cloud, id, "changed", at: 1100)
                syncElsewhere(&cloud, id, nil, at: 1200)
            }
            #expect(mac.value(id) == nil && cloud[id]?.value == nil, "\(id.key)")
        }
    }

    /// Once the edit has been sent, putting the old value back is a new edit, which beats the other Mac's delete. Before that
    /// it's no change at all.
    @Test(arguments: 0...13)
    func puttingTheOldValueBackAfterASendIsAnEdit(steps: Int) throws {
        let (mac, cloud) = try interrupted(after: steps) { mac, cloud in
            syncElsewhere(&cloud, edited, nil, at: 1200)
            mac.set(edited, syncValue("base"))
        }
        #expect(mac.value(edited) == (steps >= sendStep(edited) ? syncValue("base") : nil))
        #expect(cloud[edited]?.value == mac.value(edited))
    }

    /// The same, with iCloud reset before this Mac runs again. This Mac adds its copy back, and the other one's marker, made
    /// from it, goes over that again.
    @Test(arguments: 0...13)
    func aDeleteOfSomethingJustSentStaysThroughAReset(steps: Int) throws {
        for id in [added, edited] where steps >= sendStep(id) {
            let (mac, cloud) = try interrupted(after: steps) { mac, cloud in
                var other = SimulatedMac(records: [.spelling: [:]])
                simulateSync(&other, cloud: &cloud, now: syncTime(1100))
                other.set(id, nil)
                simulateSync(&other, cloud: &cloud, now: syncTime(1200))
                cloud = [:]
                simulateSync(&mac, cloud: &cloud, now: syncTime(1300))
                simulateSync(&other, cloud: &cloud, now: syncTime(1400))
            }
            #expect(mac.value(id) == nil && cloud[id]?.value == nil, "\(id.key)")
        }
    }

    /// The case `SyncPlan` says can't be closed: deleted by hand.
    @Test(arguments: 0...13)
    func aDeleteHereOfSomethingJustWrittenComesBackOnlyBeforeTheBaseIsSaved(steps: Int) throws {
        for id in [addedThere, changedThere] where steps >= writeStep(id) {
            let (mac, _) = try interrupted(after: steps) { mac, _ in mac.set(id, nil) }
            #expect((mac.value(id) != nil) == (steps < baseAfterWritingStep), "\(id.key)")
        }
    }

    /// The same case the other way round: put back by hand after a delete was written.
    @Test(arguments: 0...13)
    func aRecordPutBackAfterAWrittenDeleteIsLostOnlyBeforeTheBaseIsSaved(steps: Int) throws {
        guard steps >= writeStep(gone) else { return }
        let (mac, _) = try interrupted(after: steps) { mac, _ in mac.set(gone, syncValue("base")) }
        #expect((mac.value(gone) == nil) == (steps < baseAfterWritingStep))
    }

    @Test(arguments: 0...13)
    func aDeleteOnAnotherMacStaysWhenTheNextRunStopsToo(steps: Int) throws {
        // The first run stops with all three writes made and the base not saved.
        let (mac, cloud) = try interrupted(after: 6) { mac, cloud in
            syncElsewhere(&cloud, changedThere, nil, at: 1200)
            syncElsewhere(&cloud, addedThere, nil, at: 1200)
            mac.notice(now: syncTime(1300))
            simulateSync(&mac, cloud: &cloud, now: syncTime(1400), stopAfter: steps)
        }
        for id in [changedThere, addedThere] { #expect(mac.value(id) == nil && cloud[id]?.value == nil, "\(id.key)") }
    }

    @Test func aWriteStaysNotedWhileItsKindIsHeld() throws {
        var cloud: [SyncID: SyncRecord] = [:]
        for index in 0..<12 { cloud[SyncID(.spelling, "s\(index)")] = syncRecord("v\(index)", at: 100) }
        var mac = SimulatedMac(records: [.spelling: [:]])
        simulateSync(&mac, cloud: &cloud, now: syncTime(200))
        let new = SyncID(.spelling, "new")
        syncElsewhere(&cloud, new, "added there", at: 600)
        simulateSync(&mac, cloud: &cloud, now: syncTime(1000), stopAfter: 4)
        let whole = mac.records
        mac.records[.spelling] = [:]
        #expect(simulateSync(&mac, cloud: &cloud, now: syncTime(1100)).plan?.held == [.spelling: .manyDeletes])
        try mac.relaunch()
        mac.records = whole
        syncElsewhere(&cloud, new, nil, at: 1150)
        simulateSync(&mac, cloud: &cloud, now: syncTime(1200))
        #expect(mac.value(new) == nil && cloud[new]?.value == nil)
    }

    @Test func aWriteStaysNotedWhileItsKindCantBeRead() throws {
        var (mac, cloud) = start()
        simulateSync(&mac, cloud: &cloud, now: syncTime(1000), stopAfter: 6)
        mac.unreadable = [.spelling]
        simulateSync(&mac, cloud: &cloud, now: syncTime(1100))
        try mac.relaunch()
        mac.unreadable = []
        syncElsewhere(&cloud, addedThere, nil, at: 1150)
        simulateSync(&mac, cloud: &cloud, now: syncTime(1200))
        #expect(mac.value(addedThere) == nil && cloud[addedThere]?.value == nil)
    }
}

@Suite struct SyncStorageTests {
    private let base = SyncBase(
        entries: [SyncID(.phrase, "k"): syncRecord("a", at: 12.3456789, after: [1.5, 2.25]), SyncID(SyncKind(rawValue: "future"), "x"): syncRecord(nil, at: 2)], syncedKinds: [.phrase])

    @Test func theBaseRoundTrips() throws {
        #expect(SyncBase.decode(try base.encoded()) == .usable(base))
        #expect(try base.encoded() == base.encoded())
    }

    @Test func noticedChangesRoundTripWithAnUnfinishedRun() throws {
        let local: SyncLocalState = [.phrase: .records(["mine": syncValue("m")])]
        let noticed = SyncMerge.notice(base: SyncBase(), local: local, earlier: SyncNoticed(), now: syncTime(5))
        let remote = [SyncID(.phrase, "theirs"): syncRecord("t", at: 1)]
        let plan = SyncMerge.merge(base: SyncBase(), local: local, noticed: noticed, remote: remote, now: syncTime(10))
        for saved in [noticed, plan.beforeWriting.noticed, plan.afterWriting.noticed] {
            #expect(SyncNoticed.decode(try saved.encoded()) == .usable(saved))
        }
        #expect(plan.beforeWriting.noticed != plan.afterWriting.noticed)
    }

    @Test func aMarkerRoundTripsInAnUnfinishedRun() throws {
        let id = SyncID(.phrase, "k")
        let base = SyncBase(entries: [id: syncRecord("a", at: 1)], syncedKinds: [.phrase])
        let plan = SyncMerge.merge(base: base, local: [.phrase: .records([:])], noticed: SyncNoticed(), remote: base.entries, now: syncTime(10))
        let saved = plan.beforeWriting.noticed
        #expect(SyncNoticed.decode(try saved.encoded()) == .usable(saved))
    }

    @Test func aNewerVersionIsReportedAsSuch() {
        let data = Data(#"{"version":2,"somethingElse":true}"#.utf8)
        #expect(SyncBase.decode(data) == .newerVersion(2))
        #expect(SyncNoticed.decode(data) == .newerVersion(2))
    }

    @Test(arguments: [
        "", "{}", "[]", "not json", #"{"version":0,"entries":[],"syncedKinds":[],"changes":[],"writing":[],"sending":[]}"#, #"{"version":1}"#,
        #"{"entries":[],"syncedKinds":[],"changes":[],"writing":[],"sending":[]}"#,
    ])
    func damagedDataIsUnreadableNotEmpty(text: String) {
        #expect(SyncBase.decode(Data(text.utf8)) == .unreadable)
        #expect(SyncNoticed.decode(Data(text.utf8)) == .unreadable)
    }

    @Test func aRepeatedIDIsUnreadable() throws {
        let row = #"{"id":{"kind":"phrase","key":"k"},"record":{"value":{"bytes":"YQ=="},"editedAt":1,"history":[],"predatesSync":false}}"#
        let once = Data(#"{"version":1,"syncedKinds":[],"entries":[\#(row)]}"#.utf8)
        let twice = Data(#"{"version":1,"syncedKinds":[],"entries":[\#(row),\#(row)]}"#.utf8)
        guard case .usable = SyncBase.decode(once) else {
            Issue.record("a single row should read")
            return
        }
        #expect(SyncBase.decode(twice) == .unreadable)
    }
}
