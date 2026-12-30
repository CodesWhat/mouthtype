import Foundation

/// One tile on the shelf: a catalog entry with where it stands. Carries no text from the log.
public struct AchievementShelfEntry: Equatable, Sendable, Identifiable {
    public var id: String
    public var trophy: String
    public var tier: AchievementTier
    public var name: String
    public var copy: String
    public var state: AchievementState
    /// Earned, but the data could not say which day, so it is shown as earned before trophies.
    public var isApproximate: Bool
    /// Earned after the first backfill and not yet seen on the shelf.
    public var isNew: Bool

    public init(
        id: String, tier: AchievementTier, name: String, copy: String, state: AchievementState,
        isApproximate: Bool, isNew: Bool, trophy: String? = nil
    ) {
        self.id = id
        self.trophy = trophy ?? id
        self.tier = tier
        self.name = name
        self.copy = copy
        self.state = state
        self.isApproximate = isApproximate
        self.isNew = isNew
    }
}

/// One trophy as the shelf shows it: the highest level reached, or the first one while none is, and the level after it.
public struct AchievementTrophy: Equatable, Sendable, Identifiable {
    public var level: AchievementShelfEntry
    /// Nil while nothing is reached (`level` carries that progress) and at the top.
    public var next: AchievementShelfEntry?

    public init(level: AchievementShelfEntry, next: AchievementShelfEntry? = nil) {
        self.level = level
        self.next = next
    }

    public var id: String { level.trophy }
    public var isEarned: Bool { if case .earned = level.state { true } else { false } }
}

/// Pure achievement logic. Reads a stats snapshot and a few extras, never the log itself.
public enum AchievementEngine {
    /// Where every entry stands right now, from the data alone. A hidden entry that is not earned says nothing about itself.
    public static func evaluate(_ input: AchievementInput, catalog: [AchievementDefinition] = AchievementCatalog.all) -> [AchievementStatus] {
        catalog.map { definition in
            let reading = definition.read(input)
            if reading.isEarned { return AchievementStatus(id: definition.id, state: .earned(day: reading.day)) }
            if definition.isHidden { return AchievementStatus(id: definition.id, state: .hidden) }
            return AchievementStatus(
                id: definition.id, state: .locked(AchievementProgress(current: reading.value, target: reading.target, line: reading.line)))
        }
    }

    /// The shelf: fresh statuses overlaid with what was already earned, so history that is deleted or a clock that moves never
    /// takes a trophy back. The stored day wins over a recomputed one.
    public static func shelf(
        _ statuses: [AchievementStatus], store: AchievementStore, catalog: [AchievementDefinition] = AchievementCatalog.all
    ) -> [AchievementShelfEntry] {
        let earned = store.earned, approximate = store.approximate, seen = store.seen
        let byID = Dictionary(statuses.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var entries = catalog.map { definition in
            let stored = earned[definition.id]
            let state: AchievementState
            if let stored {
                state = .earned(day: approximate.contains(definition.id) ? nil : stored)
            } else {
                state = byID[definition.id]?.state ?? (definition.isHidden ? .hidden : .locked(AchievementProgress(current: 0, target: 1, line: "")))
            }
            return AchievementShelfEntry(
                id: definition.id, tier: definition.tier, name: definition.name, copy: definition.copy,
                state: state, isApproximate: stored != nil && approximate.contains(definition.id),
                isNew: stored != nil && !seen.contains(definition.id), trophy: definition.trophy)
        }
        // The retired trophy is only shown for people who already earned it, in its original shelf position.
        let retiredID = "honest_baseline"
        if let day = earned[retiredID], let index = entries.firstIndex(where: { $0.id == "second_draft" }) {
            let isApproximate = approximate.contains(retiredID)
            entries.insert(
                AchievementShelfEntry(
                    id: retiredID, tier: .full, name: "Honest Baseline", copy: "You timed your typing. Now the comparison is fair.",
                    state: .earned(day: isApproximate ? nil : day), isApproximate: isApproximate, isNew: !seen.contains(retiredID)),
                at: index)
        }
        return entries
    }

    /// The shelf's levels as one row per trophy, in the order each trophy first appears.
    public static func trophies(_ entries: [AchievementShelfEntry]) -> [AchievementTrophy] {
        var order: [String] = []
        var levels: [String: [AchievementShelfEntry]] = [:]
        for entry in entries {
            if levels[entry.trophy] == nil { order.append(entry.trophy) }
            levels[entry.trophy, default: []].append(entry)
        }
        return order.compactMap { trophy in
            let ordered = (levels[trophy] ?? []).sorted { $0.tier < $1.tier }
            guard let first = ordered.first else { return nil }
            let top = ordered.last { if case .earned = $0.state { true } else { false } }
            let next = top.flatMap { top in ordered.first { $0.tier > top.tier } }
            var level = top ?? first
            level.isNew = ordered.contains(where: \.isNew)
            return AchievementTrophy(level: level, next: next)
        }
    }
}
