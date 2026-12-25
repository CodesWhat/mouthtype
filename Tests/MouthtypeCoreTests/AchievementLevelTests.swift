import Foundation
import Testing
@testable import MouthtypeCore

/// Leveled trophies: every level's target, what old saved data does, the silent update and jumps of more than one level.
@Suite struct AchievementLevelTests {
    enum Measure: Sendable { case words, takes, longest, streak, wpm, saved, voice, transforms, snippets, spellings, apps, hands }

    struct Row: Sendable {
        var trophy: String
        var measure: Measure
        /// Bronze to full, id and target.
        var levels: [(String, Int)]
    }

    static let table: [Row] = [
        Row(trophy: "words", measure: .words, levels: [("four_figures", 1_000), ("five_figures", 10_000), ("six_figures", 100_000), ("seven_figures", 1_000_000)]),
        Row(trophy: "takes", measure: .takes, levels: [("hundred_takes", 100), ("thousand_takes", 1_000), ("five_thousand_takes", 5_000), ("ten_thousand_takes", 10_000)]),
        Row(trophy: "longest", measure: .longest, levels: [("long_story", 150), ("monologue", 300), ("keynote", 600), ("audiobook", 1_000)]),
        Row(trophy: "streak", measure: .streak, levels: [("three_row", 3), ("no_days_off", 7), ("month", 30), ("century", 100)]),
        Row(trophy: "wpm", measure: .wpm, levels: [("fast_talker", 150), ("auctioneer", 200), ("motormouth", 225), ("blur", 250)]),
        Row(trophy: "saved", measure: .saved, levels: [("hour_back", 60), ("half_day_back", 240), ("workday_back", 480), ("week_back", 2_400)]),
        Row(trophy: "voice", measure: .voice, levels: [("second_draft", 1), ("editor", 25), ("copy_chief", 100), ("final_cut", 250)]),
        Row(trophy: "transforms", measure: .transforms, levels: [("reworded", 1), ("remix", 25), ("shape_shifter", 100), ("alchemist", 250)]),
        Row(trophy: "snippets", measure: .snippets, levels: [("first_snippet", 1), ("shortcut", 10), ("boilerplate", 50), ("copy_machine", 200)]),
        Row(trophy: "spellings", measure: .spellings, levels: [("proper_noun", 1), ("name_dropper", 10), ("spelling_bee", 25), ("walking_dictionary", 50)]),
        Row(trophy: "apps", measure: .apps, levels: [("many_apps", 3), ("making_rounds", 5), ("everywhere", 10), ("omnipresent", 15)]),
        Row(trophy: "hands", measure: .hands, levels: [("hands_free", 1), ("look_no_hands", 25), ("free_range", 100), ("hands_retired", 500)]),
    ]

    private static let singles = ["first_words", "triple_speed", "honest_baseline", "night_owl", "filibuster", "welcome_back"]

    private static func input(_ measure: Measure, _ value: Int) -> AchievementInput {
        var report = StatsReport(
            wordsToday: 0, wordsThisWeek: 0, wordsAllTime: 0, dictationCount: 0, averageWPM: nil, bestWPM: nil, currentStreakDays: 0,
            longestStreakDays: 0, biggestDay: nil, longestDictation: nil, minutesSaved: 0, typingWPM: 40, firstDay: nil)
        var extras = AchievementExtras()
        switch measure {
        case .words: report.wordsAllTime = value
        case .takes: report.dictationCount = value
        case .longest: report.longestDictation = LongestDictation(words: value, durationMs: 60_000, day: "2026-10-01")
        case .streak: report.longestStreakDays = value
        case .wpm: report.bestWPM = Double(value)
        case .saved: report.minutesSaved = Double(value)
        case .voice: extras.counters.voiceEdits = value
        case .transforms: extras.counters.transforms = value
        case .snippets: extras.snippetCount = value
        case .spellings: extras.rememberedCount = value
        case .apps: extras.distinctApps = value
        case .hands: extras.handsFreeCount = value
        }
        return AchievementInput(report: report, records: ArcadeRecords(), extras: extras)
    }

    private func isolated() -> (AchievementStore, UserDefaults) {
        let name = "mouthtype-levels-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return (AchievementStore(defaults: defaults), defaults)
    }

    @Test(arguments: table) func everyLevelIsEarnedAtItsTargetAndNotBelow(row: Row) throws {
        let definitions = AchievementCatalog.all.filter { $0.trophy == row.trophy }
        #expect(definitions.map(\.id) == row.levels.map(\.0))
        #expect(definitions.map(\.tier) == AchievementTier.allCases)
        for (definition, (id, target)) in zip(definitions, row.levels) {
            for (value, earned) in [(target - 1, false), (target, true), (target + 1, true)] {
                let reading = definition.read(Self.input(row.measure, value))
                #expect(reading.isEarned == earned, "\(id) at \(value)")
                #expect(reading.target == Double(target))
            }
        }
    }

    @Test func eighteenTrophiesAndTheSinglesGoStraightToFull() {
        #expect(AchievementCatalog.all.count == 54)
        #expect(Set(AchievementCatalog.all.map(\.id)).count == 54)
        #expect(Set(AchievementCatalog.all.map(\.name)).count == 54)
        #expect(Set(AchievementCatalog.all.map(\.trophy)).count == 18)
        for id in Self.singles {
            let definition = AchievementCatalog.definition(id: id)
            #expect(definition?.tier == .full && definition?.trophy == id, "\(id)")
        }
        #expect(AchievementCatalog.addedLevelIDs.count == 27)
        #expect(AchievementCatalog.addedLevelIDs.isSubset(of: Set(AchievementCatalog.all.map(\.id))))
    }

    /// What a version before levels saved: ids and days, seen marks and counters. All of it reads back as it was.
    @Test func oldSavedDataLoadsUnchangedAndTheUpdateIsSilentOnce() {
        let (store, defaults) = isolated()
        let old = ["first_words": "2026-09-01", "four_figures": "2026-09-03", "century": "2026-10-02", "editor": "2026-10-05"]
        defaults.set(old, forKey: "achievements.earned")
        defaults.set(["century"], forKey: "achievements.approximate")
        defaults.set(["first_words", "four_figures", "century"], forKey: "achievements.seen")
        defaults.set(true, forKey: "achievements.backfilled")
        defaults.set(30, forKey: "achievements.count.voiceEdits")

        // Already met by the history: a new level of takes, one of the longest take, and an old id not recorded yet.
        var input = Self.input(.takes, 6_000)
        input.report.longestDictation = LongestDictation(words: 200, durationMs: 60_000, day: "2026-10-01")
        input.extras.counters = store.counters
        let statuses = AchievementEngine.evaluate(input)
        let added = Set(store.apply(statuses, today: "2026-11-01"))

        for (id, day) in old { #expect(store.earned[id] == day, "\(id)") }
        #expect(store.approximate.contains("century") && store.count(.voiceEdits) == 30)
        #expect(added.contains("five_thousand_takes") && added.contains("long_story"))
        #expect(store.seen.contains("five_thousand_takes") && store.seen.contains("long_story"))
        // Old ids under a level filled in silently are silent too.
        #expect(added.contains("thousand_takes") && store.seen.contains("thousand_takes") && store.seen.contains("hundred_takes"))
        // The lower levels a stored higher one implies are recorded quietly.
        for id in ["three_row", "no_days_off", "month"] {
            #expect(store.earned[id] != nil && store.seen.contains(id), "\(id)")
        }
        #expect(store.earned["five_figures"] == nil)
        #expect(store.pendingBackfillSummary == 0)
        #expect(store.apply(statuses, today: "2026-11-02").isEmpty)

        // Once only: a new level reached later is announced.
        let later = AchievementEngine.evaluate(Self.input(.takes, 10_000))
        #expect(store.apply(later, today: "2026-11-03") == ["ten_thousand_takes"])
        #expect(!store.seen.contains("ten_thousand_takes"))
    }

    @Test func anOldLevelUnderAHeldOrSilentlyFilledOneIsSilentAndAnOldTopIsNews() {
        // Held: the higher level was stored before this pass.
        let (held, defaults) = isolated()
        defaults.set(["six_figures": "2026-09-01"], forKey: "achievements.earned")
        defaults.set(true, forKey: "achievements.backfilled")
        defaults.set(true, forKey: "achievements.levelsRecorded")
        #expect(Set(held.apply(AchievementEngine.evaluate(Self.input(.words, 20_000)), today: "2026-11-01")) == ["four_figures", "five_figures"])
        #expect(held.seen.isSuperset(of: ["four_figures", "five_figures"]))

        // Filled silently in the same pass: a new level over an old one, as on update.
        let (update, other) = isolated()
        other.set(true, forKey: "achievements.backfilled")
        update.apply(AchievementEngine.evaluate(Self.input(.takes, 5_000)), today: "2026-11-01")
        #expect(update.seen.isSuperset(of: ["hundred_takes", "thousand_takes", "five_thousand_takes"]))

        // With nothing higher, an old level still announces.
        let (news, third) = isolated()
        third.set(true, forKey: "achievements.backfilled")
        news.apply(AchievementEngine.evaluate(Self.input(.words, 10_000)), today: "2026-11-01")
        #expect(news.seen.isDisjoint(with: ["four_figures", "five_figures"]))
    }

    /// Levels saved by an earlier run whose pop-up is still waiting.
    private func waiting(_ ids: [String]) -> (AchievementStore, UserDefaults) {
        let (store, defaults) = isolated()
        defaults.set(Dictionary(uniqueKeysWithValues: ids.map { ($0, "2026-10-01") }), forKey: "achievements.earned")
        defaults.set(true, forKey: "achievements.backfilled")
        return (store, defaults)
    }

    @Test func aSilentlyFilledLevelRetiresOneUnderItThatWasStillWaiting() {
        let statuses = AchievementEngine.evaluate(Self.input(.longest, 650))

        // On update, where Keynote is one of the new levels.
        let (update, _) = waiting(["monologue"])
        #expect(Set(update.apply(statuses, today: "2026-11-01")) == ["long_story", "keynote"])
        #expect(update.seen.isSuperset(of: ["long_story", "monologue", "keynote"]))
        #expect(AchievementEngine.shelf(statuses, store: update).filter(\.isNew).isEmpty)

        // On switching trophies off and on.
        let (toggled, defaults) = waiting(["monologue"])
        defaults.set(true, forKey: "achievements.levelsRecorded")
        toggled.setEnabled(false)
        toggled.setEnabled(true)
        #expect(Set(toggled.apply(statuses, today: "2026-11-01")) == ["long_story", "keynote"])
        #expect(toggled.seen.isSuperset(of: ["long_story", "monologue", "keynote"]))
        #expect(AchievementEngine.shelf(statuses, store: toggled).filter(\.isNew).isEmpty)
    }

    @Test func waitingLevelsWithNothingSilentAboveStayNews() {
        let (store, _) = waiting(["long_story", "monologue"])
        let statuses = AchievementEngine.evaluate(Self.input(.longest, 350))
        #expect(store.apply(statuses, today: "2026-11-01").isEmpty)
        #expect(AchievementEngine.shelf(statuses, store: store).filter(\.isNew).map(\.id) == ["long_story", "monologue"])
    }

    @Test func aFirstBackfillCountsTrophiesNotLevels() {
        let (store, _) = isolated()
        let added = store.apply(AchievementEngine.evaluate(Self.input(.words, 100_000)), today: "2026-11-01")
        #expect(added == ["four_figures", "five_figures", "six_figures"])
        #expect(store.pendingBackfillSummary == 1)
        #expect(Set(added).isSubset(of: store.seen))
    }

    @Test func deletedHistoryKeepsItsLevels() {
        let (store, _) = isolated()
        store.apply(AchievementEngine.evaluate(Self.input(.words, 100_000)), today: "2026-11-01")
        let statuses = AchievementEngine.evaluate(Self.input(.words, 0))
        #expect(store.apply(statuses, today: "2026-11-02").isEmpty)
        let trophies = AchievementEngine.trophies(AchievementEngine.shelf(statuses, store: store))
        let words = trophies.first { $0.id == "words" }
        #expect(words?.level.id == "six_figures" && words?.next?.id == "seven_figures")
        #expect(trophies.count == 18 && trophies.filter(\.isEarned).count == 1)
        let takes = trophies.first { $0.id == "takes" }
        #expect(takes?.level.id == "hundred_takes" && takes?.next == nil && takes?.isEarned == false)
    }

    @Test func aTwoLevelJumpShowsOneToastForTheHighest() throws {
        var scheduler = AchievementToastScheduler()
        func earn(_ id: String) -> AchievementToastEarn {
            let definition = AchievementCatalog.definition(id: id)!
            return AchievementToastEarn(id: id, name: definition.name, copy: definition.copy, tier: definition.tier, trophy: definition.trophy)
        }
        // Highest first in the list, as a shared day could order them.
        scheduler.enqueue([earn("five_figures"), earn("four_figures")])
        scheduler.enqueue([earn("four_figures"), earn("five_figures")])
        let shown = scheduler.poll(AchievementToastContext(now: Date(), windowIsKey: true))
        let toast = try #require(shown)
        #expect(toast.title == "Five Figures" && toast.kicker == "Silver unlocked" && toast.tier == .silver)
        #expect(Set(toast.ids) == ["four_figures", "five_figures"])
        #expect(toast.accessibilityLabel.hasPrefix("Trophy unlocked, Five Figures, silver."))
    }
}

extension AchievementLevelTests.Row: CustomTestStringConvertible {
    var testDescription: String { trophy }
}
