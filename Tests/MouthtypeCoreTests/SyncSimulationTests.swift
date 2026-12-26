import Foundation
import Testing
@testable import MouthtypeCore

private struct SyncRandom: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// How often the runs reached the situations they're there for.
private struct SyncCoverage {
    var stopped = 0
    var stale = 0
    var refused = 0
    var manyDeletes = 0
    var unreadable = 0
    var resets = 0
    var newestChecked = 0
}

/// Two or three Macs and one iCloud doing random things, from one seed. Everything is walked in sorted order, so a seed
/// replays exactly.
private struct SyncWorld {
    static let future = SyncKind(rawValue: "future")
    static let keyCounts: [(SyncKind, Int)] = [(future, 3), (.phrase, 4), (.spelling, 14)]

    var random: SyncRandom
    var macs: [SimulatedMac] = []
    var cloud: [SyncID: SyncRecord] = [:]
    var time = 1000.0
    var written: [SyncID: Set<SyncValue>] = [:]
    /// The latest edit of each record that must still be there at the end. A later delete, or an edit whose time can't be
    /// trusted, takes the record out.
    var newest: [SyncID: SyncValue] = [:]
    var values = 0
    let accurateClocks: Bool
    /// Nobody deletes anything in these worlds, so nothing may ever be deleted: not by a reset or anything else.
    let deletesNothing: Bool
    var coverage = SyncCoverage()
    var failure: String?

    init(seed: UInt64) {
        random = SyncRandom(state: seed)
        accurateClocks = seed % 4 < 2
        deletesNothing = seed % 3 == 0
        let count = 2 + Int(seed % 2)
        for index in 0..<count {
            let isOld = seed % 5 == 0 && index == count - 1
            var mac = SimulatedMac(records: [.phrase: [:], .spelling: [:]])
            if !isOld { mac.records[Self.future] = [:] }
            if !accurateClocks { mac.clockOffset = Double.random(in: -3000...3000, using: &random) }
            macs.append(mac)
        }
        for index in macs.indices {
            for id in ids(for: index) where chance(index == 0 && id.kind == .spelling ? 90 : 35) {
                time += 0.001
                edit(index, id, newValue(), trusted: false)
            }
        }
    }

    var now: Date { syncTime(time) }

    mutating func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &random) < percent }

    func ids(for index: Int) -> [SyncID] {
        Self.keyCounts.filter { macs[index].records[$0.0] != nil }.flatMap { kind, count in (0..<count).map { SyncID(kind, "k\($0)") } }
    }

    mutating func newValue() -> SyncValue {
        values += 1
        return syncValue("v\(values)")
    }

    mutating func edit(_ index: Int, _ id: SyncID, _ value: SyncValue?, trusted: Bool) {
        macs[index].set(id, value)
        if let value {
            written[id, default: []].insert(value)
            newest[id] = trusted && accurateClocks ? value : nil
        } else {
            newest[id] = nil
        }
        if accurateClocks || chance(60) { macs[index].notice(now: now) }
    }

    /// One change by the person at Mac `index`, if the file can be read.
    mutating func randomEdit(_ index: Int) {
        let id = ids(for: index).randomElement(using: &random)!
        guard !macs[index].unreadable.contains(id.kind) else { return }
        let trusted = macs[index].saved.base.syncedKinds.contains(id.kind)
        if !deletesNothing, macs[index].value(id) != nil, chance(35) {
            edit(index, id, nil, trusted: trusted)
        } else if !accurateClocks, chance(20), let old = written[id]?.sorted(by: { $0.bytes.lexicographicallyPrecedes($1.bytes) }).randomElement(using: &random) {
            // Putting an old value back, which comparing can't tell from no change.
            edit(index, id, old, trusted: false)
        } else {
            edit(index, id, newValue(), trusted: trusted)
        }
    }

    mutating func sync(_ index: Int, mayInterleave: Bool) {
        time += 1
        let stopAfter = chance(25) ? Int.random(in: 0..<30, using: &random) : nil
        let confirmed: Set<SyncKind> = chance(10) ? [.phrase, .spelling, Self.future] : []
        let editsBeforeApplying = mayInterleave && chance(10)
        let editsBeforeSending = mayInterleave && chance(10)
        let other = mayInterleave && macs.count > 1 && chance(15) ? (index + Int.random(in: 1..<macs.count, using: &random)) % macs.count : nil

        var mac = macs[index]
        var shared = cloud
        let outcome = simulateSync(
            &mac, cloud: &shared, now: now, confirmed: confirmed, stopAfter: stopAfter,
            beforeApplying: { mac in
                if editsBeforeApplying { self.midRunEdit(index, &mac) }
            },
            beforeSending: { mac, cloudNow in
                if editsBeforeSending { self.midRunEdit(index, &mac) }
                if let other {
                    self.cloud = cloudNow
                    self.sync(other, mayInterleave: false)
                    cloudNow = self.cloud
                }
            })
        macs[index] = mac
        cloud = shared
        // The next launch, or the notice that follows every run.
        macs[index].notice(now: now)

        switch outcome.end {
        case .finished: break
        case .stopped: coverage.stopped += 1
        case .stale: coverage.stale += 1
        case .refused: coverage.refused += 1
        }
        coverage.manyDeletes += outcome.plan?.held.values.count { $0 == .manyDeletes } ?? 0
        coverage.unreadable += outcome.plan?.held.values.count { $0 == .unreadable } ?? 0
        if let plan = outcome.plan, macs[index].records[Self.future] == nil, (plan.writes.map(\.id) + plan.sends.map(\.id)).contains(where: { $0.kind == Self.future }) {
            failure = "a Mac that doesn't know a kind changed it"
        }
        checkNothingWasDeleted(outcome.plan)
        checkNothingWasInvented()
    }

    mutating func checkNothingWasDeleted(_ plan: SyncPlan?) {
        guard deletesNothing, let plan else { return }
        if plan.writes.contains(where: { $0.value == nil }) || plan.sends.contains(where: { $0.record.value == nil }) { failure = "a delete nobody made" }
    }

    /// iCloud loses some of its records, or all of them.
    mutating func reset() {
        coverage.resets += 1
        let all = chance(30)
        for id in cloud.keys.sorted() where all || chance(40) { cloud[id] = nil }
    }

    /// An edit while a run is under way. It isn't noticed until the run ends.
    private mutating func midRunEdit(_ index: Int, _ mac: inout SimulatedMac) {
        let id = ids(for: index).randomElement(using: &random)!
        guard !mac.unreadable.contains(id.kind) else { return }
        time += 1
        let value = newValue()
        let trusted = accurateClocks && mac.saved.base.syncedKinds.contains(id.kind)
        mac.set(id, value)
        written[id, default: []].insert(value)
        newest[id] = trusted ? value : nil
    }

    mutating func step() throws {
        time += Double.random(in: 1...50, using: &random)
        let index = Int.random(in: macs.indices, using: &random)
        switch Int.random(in: 0..<103, using: &random) {
        case 0..<40: randomEdit(index)
        case 40..<80: sync(index, mayInterleave: true)
        case 80..<88: try macs[index].relaunch()
        case 88..<94:
            let kind = chance(70) ? SyncKind.spelling : .phrase
            if macs[index].unreadable.remove(kind) == nil, chance(50) { macs[index].unreadable.insert(kind) }
        case 94..<97:
            guard !deletesNothing, !macs[index].unreadable.contains(.spelling) else { return }
            for id in ids(for: index) where id.kind == .spelling { newest[id] = nil }
            macs[index].records[.spelling] = [:]
            macs[index].notice(now: now)
        case 97..<100: macs[index].notice(now: now)
        default: reset()
        }
    }

    /// Every file readable again, every emptied list confirmed, then everyone syncs twice.
    mutating func settle() throws {
        for index in macs.indices {
            macs[index].unreadable = []
            time += 0.001
            macs[index].notice(now: now)
        }
        for _ in 0..<2 {
            for index in macs.indices.shuffled(using: &random) {
                time += 1
                try macs[index].relaunch()
                let outcome = simulateSync(&macs[index], cloud: &cloud, now: now, confirmed: [.phrase, .spelling, Self.future])
                if outcome.end != .finished { failure = "a run with nothing in its way didn't finish" }
                checkNothingWasDeleted(outcome.plan)
            }
        }
    }

    mutating func checkNothingWasInvented() {
        for (id, record) in cloud {
            if let value = record.value, written[id]?.contains(value) != true { failure = "iCloud holds a value nobody wrote at \(id)" }
        }
        for mac in macs {
            for (kind, records) in mac.records {
                for (key, value) in records where written[SyncID(kind, key)]?.contains(value) != true { failure = "a Mac holds a value nobody wrote at \(kind.rawValue) \(key)" }
            }
        }
    }

    mutating func checkSettled() {
        checkNothingWasInvented()
        for (index, mac) in macs.enumerated() {
            for (kind, records) in mac.records {
                if records != syncLive(cloud, kind) { failure = "Mac \(index) and iCloud differ in \(kind.rawValue)" }
            }
            let plan = SyncMerge.merge(base: mac.saved.base, local: mac.local, noticed: mac.saved.noticed, remote: cloud, now: now.addingTimeInterval(mac.clockOffset))
            if !plan.writes.isEmpty || !plan.sends.isEmpty { failure = "Mac \(index) still has work after settling" }
        }
        for (id, value) in newest where cloud[id]?.value != value { failure = "the newest edit of \(id.kind.rawValue) \(id.key) was lost" }
        coverage.newestChecked += newest.count
        if deletesNothing {
            for id in written.keys.sorted() where cloud[id]?.value == nil { failure = "\(id.kind.rawValue) \(id.key) was lost though nobody deleted it" }
        }
    }
}

@Suite struct SyncSimulationTests {
    @Test func macsEndUpTheSame() throws {
        var total = SyncCoverage()
        for seed in UInt64(0)..<600 {
            var world = SyncWorld(seed: seed)
            for _ in 0..<70 where world.failure == nil { try world.step() }
            if world.failure == nil { try world.settle() }
            if world.failure == nil { world.checkSettled() }
            if let failure = world.failure {
                Issue.record("seed \(seed): \(failure)")
                return
            }
            total.stopped += world.coverage.stopped
            total.stale += world.coverage.stale
            total.refused += world.coverage.refused
            total.manyDeletes += world.coverage.manyDeletes
            total.unreadable += world.coverage.unreadable
            total.resets += world.coverage.resets
            total.newestChecked += world.coverage.newestChecked
        }
        #expect(total.stopped > 100 && total.stale > 20 && total.refused > 20, "\(total)")
        #expect(total.manyDeletes > 20 && total.unreadable > 100 && total.newestChecked > 500 && total.resets > 500, "\(total)")
    }
}
