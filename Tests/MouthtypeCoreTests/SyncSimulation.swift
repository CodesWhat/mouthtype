import Foundation
@testable import MouthtypeCore

func syncValue(_ text: String) -> SyncValue { SyncValue(Data(text.utf8)) }

func syncTime(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

func syncRecord(_ text: String?, at seconds: Double, after history: [Double] = []) -> SyncRecord {
    SyncRecord(text.map(syncValue), editedAt: syncTime(seconds), history: history.map(syncTime))
}

/// Another Mac changes a record in iCloud, having seen what's there. A nil value deletes it.
func syncElsewhere(_ cloud: inout [SyncID: SyncRecord], _ id: SyncID, _ text: String?, at seconds: Double) {
    let history = cloud[id].map { $0.history + [$0.editedAt] } ?? []
    cloud[id] = SyncRecord(text.map(syncValue), editedAt: syncTime(seconds), history: history)
}

/// The records iCloud holds that aren't delete markers.
func syncLive(_ cloud: [SyncID: SyncRecord], _ kind: SyncKind) -> [String: SyncValue] {
    Dictionary(uniqueKeysWithValues: cloud.compactMap { id, record in id.kind == kind ? record.value.map { (id.key, $0) } : nil })
}

/// A Mac in memory: what's in its local files and what sync has saved.
struct SimulatedMac {
    var records: [SyncKind: [String: SyncValue]]
    var unreadable: Set<SyncKind> = []
    var saved = SyncMemory()
    var clockOffset: TimeInterval = 0

    var local: SyncLocalState {
        var state: SyncLocalState = [:]
        for (kind, records) in records { state[kind] = unreadable.contains(kind) ? .unreadable : .records(records) }
        return state
    }

    func value(_ id: SyncID) -> SyncValue? { records[id.kind]?[id.key] }

    mutating func set(_ id: SyncID, _ value: SyncValue?) { records[id.kind]?[id.key] = value }

    mutating func notice(now: Date) {
        saved.noticed = SyncMerge.notice(base: saved.base, local: local, earlier: saved.noticed, now: now.addingTimeInterval(clockOffset))
    }

    /// Everything saved goes through its file format and back.
    mutating func relaunch() throws {
        guard case .usable(let base) = SyncBase.decode(try saved.base.encoded()), case .usable(let noticed) = SyncNoticed.decode(try saved.noticed.encoded()) else {
            throw SimulationError.unreadableSave
        }
        saved = SyncMemory(base: base, noticed: noticed)
    }
}

enum SimulationError: Error { case unreadableSave }

struct SimulatedOutcome {
    enum End { case finished, stopped, stale, refused }
    var end: End
    var plan: SyncPlan?
    var steps: Int
}

/// One run, following the order `SyncPlan` documents. Every save, record written and record sent is a step, and the app dies
/// once it has taken `stopAfter` of them.
@discardableResult
func simulateSync(
    _ mac: inout SimulatedMac, cloud: inout [SyncID: SyncRecord], now: Date, confirmed: Set<SyncKind> = [], stopAfter: Int? = nil,
    beforeApplying: (inout SimulatedMac) -> Void = { _ in }, beforeSending: (inout SimulatedMac, inout [SyncID: SyncRecord]) -> Void = { _, _ in }
) -> SimulatedOutcome {
    var steps = 0
    var plan: SyncPlan?
    func step() -> Bool {
        if steps == stopAfter { return false }
        steps += 1
        return true
    }
    func save(_ memory: SyncMemory) -> Bool {
        guard step() else { return false }
        mac.saved.base = memory.base
        guard step() else { return false }
        mac.saved.noticed = memory.noticed
        return true
    }
    func end(_ end: SimulatedOutcome.End) -> SimulatedOutcome { SimulatedOutcome(end: end, plan: plan, steps: steps) }

    guard step() else { return end(.stopped) }
    mac.notice(now: now)
    let made = SyncMerge.merge(
        base: mac.saved.base, local: mac.local, noticed: mac.saved.noticed, remote: cloud, now: now.addingTimeInterval(mac.clockOffset), confirmedDeletes: confirmed)
    plan = made
    guard save(made.beforeWriting) else { return end(.stopped) }
    beforeApplying(&mac)
    guard made.stillApplies(to: mac.local) else { return end(.stale) }
    for write in made.writes {
        guard step() else { return end(.stopped) }
        mac.set(write.id, write.value)
    }
    guard save(made.afterWriting) else { return end(.stopped) }
    beforeSending(&mac, &cloud)
    for send in made.sends {
        guard step() else { return end(.stopped) }
        guard cloud[send.id] == send.expected else { return end(.refused) }
        cloud[send.id] = send.record
    }
    guard save(made.afterSending) else { return end(.stopped) }
    return end(.finished)
}
