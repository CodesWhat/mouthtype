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

/// One change a user made, and every value of that record their Mac's store had held by then.
private struct SyncAction {
    var mac: Int
    var id: SyncID
    /// Nil is a delete.
    var value: SyncValue?
    var saw: Set<SyncValue>
    /// When, or minus infinity for an entry that's on its Mac before the first sync.
    var at: Double
    /// Its Mac was restored to a backup from before it.
    var isUndone = false
}

/// Some Macs and one iCloud doing random things, from one seed. Everything is walked in sorted order, so a seed replays
/// exactly.
private struct SyncWorld {
    static let future = SyncKind(rawValue: "future")
    static let keyCounts: [(SyncKind, Int)] = [(future, 3), (.phrase, 4), (.spelling, 14)]
    static let everything = Set(keyCounts.flatMap { kind, count in (0..<count).map { SyncID(kind, "k\($0)") } })

    var random: SyncRandom
    var macs: [SimulatedMac] = []
    var backups: [Int: (mac: SimulatedMac, had: [SyncID: Set<SyncValue>], actions: Int)] = [:]
    var cloud: [SyncID: SyncRecord] = [:]
    var time = 1000.0
    var serial = 0
    let accurateClocks: Bool
    /// Nobody deletes anything in these worlds, so nothing may ever be deleted: not by a reset or anything else.
    let deletesNothing: Bool
    /// How often the runs reached the situations they're there for.
    var seen: [String: Int] = [:]
    var failure: String?

    // What the users did, kept apart from the merge.

    var actions: [SyncAction] = []
    /// Everything each Mac's store has held.
    var had: [[SyncID: Set<SyncValue>]] = []
    /// Every value anyone has put anywhere, undone or not.
    var typed: [SyncID: Set<SyncValue>] = [:]

    // When a case that's allowed to break a check has happened.

    /// Records the design's one open case, or a counter used twice, has happened to.
    var excused: [SyncID: String] = [:]
    /// Values that may come back after someone replaced them, and why.
    var mayReturn: [SyncValue: String] = [:]
    /// Writes a Mac made and didn't get to save.
    var unsaved: [[SyncID: (replaced: SyncValue?, written: SyncValue?)]] = []
    var counters: [String: [SyncID: Int64]] = [:]

    init(seed: UInt64) {
        random = SyncRandom(state: seed)
        accurateClocks = seed % 4 < 2
        deletesNothing = seed % 3 == 0
        let count = 2 + Int(seed % 2)
        for index in 0..<count { addMac(isOld: seed % 5 == 0 && index == count - 1, percent: index == 0 ? 80 : 30) }
    }

    var now: Date { syncTime(time) }

    mutating func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &random) < percent }

    mutating func count(_ what: String, _ times: Int = 1) { seen[what, default: 0] += times }

    mutating func fail(_ what: String) { failure = failure ?? what }

    func ids(_ mac: SimulatedMac) -> [SyncID] {
        Self.keyCounts.filter { mac.records[$0.0] != nil }.flatMap { kind, count in (0..<count).map { SyncID(kind, "k\($0)") } }
    }

    mutating func newValue() -> SyncValue {
        serial += 1
        return syncValue("v\(serial)")
    }

    mutating func addMac(isOld: Bool, percent: Int) {
        serial += 1
        var mac = SimulatedMac("mac\(serial)", records: [.phrase: [:], .spelling: [:]])
        if !isOld { mac.records[Self.future] = [:] }
        if !accurateClocks { mac.clockOffset = Double.random(in: -3000...3000, using: &random) }
        had.append([:])
        unsaved.append([:])
        for id in ids(mac) where chance(percent) {
            time += 0.001
            userSets(macs.count, &mac, id, newValue())
        }
        macs.append(mac)
    }

    /// Records the change and makes it.
    mutating func userSets(_ index: Int, _ mac: inout SimulatedMac, _ id: SyncID, _ value: SyncValue?) {
        guard mac.value(id) != value else { return }
        if let note = unsaved[index][id], mac.value(id) == note.written {
            if value == nil || value == note.replaced || value == note.written {
                excused[id] = "changed back after an unsaved write"
            } else {
                // A third value is noticed, but not as made after seeing what was written: it may not have been. So deleting it
                // lets that back, and a wrong clock can put that ahead of it. With right clocks the third value still wins.
                if let written = note.written { mayReturn[written] = "typed over an unsaved write, then removed" }
                if !accurateClocks { excused[id] = "typed over an unsaved write with a clock wrong" }
            }
        }
        unsaved[index][id] = nil
        let isFirstSync = !mac.memory.joinedKinds.contains(id.kind) && mac.memory.entries[id] == nil && mac.memory.writing[id] == nil
        actions.append(SyncAction(mac: index, id: id, value: value, saw: had[index][id] ?? [], at: isFirstSync ? -.infinity : time))
        // A change before this Mac's first sync, its memory gone to a restore or never there, can't be told to anyone: a first
        // sync only adds.
        if isFirstSync { for old in had[index][id] ?? [] where old != value { mayReturn[old] = "changed before its first sync" } }
        if let value {
            if typed[id, default: []].insert(value).inserted == false { mayReturn[value] = "typed again" }
            had[index][id, default: []].insert(value)
        }
        mac.set(id, value)
    }

    mutating func observe(_ index: Int, _ mac: SimulatedMac) {
        for (kind, records) in mac.records {
            for (key, value) in records { had[index][SyncID(kind, key), default: []].insert(value) }
        }
    }

    /// Flags a counter this Mac has handed out before for the same record, which only a backup and a wrong clock can do.
    mutating func watchCounters(_ mac: SimulatedMac, since before: SyncMemory, _ cloudBefore: [SyncID: SyncRecord]) {
        let name = mac.memory.macID
        for (id, entry) in mac.memory.entries {
            guard let counter = entry.record.version.counters[name], counter != before.entries[id]?.record.version.counters[name],
                counter != before.writing[id]?.entry.record.version.counters[name], entry.record != cloudBefore[id]
            else { continue }
            if let last = counters[name]?[id], counter <= last { excused[id] = "counter used twice" }
            counters[name, default: [:]][id] = max(counter, counters[name]?[id] ?? counter)
        }
    }

    /// Flags a conflict between two records that had each seen the other's value, which versions can't put in order. One Mac
    /// kept one of them and another kept the other, after it had met a delete of the first.
    mutating func watchConflicts(_ before: SyncMemory, _ plan: SyncPlan) {
        for send in plan.sends {
            guard let theirs = send.expected else { continue }
            for mine in [before.entries[send.id]?.record, before.writing[send.id]?.entry.record].compactMap({ $0 })
            where !mine.version.covers(theirs.version) && !theirs.version.covers(mine.version) && mine.version.covers(theirs.edit) && theirs.version.covers(mine.edit) {
                excused[send.id] = "each record had seen the other's value"
            }
        }
    }

    /// The app notices what's changed, as it does on launch and after a run.
    mutating func notice(_ index: Int) {
        let before = macs[index].memory
        macs[index].notice(now: now)
        unsaved[index] = unsaved[index].filter { macs[index].unreadable.contains($0.key.kind) }
        watchCounters(macs[index], since: before, cloud)
    }

    /// One change by the person at Mac `index`, if the file can be read.
    mutating func randomEdit(_ index: Int, _ mac: inout SimulatedMac) {
        let id = ids(mac).randomElement(using: &random)!
        guard !mac.unreadable.contains(id.kind) else { return }
        time += 0.001
        let elsewhere = macs.randomElement(using: &random)!.value(id)
        if !deletesNothing, mac.value(id) != nil, chance(35) {
            userSets(index, &mac, id, nil)
        } else if let elsewhere, chance(8) {
            userSets(index, &mac, id, elsewhere)
        } else if chance(8), let old = typed[id]?.sorted(by: { $0.bytes.lexicographicallyPrecedes($1.bytes) }).randomElement(using: &random) {
            userSets(index, &mac, id, old)
        } else {
            userSets(index, &mac, id, newValue())
        }
    }

    mutating func sync(_ index: Int, mayInterleave: Bool) {
        time += 1
        if !accurateClocks, chance(10) { macs[index].clockOffset = Double.random(in: -3000...3000, using: &random) }
        let stopAfter = chance(25) ? Int.random(in: 0..<30, using: &random) : nil
        let held = macs[index].plan(cloud, now: now).held.values.flatMap { hold -> [SyncID] in if case .manyDeletes(let ids) = hold { ids } else { [] } }.sorted()
        let approved = Set(held.filter { _ in chance(30) } + (chance(10) ? held : []))
        let editsBeforeApplying = mayInterleave && chance(10)
        let editsBeforeSending = mayInterleave && chance(10)
        let other = mayInterleave && chance(15) ? (index + Int.random(in: 1..<macs.count, using: &random)) % macs.count : nil

        var mac = macs[index]
        var shared = cloud
        let madeBefore = actions.count
        var answers = SyncRandom(state: random.next())
        let outcome = simulateSync(
            &mac, cloud: &shared, now: now, approved: approved, stopAfter: stopAfter,
            answer: { _ in
                switch Int.random(in: 0..<100, using: &answers) {
                case 0..<8: .replyLost
                case 8..<12: .failed
                default: .saved
                }
            },
            beforeApplying: { mac in
                if editsBeforeApplying {
                    self.time += 1
                    self.randomEdit(index, &mac)
                }
            },
            beforeSending: { mac, cloudNow in
                self.observe(index, mac)
                if editsBeforeSending {
                    self.time += 1
                    self.randomEdit(index, &mac)
                }
                if let other, other != index {
                    self.cloud = cloudNow
                    self.sync(other, mayInterleave: false)
                    cloudNow = self.cloud
                }
            })
        watchCounters(mac, since: macs[index].memory, cloud)
        watchConflicts(macs[index].memory, outcome.plan)
        macs[index] = mac
        cloud = shared
        observe(index, mac)
        // A run that stopped after saving its note of the writes may or may not have made them.
        if outcome.end == .stopped {
            for write in outcome.plan.writes where macs[index].memory.writing[write.id] != nil {
                unsaved[index][write.id] = (outcome.unsaved.first { $0.id == write.id }.map(\.replaced) ?? mac.value(write.id), write.value)
            }
        }

        if outcome.end == .stopped { count("stopped") }
        if outcome.end == .stale { count("stale") }
        count("refused", outcome.refused)
        for hold in outcome.plan.held.values { count(hold == .unreadable ? "unreadable" : "held") }
        let touched = outcome.plan.writes.map(\.id) + outcome.plan.sends.map(\.id)
        if mac.records[Self.future] == nil, touched.contains(where: { $0.kind == Self.future }) { fail("a Mac that doesn't know a kind changed it") }
        checkNothingWasDeleted(outcome.plan)

        // After a stop the app may be some time coming back, so the user can change things before anything notices.
        if outcome.end == .stopped, !editsBeforeApplying, !editsBeforeSending, chance(50) { return }
        if outcome.end == .stopped { macs[index].relaunch() }
        notice(index)
        // Typed during a first sync that didn't touch the kind, it's an ordinary edit once that has joined.
        for position in madeBefore..<actions.count where actions[position].mac == index && actions[position].at == -.infinity {
            let id = actions[position].id
            if macs[index].memory.joinedKinds.contains(id.kind) || macs[index].memory.entries[id] != nil { actions[position].at = time }
        }
    }

    mutating func checkNothingWasDeleted(_ plan: SyncPlan) {
        guard deletesNothing else { return }
        let gone = plan.writes.filter { $0.value == nil }.map(\.id) + plan.sends.filter { $0.record.value == nil }.map(\.id)
        if let id = gone.first(where: { excused[$0] == nil }) { fail("a delete of \(id) nobody made") }
    }

    /// iCloud loses some of its records, or all of them.
    mutating func reset() {
        count("reset")
        let all = chance(30)
        for id in cloud.keys.sorted() where all || chance(40) { cloud[id] = nil }
    }

    /// A Mac goes back to its backup: stores and memory together, or memory alone.
    mutating func restore(_ index: Int) {
        guard let backup = backups[index] else { return }
        let memoryOnly = chance(30)
        // Memory alone going back forgets what this Mac has seen since, so nothing it does next covers that.
        for (id, values) in had[index] where memoryOnly {
            for value in values.subtracting(backup.had[id] ?? []) { mayReturn[value] = "seen after the backup its memory went back to" }
        }
        count(memoryOnly ? "memory restored" : "Mac restored")
        // What its user did since is undone, or forgotten: a delete leaves nothing in a store to notice again.
        for position in backup.actions..<actions.count where actions[position].mac == index { actions[position].isUndone = true }
        if !memoryOnly {
            macs[index].records = backup.mac.records
            had[index] = backup.had
        }
        macs[index].memory = backup.mac.memory
        unsaved[index] = [:]
        // Where the store and the restored memory differ, the store's value is noticed again as a new edit, and a value
        // missing from the store as a new delete.
        for id in ids(macs[index]) where macs[index].value(id) != backup.mac.memory.entries[id]?.record.value {
            if let value = macs[index].value(id) {
                mayReturn[value] = "noticed again after a restore"
                // Before the first sync it's only added, at no age.
                let isFirstSync = !backup.mac.memory.joinedKinds.contains(id.kind) && backup.mac.memory.entries[id] == nil
                // A file that can't be read is noticed some time later, so no age is known to be newer.
                let at = isFirstSync ? -.infinity : macs[index].unreadable.contains(id.kind) ? .infinity : time
                actions.append(SyncAction(mac: index, id: id, value: value, saw: [], at: at))
            } else if let value = backup.mac.memory.entries[id]?.record.value {
                actions.append(SyncAction(mac: index, id: id, value: nil, saw: [value], at: time))
            }
        }
        // The app launches again and notices.
        notice(index)
    }

    mutating func copy(_ index: Int) {
        count("copied")
        serial += 1
        var copy = macs[index]
        copy.memory = copy.memory.copied(toMac: "mac\(serial)")
        // Copied before its first sync, it holds entries it has never synced, and a first sync adds over a delete.
        for id in ids(copy) where copy.value(id) != copy.memory.entries[id]?.record.value {
            if let value = copy.value(id) { mayReturn[value] = "copied before its first sync" }
        }
        macs.append(copy)
        had.append(had[index])
        unsaved.append(unsaved[index])
    }

    mutating func step() {
        time += Double.random(in: 1...50, using: &random)
        let index = Int.random(in: macs.indices, using: &random)
        switch Int.random(in: 0..<110, using: &random) {
        case 0..<40:
            var mac = macs[index]
            randomEdit(index, &mac)
            macs[index] = mac
            if accurateClocks || chance(60) { notice(index) }
        case 40..<80: sync(index, mayInterleave: true)
        case 80..<86: macs[index].relaunch()
        case 86..<92:
            let kind = chance(70) ? SyncKind.spelling : .phrase
            if macs[index].unreadable.remove(kind) == nil, chance(50) { macs[index].unreadable.insert(kind) }
        case 92..<95:
            guard !deletesNothing, !macs[index].unreadable.contains(.spelling) else { return }
            var mac = macs[index]
            for id in ids(mac) where id.kind == .spelling { userSets(index, &mac, id, nil) }
            macs[index] = mac
            notice(index)
        case 95..<98: notice(index)
        case 98..<100: reset()
        case 100..<103:
            notice(index)
            backups[index] = (macs[index], had[index], actions.count)
        case 103..<106: restore(index)
        case 106..<108:
            guard macs.count < 4 else { return }
            count("joined")
            addMac(isOld: false, percent: 20)
        default:
            guard macs.count < 4 else { return }
            copy(index)
        }
    }

    /// Every file readable again, every held delete approved, then everyone syncs until a round changes nothing.
    mutating func settle() {
        for index in macs.indices {
            macs[index].unreadable = []
            time += 0.001
            notice(index)
        }
        for _ in 0..<8 {
            var isQuiet = true
            for index in macs.indices.shuffled(using: &random) {
                time += 1
                let before = macs[index].memory
                let cloudBefore = cloud
                let outcome = simulateSync(&macs[index], cloud: &cloud, now: now, approved: Self.everything)
                watchCounters(macs[index], since: before, cloudBefore)
                watchConflicts(before, outcome.plan)
                observe(index, macs[index])
                if outcome.end != .finished || outcome.refused > 0 { fail("a run with nothing in its way didn't finish") }
                if !outcome.plan.writes.isEmpty || !outcome.plan.sends.isEmpty || macs[index].memory != before { isQuiet = false }
                checkNothingWasDeleted(outcome.plan)
            }
            if isQuiet { return }
        }
        fail("never settled")
    }

    mutating func check() {
        for (index, mac) in macs.enumerated() {
            for (kind, records) in mac.records where records != syncLive(cloud, kind) { fail("Mac \(index) and iCloud differ in \(kind.rawValue)") }
            // A counter used twice can leave one version with two times, which only the memory shows.
            for (id, record) in cloud where mac.records[id.kind] != nil && excused[id] != "counter used twice" {
                if mac.memory.entries[id]?.record != record { fail("Mac \(index) remembers \(id) differently") }
            }
        }
        for (id, record) in cloud {
            if let value = record.value, typed[id]?.contains(value) != true { fail("a value nobody wrote at \(id)") }
        }
        let byRecord = Dictionary(grouping: actions, by: \.id)
        for id in typed.keys.sorted() {
            count("records checked")
            guard let problem = check(id, byRecord[id] ?? []) else { continue }
            if let reason = excused[id] ?? problem.value.flatMap({ mayReturn[$0] }) {
                count("accepted: \(reason)")
            } else {
                fail("\(id) \(problem.what)")
            }
        }
    }

    /// What's wrong with where one record ended up. `value` is set when the trouble is that it came back.
    mutating func check(_ id: SyncID, _ actions: [SyncAction]) -> (what: String, value: SyncValue?)? {
        let survivor = cloud[id]?.value
        var replaced: Set<SyncValue> = []
        // What an undone change replaced needn't be there, since the change may have got away, and may be there too.
        var perhapsReplaced: Set<SyncValue> = []
        var deleted: Set<SyncValue> = []
        /// The latest time each value was typed by a change that stands, and by one that was undone.
        var times: [SyncValue: Double] = [:]
        var undone: [SyncValue: Double] = [:]
        var wasDeleted = false
        for action in actions {
            let past = action.saw.subtracting(action.value.map { [$0] } ?? [])
            if action.isUndone { perhapsReplaced.formUnion(past) } else { replaced.formUnion(past) }
            if let value = action.value {
                if action.isUndone { undone[value] = max(undone[value] ?? -.infinity, action.at) } else { times[value] = max(times[value] ?? -.infinity, action.at) }
            } else {
                wasDeleted = true
                deleted.formUnion(action.saw)
            }
        }
        if let survivor {
            if replaced.contains(survivor) { return ("came back to \(String(decoding: survivor.bytes, as: UTF8.self)), which someone had replaced", survivor) }
        } else if !wasDeleted && !times.isEmpty {
            return ("is gone though nobody deleted it", nil)
        }
        guard accurateClocks else { return nil }
        count("newest checked")
        let survived = survivor.flatMap { times[$0] ?? undone[$0] } ?? -.infinity
        for (value, at) in times where at > survived && at < .infinity && value != survivor && !replaced.contains(value) && !perhapsReplaced.contains(value) {
            // It may have lost to a newer one that was then deleted or restored away.
            let lost = deleted.contains { max(times[$0] ?? -.infinity, undone[$0] ?? -.infinity) > at } || undone.values.contains { $0 > at }
            if !lost { return ("lost \(String(decoding: value.bytes, as: UTF8.self)) typed at \(at), newer than what's there", nil) }
        }
        return nil
    }
}

@Suite struct SyncSimulationTests {
    /// `SYNC_SEEDS` and `SYNC_FIRST_SEED` run more, or one that failed.
    @Test func macsEndUpTheSame() {
        let environment = ProcessInfo.processInfo.environment
        let first = environment["SYNC_FIRST_SEED"].flatMap(UInt64.init) ?? 0
        let count = environment["SYNC_SEEDS"].flatMap(UInt64.init) ?? 600
        var total: [String: Int] = [:]
        for seed in first..<(first + count) {
            var world = SyncWorld(seed: seed)
            for _ in 0..<70 where world.failure == nil { world.step() }
            if world.failure == nil { world.settle() }
            if world.failure == nil { world.check() }
            if let failure = world.failure {
                Issue.record("seed \(seed): \(failure)")
                return
            }
            total.merge(world.seen, uniquingKeysWith: +)
        }
        if environment["SYNC_SEEDS"] != nil { print("sync seeds \(first)..<\(first + count): \(total.sorted { $0.key < $1.key })") }
        guard count >= 600 else { return }
        for what in ["stopped", "stale", "refused", "held", "unreadable", "reset", "Mac restored", "memory restored", "joined", "copied", "newest checked"] {
            #expect(total[what, default: 0] > 50, "\(what): \(total)")
        }
    }
}
