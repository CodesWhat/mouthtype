import Foundation

/// The set: achievements worked out from data the app already keeps, plus the few that count a local action. Pure, so each entry is tested on
/// fixtures. Copy is the approved deadpan wording from the design doc.
public enum AchievementCatalog {
    public static let all: [AchievementDefinition] = firstSteps + volume + streaks + speed + craft + hidden

    public static func definition(id: String) -> AchievementDefinition? { all.first { $0.id == id } }

    /// The levels that arrived with leveled trophies. Whoever already meets one when they update gets it silently.
    public static let addedLevelIDs: Set<String> = [
        "seven_figures", "five_thousand_takes", "ten_thousand_takes", "long_story", "keynote", "audiobook", "motormouth", "blur",
        "half_day_back", "week_back", "copy_chief", "final_cut", "remix", "shape_shifter", "alchemist", "first_snippet", "boilerplate",
        "copy_machine", "name_dropper", "spelling_bee", "walking_dictionary", "making_rounds", "everywhere", "omnipresent",
        "look_no_hands", "free_range", "hands_retired",
    ]

    /// The counts the log is asked for the first day of, per trophy.
    static let longestWordLevels = [150, 300, 600, 1_000]
    static let wpmLevels = [150, 200, 225, 250]
    static let appLevels = [5, 10, 15]
    static let handsFreeLevels = [25, 100, 500]
    static let snippetLevels = [1, 50, 200]
    static let spellingLevels = [10, 25, 50]
    static let voiceEditLevels = [1, 25, 100, 250]
    static let transformLevels = [1, 25, 100, 250]

    // MARK: Entries

    private static let firstSteps: [AchievementDefinition] = [
        entry("first_words", .full, "First Words", "Congrats, your mouth is now a keyboard.") { input in
            let takes = input.report.dictationCount
            return reading(Double(takes), 1, "Say your first words", day: input.report.firstDay)
        },
        entry("hands_free", .bronze, "Hands Free", "Hands off the keys. Mouth on the job.", trophy: "hands") { input in
            reading(Double(input.extras.handsFreeCount), 1, "Start a take hands free", day: input.extras.handsFreeFirstDay)
        },
        handsEntry("look_no_hands", .silver, "Look, No Hands", "25 hands-free takes. The keys barely remember you.", 25),
        handsEntry("free_range", .gold, "Free Range", "100 hands-free takes. Arms crossed, still working.", 100),
        handsEntry("hands_retired", .full, "Hands Retired", "500 hands-free takes. Your hands have taken up hobbies.", 500),
        entry("many_apps", .bronze, "Many Apps, One Voice", "One mouth, three apps. Busy mouth.", trophy: "apps") { input in
            reading(Double(input.extras.distinctApps), 3, "\(min(input.extras.distinctApps, 3)) of 3\u{a0}apps", day: input.extras.thirdAppDay)
        },
        appsEntry("making_rounds", .silver, "Making the Rounds", "Five apps. Nowhere is safe from your voice.", 5),
        appsEntry("everywhere", .gold, "Everywhere at Once", "Ten apps. Your keyboard is now decorative.", 10),
        appsEntry("omnipresent", .full, "Omnipresent", "15 apps. Is there anything you still type in?", 15),
    ]

    private static let volume: [AchievementDefinition] = [
        wordsEntry("four_figures", .bronze, "Four Figures", "1,000 words and your keyboard didn't feel a thing.", 1_000),
        wordsEntry("five_figures", .silver, "Five Figures", "10,000 words. Your keyboard filed for early retirement.", 10_000),
        wordsEntry("six_figures", .gold, "Six Figures", "100,000 words. Your keyboard is gathering dust.", 100_000),
        wordsEntry("seven_figures", .full, "Seven Figures", "1,000,000 words. Your keyboard is legally dead.", 1_000_000),
        takesEntry("hundred_takes", .bronze, "Hundred Takes", "100 takes. That's a lot of \"testing, testing\".", 100),
        takesEntry("thousand_takes", .silver, "Thousand Takes", "1,000 takes. Your mic has heard it all.", 1_000),
        takesEntry("five_thousand_takes", .gold, "Five Thousand Takes", "5,000 takes. Your mic knows your breathing.", 5_000),
        takesEntry("ten_thousand_takes", .full, "Ten Thousand Takes", "10,000 takes. Your mic would like a day off.", 10_000),
        longestEntry("long_story", .bronze, "Long Story", "150 words in one take. You had more to say than expected.", 150),
        longestEntry("monologue", .silver, "Monologue", "300 words in one take. Someone get this person a podium.", 300),
        longestEntry("keynote", .gold, "Keynote", "600 words in one take. There were no slides.", 600),
        longestEntry("audiobook", .full, "Audiobook", "1,000 words in one take. That's chapter one.", 1_000),
    ]

    private static let streaks: [AchievementDefinition] = [
        streakEntry("three_row", .bronze, "Three in a Row", "Three days running. A habit is hatching.", 3),
        streakEntry("no_days_off", .silver, "No Days Off", "Seven days straight. Even your mouth works weekends.", 7),
        streakEntry("month", .gold, "Month of Mouths", "30 days running. The flame is yours, don't let it out.", 30),
        streakEntry("century", .full, "Century", "100 days in a row. Longer than most New Year's resolutions.", 100),
    ]

    private static let speed: [AchievementDefinition] = [
        wpmEntry("fast_talker", .bronze, "Fast Talker", "150 words a minute. A typist is still on sentence one.", 150),
        wpmEntry("auctioneer", .silver, "Auctioneer", "200 words a minute. Going once, going twice, sold.", 200),
        wpmEntry("motormouth", .gold, "Motormouth", "225 words a minute. Breathing is optional.", 225),
        wpmEntry("blur", .full, "Blur", "250 words a minute. Your lips left a vapor trail.", 250),
        entry("triple_speed", .full, "Triple Speed", "You talk three times faster than you type. Typing is jealous.") { input in
            guard let average = input.report.averageWPM, input.report.typingWPM > 0 else {
                return reading(0, 3, "Average speed needs a few longer takes", day: nil)
            }
            let ratio = average / input.report.typingWPM
            return reading(ratio, 3, "Average speed is \(String(format: "%.1f", ratio))x your typing", day: nil)
        },
        savedEntry("hour_back", .bronze, "An Hour Back", "One hour saved. Go do something with it.", 60),
        savedEntry("half_day_back", .silver, "Half a Day Back", "Four hours saved. Take a long lunch.", 240),
        savedEntry("workday_back", .gold, "A Workday Back", "Eight hours saved. Tell your boss you finished early.", 480),
        savedEntry("week_back", .full, "A Week Back", "40 hours saved. You owe yourself a vacation.", 2_400),
    ]

    private static let craft: [AchievementDefinition] = [
        entry("honest_baseline", .full, "Honest Baseline", "You timed your typing. Now the comparison is fair.") { input in
            reading(input.extras.calibrated ? 1 : 0, 1, "Take the typing test at the bottom of this page", day: nil)
        },
        entry("second_draft", .bronze, "Second Draft", "You said what to fix and it got fixed. No cursor involved.", trophy: "voice") {
            input in
            let counters = input.extras.counters
            return reading(
                Double(counters.voiceEdits), 1, "Edit a selection by voice. Counted from install.",
                day: counters.day(.voiceEdits, reaching: 1))
        },
        voiceEntry("editor", .silver, "Editor", "25 voice edits. Your mouse is getting lonely.", 25),
        voiceEntry("copy_chief", .gold, "Copy Chief", "100 voice edits. The red pen is jealous.", 100),
        voiceEntry("final_cut", .full, "Final Cut", "250 voice edits. No first draft gets out alive.", 250),
        entry("reworded", .bronze, "Reworded", "Same idea, new wording. You never touched a key.", trophy: "transforms") { input in
            let counters = input.extras.counters
            return reading(
                Double(counters.transforms), 1, "Run a transform on a selection. Counted from install.",
                day: counters.day(.transforms, reaching: 1))
        },
        transformEntry("remix", .silver, "Remix", "25 transforms. Same ideas, better outfits.", 25),
        transformEntry("shape_shifter", .gold, "Shape Shifter", "100 transforms. Your sentences never sit still.", 100),
        transformEntry("alchemist", .full, "Alchemist", "250 transforms. Rough notes in, gold out.", 250),
        entry("proper_noun", .bronze, "Proper Noun", "Saved a spelling. It'll get that name right from now on.", trophy: "spellings") {
            input in
            reading(Double(input.extras.rememberedCount), 1, "No spellings saved yet", day: input.extras.firstRememberedDay)
        },
        spellingEntry("name_dropper", .silver, "Name Dropper", "10 spellings saved. You know some people.", 10),
        spellingEntry("spelling_bee", .gold, "Spelling Bee", "25 spellings saved. The buzzer stays quiet.", 25),
        spellingEntry("walking_dictionary", .full, "Walking Dictionary", "50 spellings saved. Webster would like a word.", 50),
        entry("first_snippet", .bronze, "First Snippet", "Said a little, got a lot. Cheating, but allowed.", trophy: "snippets") {
            input in
            reading(Double(input.extras.snippetCount), 1, "Expand a snippet", day: input.extras.day("snippets", reaching: 1))
        },
        entry("shortcut", .silver, "Shortcut Taken", "10 snippets expanded. A few words, a whole paragraph.", trophy: "snippets") {
            input in
            reading(
                Double(input.extras.snippetCount), 10, "\(min(input.extras.snippetCount, 10)) of 10\u{a0}snippets",
                day: input.extras.snippetTenthDay)
        },
        snippetEntry("boilerplate", .gold, "Boilerplate", "50 snippets. Repeating yourself is someone else's job.", 50),
        snippetEntry("copy_machine", .full, "Copy Machine", "200 snippets. The paperwork writes itself.", 200),
    ]

    private static let hidden: [AchievementDefinition] = [
        entry("night_owl", .full, "Night Owl", "Dictating in the middle of the night. Hoo does that? You.", hidden: true) { input in
            reading(input.extras.nightOwlDay == nil ? 0 : 1, 1, "", day: input.extras.nightOwlDay)
        },
        entry("filibuster", .full, "Filibuster", "Five minutes in one take. Senate material.", hidden: true) { input in
            reading(Double(input.extras.longestDurationMs ?? 0), 300_000, "", day: input.extras.longestDurationDay)
        },
        entry("welcome_back", .full, "Welcome Back", "A month away and you're back. We kept your seat warm.", hidden: true) { input in
            let day = returnDay(input.extras.days, gapDays: 30)
            return reading(day == nil ? 0 : 1, 1, "", day: day)
        },
    ]

    // MARK: Builders

    private static func entry(
        _ id: String, _ tier: AchievementTier, _ name: String, _ copy: String, trophy: String? = nil,
        hidden: Bool = false, read: @escaping @Sendable (AchievementInput) -> AchievementReading
    ) -> AchievementDefinition {
        AchievementDefinition(id: id, trophy: trophy ?? id, tier: tier, isHidden: hidden, name: name, copy: copy, read: read)
    }

    private static func reading(_ value: Double, _ target: Double, _ line: String, day: String?) -> AchievementReading {
        AchievementReading(value: value, target: target, line: line, day: day)
    }

    /// "7 of 25 spellings", never past the target.
    private static func progress(_ value: Int, _ target: Int, _ unit: String) -> String {
        "\(number(min(value, target))) of \(number(target))\u{a0}\(unit)"
    }

    private static func wordsEntry(_ id: String, _ tier: AchievementTier, _ name: String, _ copy: String, _ target: Int) -> AchievementDefinition {
        entry(id, tier, name, copy, trophy: "words") { input in
            let words = input.report.wordsAllTime
            return reading(
                Double(words), Double(target), progress(words, target, "words"),
                day: crossingDay(input.extras.days, target: target) { $0.words })
        }
    }

    private static func takesEntry(_ id: String, _ tier: AchievementTier, _ name: String, _ copy: String, _ target: Int) -> AchievementDefinition {
        entry(id, tier, name, copy, trophy: "takes") { input in
            let takes = input.report.dictationCount
            return reading(
                Double(takes), Double(target), progress(takes, target, "takes"),
                day: crossingDay(input.extras.days, target: target) { $0.takes })
        }
    }

    private static func longestEntry(_ id: String, _ tier: AchievementTier, _ name: String, _ copy: String, _ target: Int) -> AchievementDefinition {
        entry(id, tier, name, copy, trophy: "longest") { input in
            let words = input.report.longestDictation?.words ?? 0
            return reading(
                Double(words), Double(target), "Longest take is \(number(words)) of \(number(target))\u{a0}words",
                day: input.extras.day("longest", reaching: target) ?? input.records.longestDictation?.setOn)
        }
    }

    private static func streakEntry(_ id: String, _ tier: AchievementTier, _ name: String, _ copy: String, _ target: Int) -> AchievementDefinition {
        entry(id, tier, name, copy, trophy: "streak") { input in
            let longest = input.report.longestStreakDays
            return reading(
                Double(longest), Double(target), progress(longest, target, "days"),
                day: streakDay(input.extras.days, length: target))
        }
    }

    private static func wpmEntry(_ id: String, _ tier: AchievementTier, _ name: String, _ copy: String, _ target: Int) -> AchievementDefinition {
        entry(id, tier, name, copy, trophy: "wpm") { input in
            guard let best = input.report.bestWPM else {
                return reading(0, Double(target), "Needs a take of \(StatsEngine.minWPMWords)+\u{a0}words and \(StatsEngine.minWPMDurationMs / 1_000)+\u{a0}seconds", day: nil)
            }
            return reading(
                best, Double(target), "Best is \(Int(best.rounded(.down))) of \(target)\u{a0}WPM",
                day: input.extras.day("wpm", reaching: target) ?? input.records.wpm?.setOn)
        }
    }

    private static func savedEntry(_ id: String, _ tier: AchievementTier, _ name: String, _ copy: String, _ targetMinutes: Int) -> AchievementDefinition {
        entry(id, tier, name, copy, trophy: "saved") { input in
            let saved = input.report.minutesSaved
            return reading(
                saved, Double(targetMinutes), "\(hoursAndMinutes(min(saved, Double(targetMinutes)))) of \(hoursAndMinutes(Double(targetMinutes))) saved",
                day: savedDay(input.extras.days, typingWPM: input.report.typingWPM, minutes: Double(targetMinutes)))
        }
    }

    private static func handsEntry(_ id: String, _ tier: AchievementTier, _ name: String, _ copy: String, _ target: Int) -> AchievementDefinition {
        entry(id, tier, name, copy, trophy: "hands") { input in
            let count = input.extras.handsFreeCount
            return reading(
                Double(count), Double(target), progress(count, target, "hands-free takes"),
                day: input.extras.day("hands", reaching: target))
        }
    }

    private static func appsEntry(_ id: String, _ tier: AchievementTier, _ name: String, _ copy: String, _ target: Int) -> AchievementDefinition {
        entry(id, tier, name, copy, trophy: "apps") { input in
            let count = input.extras.distinctApps
            return reading(Double(count), Double(target), progress(count, target, "apps"), day: input.extras.day("apps", reaching: target))
        }
    }

    private static func voiceEntry(_ id: String, _ tier: AchievementTier, _ name: String, _ copy: String, _ target: Int) -> AchievementDefinition {
        entry(id, tier, name, copy, trophy: "voice") { input in
            let counters = input.extras.counters
            return reading(
                Double(counters.voiceEdits), Double(target), "\(progress(counters.voiceEdits, target, "voice edits")), counted from install",
                day: counters.day(.voiceEdits, reaching: target))
        }
    }

    private static func transformEntry(_ id: String, _ tier: AchievementTier, _ name: String, _ copy: String, _ target: Int) -> AchievementDefinition {
        entry(id, tier, name, copy, trophy: "transforms") { input in
            let counters = input.extras.counters
            return reading(
                Double(counters.transforms), Double(target), "\(progress(counters.transforms, target, "transforms")), counted from install",
                day: counters.day(.transforms, reaching: target))
        }
    }

    private static func spellingEntry(_ id: String, _ tier: AchievementTier, _ name: String, _ copy: String, _ target: Int) -> AchievementDefinition {
        entry(id, tier, name, copy, trophy: "spellings") { input in
            let count = input.extras.rememberedCount
            return reading(
                Double(count), Double(target), progress(count, target, "spellings"), day: input.extras.day("spellings", reaching: target))
        }
    }

    private static func snippetEntry(_ id: String, _ tier: AchievementTier, _ name: String, _ copy: String, _ target: Int) -> AchievementDefinition {
        entry(id, tier, name, copy, trophy: "snippets") { input in
            let count = input.extras.snippetCount
            return reading(
                Double(count), Double(target), progress(count, target, "snippets"), day: input.extras.day("snippets", reaching: target))
        }
    }

    // MARK: Dates for a backfill

    /// The first day the running total of `value` reached `target`.
    static func crossingDay(_ days: [AchievementExtras.Day], target: Int, value: (AchievementExtras.Day) -> Int) -> String? {
        var total = 0
        for day in days {
            total += value(day)
            if total >= target { return day.day }
        }
        return nil
    }

    /// The day a run of consecutive local days first reached `length`.
    static func streakDay(_ days: [AchievementExtras.Day], length: Int) -> String? {
        var run = 0
        var previous: Int?
        for day in days {
            guard let number = Streaks.dayNumber(day.day) else { continue }
            run = previous.map { number == $0 + 1 } == true ? run + 1 : 1
            previous = number
            if run >= length { return day.day }
        }
        return nil
    }

    /// The first day the running minutes saved reached `minutes`, worked the way `StatsReport.minutesSaved` is.
    static func savedDay(_ days: [AchievementExtras.Day], typingWPM: Double, minutes: Double) -> String? {
        guard typingWPM > 0 else { return nil }
        var typing = 0.0, speaking = 0.0
        for day in days {
            typing += Double(day.timedWords) / typingWPM
            speaking += Double(day.timedMs) / 60_000
            if typing - speaking >= minutes { return day.day }
        }
        return nil
    }

    /// The first day that follows at least `gapDays` whole days with no words.
    static func returnDay(_ days: [AchievementExtras.Day], gapDays: Int) -> String? {
        var previous: Int?
        for day in days {
            guard let number = Streaks.dayNumber(day.day) else { continue }
            if let previous, number - previous - 1 >= gapDays { return day.day }
            previous = number
        }
        return nil
    }

    // MARK: Text

    static func number(_ value: Int) -> String { value.formatted(.number.locale(Locale(identifier: "en_US"))) }

    /// "1 h 11 min", "8 h", "45 min", each unbreakable.
    static func hoursAndMinutes(_ minutes: Double) -> String {
        let total = Int(minutes.rounded(.down))
        let hours = total / 60, rest = total % 60
        // No-break spaces, so a number never wraps away from its unit.
        if hours == 0 { return "\(rest)\u{a0}min" }
        return rest == 0 ? "\(hours)\u{a0}h" : "\(hours)\u{a0}h\u{a0}\(rest)\u{a0}min"
    }
}
