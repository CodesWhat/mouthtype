import Foundation
@testable import MouthtypeCore

func syncValue(_ text: String) -> SyncValue { SyncValue(Data(text.utf8)) }

func syncTime(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

/// A record another Mac made. `at` is in milliseconds. `edit` is what made the value, if that isn't the whole version.
func syncRecord(_ text: String?, at: Int64, _ version: [String: Int64], edit: [String: Int64]? = nil) -> SyncRecord {
    SyncRecord(text.map(syncValue), editedAt: at, edit: SyncVersion(edit ?? version), version: SyncVersion(version))
}

/// The records iCloud holds that aren't delete markers.
func syncLive(_ cloud: [SyncID: SyncRecord], _ kind: SyncKind) -> [String: SyncValue] {
    Dictionary(uniqueKeysWithValues: cloud.compactMap { id, record in id.kind == kind ? record.value.map { (id.key, $0) } : nil })
}

/// A Mac in memory: what's in its local files and what sync has saved.
struct SimulatedMac {
    var records: [SyncKind: [String: SyncValue]]
    var unreadable: Set<SyncKind> = []
    var memory: SyncMemory
    var clockOffset: TimeInterval = 0

    init(_ name: String, records: [SyncKind: [String: SyncValue]] = [.phrase: [:]]) {
        self.records = records
        memory = SyncMemory(macID: name)
    }

    var local: SyncLocalState {
        var state: SyncLocalState = [:]
        for (kind, records) in records { state[kind] = unreadable.contains(kind) ? .unreadable : .records(records) }
        return state
    }

    func value(_ id: SyncID) -> SyncValue? { records[id.kind]?[id.key] }

    mutating func set(_ id: SyncID, _ value: SyncValue?) { records[id.kind]?[id.key] = value }

    mutating func notice(now: Date) { memory = memory.noticing(local, now: now.addingTimeInterval(clockOffset)) }

    /// The user changes a record and it's noticed there and then.
    mutating func type(_ id: SyncID, _ text: String?, at seconds: Double) {
        set(id, text.map(syncValue))
        notice(now: syncTime(seconds))
    }

    func plan(_ cloud: [SyncID: SyncRecord], now: Date, approved: Set<SyncID> = []) -> SyncPlan {
        SyncMerge.merge(memory: memory, local: local, remote: cloud, now: now.addingTimeInterval(clockOffset), approved: approved)
    }

    /// Everything saved goes through its file format and back.
    mutating func relaunch() {
        guard let data = try? memory.encoded(), case .usable(let saved) = SyncMemory.decode(data), saved == memory else { preconditionFailure("memory doesn't round trip") }
        memory = saved
    }
}

enum SimulatedAnswer { case saved, replyLost, failed }

struct SimulatedOutcome {
    enum End { case finished, stopped, stale }
    var end: End
    var plan: SyncPlan
    var steps: Int
    var refused: Int
    /// Writes made that the run didn't get to save, with what each replaced.
    var unsaved: [(id: SyncID, replaced: SyncValue?, written: SyncValue?)]
}

/// One run, following the order `SyncPlan` documents. The fetch comes first and each save is checked against iCloud as it is
/// then. Every save, record written and record sent is a step, and the app dies once it has taken `stopAfter` of them.
/// A store that doesn't take a write (`takes` is false) keeps what it had.
@discardableResult
func simulateSync(
    _ mac: inout SimulatedMac, cloud: inout [SyncID: SyncRecord], now: Date, approved: Set<SyncID> = [], stopAfter: Int? = nil,
    answer: (SyncID) -> SimulatedAnswer = { _ in .saved }, takes: (SyncID) -> Bool = { _ in true }, beforeApplying: (inout SimulatedMac) -> Void = { _ in },
    beforeSending: (inout SimulatedMac, inout [SyncID: SyncRecord]) -> Void = { _, _ in }
) -> SimulatedOutcome {
    var steps = 0
    var refused = 0
    var unsaved: [(id: SyncID, replaced: SyncValue?, written: SyncValue?)] = []
    let plan = mac.plan(cloud, now: now, approved: approved)
    func step() -> Bool {
        if steps == stopAfter { return false }
        steps += 1
        return true
    }
    func end(_ end: SimulatedOutcome.End) -> SimulatedOutcome { SimulatedOutcome(end: end, plan: plan, steps: steps, refused: refused, unsaved: unsaved) }

    guard step() else { return end(.stopped) }
    mac.memory = plan.beforeWriting
    beforeApplying(&mac)
    guard plan.stillApplies(to: mac.local) else {
        guard step() else { return end(.stopped) }
        mac.memory = plan.dropped(mac.local, now: now.addingTimeInterval(mac.clockOffset))
        return end(.stale)
    }
    var verified: Set<SyncID> = []
    for write in plan.writes {
        guard step() else { return end(.stopped) }
        guard takes(write.id) else { continue }
        unsaved.append((write.id, mac.value(write.id), write.value))
        mac.set(write.id, write.value)
        verified.insert(write.id)
    }
    guard step() else { return end(.stopped) }
    mac.memory = plan.afterWriting(verified: verified)
    unsaved = []
    beforeSending(&mac, &cloud)
    var accepted: Set<SyncID> = []
    for send in plan.sends {
        guard step() else { return end(.stopped) }
        let reply = answer(send.id)
        guard reply != .failed, cloud[send.id] == send.expected else {
            refused += 1
            continue
        }
        cloud[send.id] = send.record
        if reply == .saved { accepted.insert(send.id) }
    }
    guard step() else { return end(.stopped) }
    mac.memory = plan.afterSending(accepted: accepted, to: mac.memory)
    return end(.finished)
}

/// Everyone syncs, in order, until a whole round changes nothing. False if that takes too many rounds.
func syncUntilSettled(_ macs: inout [SimulatedMac], cloud: inout [SyncID: SyncRecord], at seconds: Double, approved: Set<SyncID> = []) -> Bool {
    for round in 0..<8 {
        var isQuiet = true
        for index in macs.indices {
            macs[index].relaunch()
            let before = macs[index].memory
            let outcome = simulateSync(&macs[index], cloud: &cloud, now: syncTime(seconds + Double(round * macs.count + index)), approved: approved)
            if outcome.end != .finished || !outcome.plan.writes.isEmpty || !outcome.plan.sends.isEmpty || macs[index].memory != before { isQuiet = false }
        }
        if isQuiet { return true }
    }
    return false
}
