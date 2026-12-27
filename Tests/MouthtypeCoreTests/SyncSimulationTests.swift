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
    /// When, or minus infinity for an entry that's on its Mac before the first sync. Infinity until it's noticed, for one a
    /// restore left in a file that can't be read.
    var at: Double
    /// Its Mac was restored to a backup from before it.
    var isUndone = false
    /// Changed and then changed back before anything noticed, which is no change at all.
    var isNothing = false
    /// It reached iCloud or a copy of its Mac, so it happened, whatever is typed later.
    var isOut = false
}

/// How one record can end up wrong.
private enum SyncOutcome: Hashable {
    /// A value someone had replaced is back.
    case returned(SyncValue)
    /// A newer value nobody replaced or deleted isn't there.
    case lost(SyncValue)
    /// It's gone, and nobody deleted it.
    case gone
}

private struct SyncExcuse: Hashable {
    var id: SyncID
    var outcome: SyncOutcome
}

/// Some Macs and one iCloud doing random things, from one seed. Everything is walked in sorted order, so a seed replays
/// exactly.
private struct SyncWorld {
    static let future = SyncKind(rawValue: "future")
    static let keyCounts: [(SyncKind, Int)] = [(future, 3), (.phrase, 4), (.spelling, 14)]

    var random: SyncRandom
    var macs: [SimulatedMac] = []
    var backups: [Int: (mac: SimulatedMac, had: [SyncID: Set<SyncValue>], actions: Int, changedSince: [SyncID: Int])] = [:]
    var cloud: [SyncID: SyncRecord] = [:]
    var time = 1000.0
    var serial = 0
    let accurateClocks: Bool
    /// Nobody deletes anything in these worlds, so nothing may ever be deleted: not by a reset or anything else.
    let deletesNothing: Bool
    /// How holds are cleared at the end: by putting the records back, or by approving exactly the ones listed.
    let repairsHolds: Bool
    /// How often the runs reached the situations they're there for.
    var seen: [String: Int] = [:]
    var failure: String?

    // What the users did, kept apart from the merge.

    var actions: [SyncAction] = []
    /// Where each Mac's changes to a record since memory last matched its store start.
    var changedSince: [[SyncID: Int]] = []
    /// Everything each Mac's store has held.
    var had: [[SyncID: Set<SyncValue>]] = []
    /// Every value anyone has put anywhere, undone or not.
    var typed: [SyncID: Set<SyncValue>] = [:]

    // What's allowed to be wrong, noted when the case happens.

    var excuses: [SyncExcuse: String] = [:]
    /// Writes a Mac made and didn't get to save.
    var unsaved: [[SyncID: (replaced: SyncValue?, written: SyncValue?)]] = []
    var counters: [String: [SyncID: [(counter: Int64, value: SyncValue?, at: Int64)]]] = [:]
    /// Records that have had one counter used for two contents.
    var reused: Set<SyncID> = []

    init(seed: UInt64) {
        random = SyncRandom(state: seed)
        accurateClocks = seed % 4 < 2
        deletesNothing = seed % 3 == 0
        repairsHolds = (seed / 12) % 2 == 0
        let count = 2 + Int(seed % 2)
        for index in 0..<count { addMac(isOld: seed % 5 == 0 && index == count - 1, percent: index == 0 ? 80 : 30) }
    }

    var now: Date { syncTime(time) }

    mutating func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &random) < percent }

    mutating func count(_ what: String, _ times: Int = 1) { seen[what, default: 0] += times }

    mutating func fail(_ what: String) { failure = failure ?? what }

    mutating func excuse(_ id: SyncID, _ outcome: SyncOutcome, _ reason: String) { excuses[SyncExcuse(id: id, outcome: outcome)] = reason }

    func ids(_ mac: SimulatedMac) -> [SyncID] {
        Self.keyCounts.filter { mac.records[$0.0] != nil }.flatMap { kind, count in (0..<count).map { SyncID(kind, "k\($0)") } }
    }

    func listed(_ held: [SyncKind: SyncHold]) -> [SyncID] {
        held.values.flatMap { hold -> [SyncID] in if case .manyDeletes(let ids) = hold { ids } else { [] } }.sorted()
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
        changedSince.append([:])
        for id in ids(mac) where chance(percent) {
            time += 0.001
            userSets(macs.count, &mac, id, newValue())
        }
        macs.append(mac)
    }

    /// Records the change and makes it.
    mutating func userSets(_ index: Int, _ mac: inout SimulatedMac, _ id: SyncID, _ value: SyncValue?) {
        let previous = mac.value(id)
        guard previous != value else { return }
        // The design's open case: what's typed can't be told from what a run that stopped may or may not have written.
        if let note = unsaved[index][id] {
            let reason = "changed back after an unsaved write"
            if value == nil || value == note.replaced {
                if let written = note.written { excuse(id, .returned(written), reason) }
                if let value { excuse(id, .lost(value), reason) }
            } else if let value, value == note.written {
                excuse(id, .lost(value), reason)
                if let replaced = note.replaced { excuse(id, .returned(replaced), reason) }
            }
        }
        let believed = mac.memory.entries[id]?.record.value
        if previous == believed { changedSince[index][id] = actions.count }
        let isFirstSync = !mac.memory.joinedKinds.contains(id.kind) && mac.memory.entries[id] == nil && mac.memory.writing[id] == nil
        actions.append(SyncAction(mac: index, id: id, value: value, saw: had[index][id] ?? [], at: isFirstSync ? -.infinity : time))
        if let value {
            typed[id, default: []].insert(value)
            had[index][id, default: []].insert(value)
        }
        mac.set(id, value)
        if value == believed, mac.memory.writing[id] == nil, let start = changedSince[index][id] {
            for position in start..<actions.count where actions[position].mac == index && actions[position].id == id && !actions[position].isOut {
                actions[position].isNothing = true
            }
            count("changed back before anything noticed")
        }
    }

    mutating func observe(_ index: Int, _ mac: SimulatedMac) {
        for (kind, records) in mac.records {
            for (key, value) in records { had[index][SyncID(kind, key), default: []].insert(value) }
        }
    }

    /// Called wherever a Mac's memory has been saved: what it has taken in is no longer unnoticed.
    mutating func noteTaken(_ index: Int, _ mac: SimulatedMac) {
        changedSince[index] = changedSince[index].filter { id, _ in mac.memory.entries[id]?.record.value != mac.value(id) }
    }

    /// A first sync only adds: where iCloud has a key, its value goes over whatever was here, typed or deleted.
    mutating func watchFirstSync(_ before: SyncMemory, _ outcome: SimulatedOutcome) {
        guard outcome.end != .stale else { return }
        for write in outcome.plan.writes where !before.joinedKinds.contains(write.id.kind) && before.entries[write.id] == nil {
            if let value = write.value { excuse(write.id, .returned(value), "a first sync took iCloud's") }
        }
    }

    /// Mac `index`'s last change that left `value` there has got out.
    mutating func noteOut(_ index: Int, _ id: SyncID, _ value: SyncValue?) {
        if let last = actions.lastIndex(where: { $0.mac == index && $0.id == id && !$0.isNothing && $0.value == value }) { actions[last].isOut = true }
    }

    mutating func noteSent(_ index: Int, _ plan: SyncPlan, _ cloudNow: [SyncID: SyncRecord]) {
        for send in plan.sends where cloudNow[send.id] == send.record { noteOut(index, send.id, send.record.value) }
    }

    /// Only a backup and a wrong clock can make a Mac hand out a counter twice. That change may then be lost, and what it
    /// replaced or what had that counter before may come back.
    mutating func watchCounters(_ mac: SimulatedMac, since before: SyncMemory, _ cloudBefore: [SyncID: SyncRecord]) {
        let name = mac.memory.macID
        for (id, entry) in mac.memory.entries {
            let value = entry.record.value
            guard let counter = entry.record.version.counters[name], counter != before.entries[id]?.record.version.counters[name],
                counter != before.writing[id]?.entry.record.version.counters[name], entry.record != cloudBefore[id]
            else { continue }
            let used = counters[name]?[id] ?? []
            if used.contains(where: { $0 == (counter, value, entry.record.editedAt) }) { continue }
            let taken = used.filter { $0.counter >= counter }
            if !taken.isEmpty {
                reused.insert(id)
                if let value { excuse(id, .lost(value), "counter used twice") }
                for old in taken.map(\.value) + [before.entries[id]?.record.value] {
                    if let old, old != value { excuse(id, .returned(old), "counter used twice") }
                }
            }
            counters[name, default: [:]][id, default: []].append((counter, value, entry.record.editedAt))
        }
    }

    /// Two records that had each seen the other's value can't be put in order by their versions, so the one kept may be one
    /// that was replaced, and the other may have been the newer.
    mutating func watchConflicts(_ before: SyncMemory, _ plan: SyncPlan) {
        for send in plan.sends {
            guard let theirs = send.expected else { continue }
            for mine in [before.entries[send.id]?.record, before.writing[send.id]?.entry.record].compactMap({ $0 })
            where !mine.version.covers(theirs.version) && !theirs.version.covers(mine.version) && mine.version.covers(theirs.edit) && theirs.version.covers(mine.edit) {
                let reason = "each record had seen the other's value"
                if let kept = send.record.value { excuse(send.id, .returned(kept), reason) }
                if let other = send.record.value == mine.value ? theirs.value : mine.value, other != send.record.value { excuse(send.id, .lost(other), reason) }
            }
        }
    }

    /// What follows from Mac `index` having saved what it noticed.
    mutating func noticed(_ index: Int) {
        noteTaken(index, macs[index])
        unsaved[index] = unsaved[index].filter { macs[index].unreadable.contains($0.key.kind) }
        for position in actions.indices where actions[position].mac == index && actions[position].at == .infinity {
            if !macs[index].unreadable.contains(actions[position].id.kind) { actions[position].at = time }
        }
    }

    /// The app notices what's changed, as it does on launch and after a run.
    mutating func notice(_ index: Int) {
        let before = macs[index].memory
        macs[index].notice(now: now)
        noticed(index)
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
        let held = listed(macs[index].plan(cloud, now: now).held)
        let approved = Set(held.filter { _ in chance(30) } + (chance(10) ? held : []))
        let editsBeforeApplying = mayInterleave && chance(10)
        let editsBeforeSending = mayInterleave && chance(10)
        let noticesBeforeSending = mayInterleave && chance(10)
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
            takes: { _ in Int.random(in: 0..<100, using: &answers) >= 4 },
            beforeApplying: { mac in
                // This run has saved what it noticed, so nothing from an earlier stop is still open.
                self.unsaved[index] = self.unsaved[index].filter { mac.unreadable.contains($0.key.kind) }
                self.noteTaken(index, mac)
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
                if noticesBeforeSending {
                    let before = mac.memory
                    mac.notice(now: self.now)
                    self.noteTaken(index, mac)
                    self.watchCounters(mac, since: before, cloudNow)
                }
                if let other, other != index {
                    self.cloud = cloudNow
                    self.sync(other, mayInterleave: false)
                    cloudNow = self.cloud
                }
            })
        watchCounters(mac, since: macs[index].memory, cloud)
        watchConflicts(macs[index].memory, outcome.plan)
        noteSent(index, outcome.plan, shared)
        watchFirstSync(macs[index].memory, outcome)
        macs[index] = mac
        cloud = shared
        observe(index, mac)
        noteTaken(index, mac)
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
        if let id = gone.first { fail("a delete of \(id) nobody made") }
    }

    /// iCloud loses some of its records, or all of them.
    mutating func reset() {
        count("reset")
        let all = chance(30)
        for id in cloud.keys.sorted() where all || chance(40) { cloud[id] = nil }
    }

    /// Where Mac `index`'s store and memory differ without its user having done it there, the store's value is noticed as a new
    /// edit, and a value missing from it as a new delete. `excusedAs` excuses such a value coming back.
    mutating func recordDifferences(_ index: Int, excusedAs reason: String?) {
        let mac = macs[index]
        for id in ids(mac) where mac.value(id) != mac.memory.entries[id]?.record.value {
            // What the app wrote and hadn't saved isn't the user's.
            if let note = mac.memory.writing[id], note.entry.record.value == mac.value(id) { continue }
            // Before the first sync it's only added, at no age.
            let isFirstSync = !mac.memory.joinedKinds.contains(id.kind) && mac.memory.entries[id] == nil
            let at = isFirstSync ? -.infinity : mac.unreadable.contains(id.kind) ? .infinity : time
            if let value = mac.value(id) {
                if let reason { excuse(id, .returned(value), reason) }
                changedSince[index][id] = changedSince[index][id] ?? actions.count
                actions.append(SyncAction(mac: index, id: id, value: value, saw: [], at: at))
            } else if let value = mac.memory.entries[id]?.record.value {
                changedSince[index][id] = changedSince[index][id] ?? actions.count
                actions.append(SyncAction(mac: index, id: id, value: nil, saw: [value], at: at))
            }
        }
    }

    /// A Mac goes back to its backup: stores and memory together, or memory alone.
    mutating func restore(_ index: Int) {
        guard let backup = backups[index] else { return }
        let memoryOnly = chance(30)
        // Memory alone going back forgets what this Mac has seen since, so nothing it does next covers that.
        for (id, values) in had[index] where memoryOnly {
            for value in values.subtracting(backup.had[id] ?? []) where value != macs[index].value(id) {
                excuse(id, .returned(value), "seen after the backup its memory went back to")
            }
        }
        count(memoryOnly ? "memory restored" : "Mac restored")
        // What its user did since is undone, or forgotten: a delete leaves nothing in a store to notice again.
        for position in backup.actions..<actions.count where actions[position].mac == index { actions[position].isUndone = true }
        if !memoryOnly {
            macs[index].records = backup.mac.records
            had[index] = backup.had
        }
        // What was changed and not noticed by the time of the backup is unnoticed again. Where only memory went back, so is what
        // has gone unnoticed since, if memory held the same then.
        let current = macs[index].memory
        let since = changedSince[index].filter { memoryOnly && backup.mac.memory.entries[$0.key]?.record.value == current.entries[$0.key]?.record.value }
        changedSince[index] = since.merging(backup.changedSince, uniquingKeysWith: min)
        macs[index].memory = backup.mac.memory
        unsaved[index] = [:]
        recordDifferences(index, excusedAs: "noticed again after a restore")
        // The app launches again and notices.
        notice(index)
    }

    mutating func copy(_ index: Int) {
        count("copied")
        serial += 1
        var copy = macs[index]
        copy.memory = copy.memory.copied(toMac: "mac\(serial)")
        for (id, entry) in copy.memory.entries.sorted(by: { $0.key < $1.key }) { noteOut(index, id, entry.record.value) }
        macs.append(copy)
        had.append(had[index])
        unsaved.append(unsaved[index])
        changedSince.append([:])
        recordDifferences(macs.count - 1, excusedAs: nil)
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
            backups[index] = (macs[index], had[index], actions.count, changedSince[index])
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

    /// The user gets back what a hold lists as gone: what memory still has, or something new where the delete was noticed.
    mutating func repair(_ index: Int, _ ids: [SyncID]) {
        var mac = macs[index]
        let noticed = mac.plan(cloud, now: now).beforeWriting
        for id in ids {
            time += 0.001
            userSets(index, &mac, id, noticed.entries[id]?.record.value ?? newValue())
        }
        macs[index] = mac
    }

    /// Every file readable again, then everyone syncs until a round changes nothing and holds nothing.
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
                let held = listed(macs[index].plan(cloud, now: now).held)
                if !held.isEmpty {
                    count(repairsHolds ? "hold repaired" : "hold approved")
                    if repairsHolds { repair(index, held) }
                }
                let before = macs[index].memory
                let cloudBefore = cloud
                let outcome = simulateSync(&macs[index], cloud: &cloud, now: now, approved: repairsHolds ? [] : Set(held))
                noticed(index)
                watchCounters(macs[index], since: before, cloudBefore)
                watchConflicts(before, outcome.plan)
                noteSent(index, outcome.plan, cloud)
                watchFirstSync(before, outcome)
                observe(index, macs[index])
                if outcome.end != .finished || outcome.refused > 0 { fail("a run with nothing in its way didn't finish") }
                if !outcome.plan.writes.isEmpty || !outcome.plan.sends.isEmpty || !outcome.plan.held.isEmpty || macs[index].memory != before { isQuiet = false }
                checkNothingWasDeleted(outcome.plan)
            }
            if isQuiet { return }
        }
        fail("never settled")
    }

    mutating func check() {
        for (index, mac) in macs.enumerated() {
            for (kind, records) in mac.records where records != syncLive(cloud, kind) { fail("Mac \(index) and iCloud differ in \(kind.rawValue)") }
            for (id, record) in cloud where mac.records[id.kind] != nil {
                var remembered = mac.memory.entries[id]?.record
                // A counter used twice can leave one version with two times.
                if reused.contains(id) { remembered?.editedAt = record.editedAt }
                if remembered != record { fail("Mac \(index) remembers \(id) differently") }
            }
        }
        for (id, record) in cloud {
            if let value = record.value, typed[id]?.contains(value) != true { fail("a value nobody wrote at \(id)") }
        }
        let byRecord = Dictionary(grouping: actions, by: \.id)
        for id in typed.keys.sorted() {
            count("records checked")
            for outcome in check(id, byRecord[id] ?? []) {
                if let reason = excuses[SyncExcuse(id: id, outcome: outcome)] {
                    count("excused: \(reason)")
                } else {
                    fail("\(id) \(describe(outcome))")
                }
            }
        }
    }

    func describe(_ outcome: SyncOutcome) -> String {
        switch outcome {
        case .returned(let value): "came back to \(String(decoding: value.bytes, as: UTF8.self)), which someone had replaced"
        case .lost(let value): "lost \(String(decoding: value.bytes, as: UTF8.self)), newer than what's there"
        case .gone: "is gone though nobody deleted it"
        }
    }

    /// Everything wrong with where one record ended up.
    mutating func check(_ id: SyncID, _ actions: [SyncAction]) -> [SyncOutcome] {
        let survivor = cloud[id]?.value
        // What an undone change replaced needn't be there, since the change may have got away, and may be there too.
        var perhapsReplaced: Set<SyncValue> = []
        var deleted: Set<SyncValue> = []
        /// The latest time each value was typed by a change that stands, and by one that was undone.
        var times: [SyncValue: Double] = [:]
        var undone: [SyncValue: Double] = [:]
        var replaced: Set<SyncValue> = []
        // A delete memory couldn't see is still why a record is gone, once nothing else holds it.
        let wasDeleted = actions.contains { $0.value == nil }
        let every = actions
        let actions = every.filter { !$0.isNothing }
        for action in actions {
            let past = action.saw.subtracting(action.value.map { [$0] } ?? [])
            if action.isUndone { perhapsReplaced.formUnion(past) } else { replaced.formUnion(past) }
            if let value = action.value {
                if action.isUndone { undone[value] = max(undone[value] ?? -.infinity, action.at) } else { times[value] = max(times[value] ?? -.infinity, action.at) }
            } else {
                deleted.formUnion(action.saw)
            }
        }
        /// Replaced by a change made after it was last typed, which may have seen that typing. Typed again since, it's simply
        /// there.
        func isReplacedSinceTyped(_ value: SyncValue) -> Bool {
            let typing = actions.lastIndex { $0.value == value && (!$0.isUndone || $0.isOut) && $0.at > -.infinity } ?? 0
            return actions[typing...].contains { !$0.isUndone && $0.value != value && $0.saw.contains(value) }
        }
        /// The same, but not for one typed twice with one of those never replaced on the Mac that typed it: a replacement of the
        /// other needn't have seen it.
        func isReplaced(_ value: SyncValue) -> Bool {
            guard replaced.contains(value), isReplacedSinceTyped(value) else { return false }
            // A typing that came to nothing counts where its Mac has no other: it may be the copy a replacement saw.
            let standing = Set(actions.filter { $0.value == value }.map(\.mac))
            let typings = every.indices.filter { every[$0].value == value && (!every[$0].isNothing || !standing.contains(every[$0].mac)) }
            return typings.count < 2
                || typings.allSatisfy { typing in
                    every[typing].isNothing
                        || every[typing...].contains { $0.mac == every[typing].mac && !$0.isNothing && !$0.isUndone && $0.value != value && $0.saw.contains(value) }
                }
        }
        var wrong: [SyncOutcome] = []
        if let survivor {
            if isReplaced(survivor) {
                wrong.append(.returned(survivor))
            } else if replaced.contains(survivor) && isReplacedSinceTyped(survivor) {
                count("excused: typed twice, and one never replaced where it was typed")
            }
        } else if !wasDeleted && !times.isEmpty {
            wrong.append(.gone)
        }
        guard accurateClocks else { return wrong }
        count("newest checked")
        let survived = survivor.map { max(times[$0] ?? -.infinity, undone[$0] ?? -.infinity) } ?? -.infinity
        for (value, at) in times.sorted(by: { $0.value < $1.value }) where at > survived && at < .infinity && value != survivor && !isReplacedSinceTyped(value) && !perhapsReplaced.contains(value) {
            // It may have lost to a newer one that was then deleted.
            if deleted.contains(where: { max(times[$0] ?? -.infinity, undone[$0] ?? -.infinity) > at }) { continue }
            // Or to a newer one its Mac forgot in a restore, which that Mac's next delete or first-sync entry covers by its counter.
            let forgotten = actions.indices.contains { position in
                let forgot = actions[position]
                guard forgot.isUndone, forgot.value != nil, forgot.at > at else { return false }
                return actions[position...].contains { $0.mac == forgot.mac && !$0.isUndone && ($0.value == nil || $0.at == -.infinity) }
            }
            if forgotten { count("excused: a restored Mac covered what it had forgotten") } else { wrong.append(.lost(value)) }
        }
        return wrong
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
        let reached = ["stopped", "stale", "refused", "held", "unreadable", "reset", "Mac restored", "memory restored", "joined", "copied", "newest checked"]
        for what in reached { #expect(total[what, default: 0] > 50, "\(what): \(total)") }
        for what in ["hold repaired", "hold approved"] { #expect(total[what, default: 0] > 0, "\(what): \(total)") }
    }
}
