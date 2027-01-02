import AppKit
import Foundation
import MouthtypeTestSupport
import Testing

@testable import MouthtypeCore
@testable import MouthtypeMac

/// Home's date menu and plain questions, on made-up stores and a fixed clock.
@MainActor @Suite struct HomeHistorySearchTests {
    private static let zone = TimeZone(identifier: "America/New_York")!
    /// Noon on Wednesday 16 December 2026 in New York.
    private static let now = Date(timeIntervalSince1970: 1_797_440_400)

    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        calendar.firstWeekday = 1
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }

    @MainActor private final class Unlocked: ScreenStateReading {
        func sessionIsLocked() -> Bool? { false }
        func displayIsAsleep() -> Bool { false }
    }

    private let store: TranscriptStore

    init() throws {
        store = try TranscriptStore(url: TestScratch.folder("home-history-search").appendingPathComponent("history.sqlite"))
    }

    @discardableResult
    private func take(_ text: String, daysAgo: Double, secure: Bool = false, zone: TimeZone = HomeHistorySearchTests.zone) throws -> String {
        let id = try store.begin(
            DictationStart(
                startedAt: Self.now.addingTimeInterval(-daysAgo * 86_400), timeZone: zone,
                target: DictationTarget(isSecure: secure ? true : nil)))
        try store.recordInsertion(id, InsertionRecord(finalText: text))
        return id
    }

    private func model(observing: Bool = false) -> HomeLogModel {
        let model = HomeLogModel(observing: false)
        model.calendar = { Self.calendar }
        model.now = { Self.now }
        model.purgeCenter = NotificationCenter()
        model.store = store
        if observing { model.activate() }
        return model
    }

    private func date(_ month: Int, _ day: Int, year: Int = 2026) -> Date {
        Self.calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
    }

    private func recording(_ id: String, daysAgo: Double) -> RecoverableDictation {
        RecoverableDictation(
            id: id, startedAt: Self.now.addingTimeInterval(-daysAgo * 86_400), audioURL: URL(fileURLWithPath: "/tmp/\(id).wav"),
            seconds: 4, isPartial: false)
    }

    @Test func aQuestionWithLastWeekListsThatWeeksBudgetTakes() async throws {
        let inWeek = try take("The budget moved to Friday", daysAgo: 7)
        let alsoInWeek = try take("Budget review is done", daysAgo: 8)
        try take("Lunch order", daysAgo: 7)
        try take("This week's budget", daysAgo: 0)
        try take("An old budget", daysAgo: 30)
        try take("budget password", daysAgo: 7, secure: true)
        let model = model()
        model.range = .lastWeek
        model.query = "what did I say about the budget"
        await model.reload()
        #expect(model.takes.map(\.id) == [inWeek, alsoInWeek])
        #expect(model.plainWordsLine == "Searched again for \u{201C}budget\u{201D}")

        model.query = "what did I say about the budget review"
        await model.reload()
        #expect(model.takes.map(\.id) == [alsoInWeek])
        #expect(model.plainWordsLine == "Searched again for \u{201C}budget\u{201D} and \u{201C}review\u{201D}")

        // A cleared search keeps its rows up until the full list answers, without the line that explained them.
        model.query = ""
        #expect(!model.takes.isEmpty && model.plainWordsLine == nil)
        model.query = "budget"
        #expect(model.plainWordsLine == nil)
        await model.reload()
        #expect(model.takes.map(\.id) == [inWeek, alsoInWeek] && model.plainWordsLine == nil)

        #expect(await model.clearHistory())
        #expect(model.takes.isEmpty && model.plainWordsLine == nil)
        model.query = "what did I say about the budget"
        await model.reload()
        #expect(model.takes.isEmpty)
    }

    @Test func theRangeAloneNarrowsTheListAndAnyTimeBringsItBack() async throws {
        let today = try take("today", daysAgo: 0)
        let old = try take("old", daysAgo: 60)
        let model = model()
        await model.reload()
        #expect(model.takes.map(\.id) == [today, old])
        model.range = .today
        #expect(model.takes.isEmpty && model.emptyMessage == "Searching…", "rows outside the range stay off screen")
        await model.reload()
        #expect(model.takes.map(\.id) == [today])
        model.range = .anyTime
        await model.reload()
        #expect(model.takes.map(\.id) == [today, old])
    }

    @Test func clearingASearchAndDeletingFromTheRowKeepToTheRange() async throws {
        let today = try take("today", daysAgo: 0)
        let old = try take("old", daysAgo: 60)
        let model = model(observing: true)
        model.range = .today
        model.query = "zebra"
        await pollUntil { model.showsClearSearch }
        model.clearSearch()
        await pollUntil { model.takes.map(\.id) == [today] }
        #expect(model.range == .today && !model.showsClearSearch)
        let row = try #require(model.takes.first)
        model.requestDelete(row)
        #expect(model.confirmingDeleteID == today && model.takes.map(\.id) == [today])
        model.requestDelete(row)
        await pollUntil { model.takes.isEmpty && model.emptyMessage == "No takes today." }
        model.range = .anyTime
        await pollUntil { model.takes.map(\.id) == [old] }
        model.deactivate()
    }

    @Test func anEmptyRangeSaysWhatWasSearchedAndWhen() async throws {
        try take("budget", daysAgo: 0)
        let model = model()
        // Picked before the first answer: the outline of a never-used history has no place under a range.
        model.range = .today
        #expect(!model.showsFirstTimeOutline)
        await model.reload()
        let phrases: [(HistoryRange, String)] = [
            (.yesterday, "yesterday"), (.lastWeek, "last week"), (.lastMonth, "last month"),
            (.picked(date(12, 7), date(12, 1), calendar: Self.calendar), "from Dec 1 to Dec 7"),
            (.picked(date(12, 2), date(12, 2), calendar: Self.calendar), "on Dec 2"),
            (.picked(date(12, 2, year: 2025), date(12, 2, year: 2025), calendar: Self.calendar), "on Dec 2, 2025"),
        ]
        for (range, phrase) in phrases {
            model.query = ""
            model.range = range
            #expect(!model.showsFirstTimeOutline)
            await model.reload()
            #expect(model.emptyMessage == "No takes \(phrase).")
            #expect(!model.showsFirstTimeOutline)
            model.query = "zebra"
            await model.reload()
            #expect(model.emptyMessage == "No takes match \u{201C}zebra\u{201D} \(phrase).")
        }
        model.range = .today
        await model.reload()
        #expect(model.emptyMessage == "No takes match \u{201C}zebra\u{201D} today.")
        model.range = .thisWeek
        await model.reload()
        #expect(model.emptyMessage == "No takes match \u{201C}zebra\u{201D} this week.")
        model.range = .thisMonth
        await model.reload()
        #expect(model.emptyMessage == "No takes match \u{201C}zebra\u{201D} this month.")
    }

    /// Going back to Any time never leaves the old range's empty message under the new label.
    @Test func leavingAnEmptyRangeWaitsForTheAnswer() async throws {
        try take("old", daysAgo: 60)
        let model = model()
        model.range = .today
        await model.reload()
        model.range = .anyTime
        #expect(model.emptyMessage == "Searching…" && !model.showsFirstTimeOutline)
    }

    @Test func theMenuLabelNamesTheChosenRange() {
        let model = model()
        let labels: [(HistoryRange, String)] = [
            (.anyTime, "Any time"), (.today, "Today"), (.yesterday, "Yesterday"), (.thisWeek, "This week"), (.lastWeek, "Last week"),
            (.thisMonth, "This month"), (.lastMonth, "Last month"),
            (.picked(date(12, 7), date(12, 1), calendar: Self.calendar), "Dec 1 – Dec 7"),
            (.picked(date(12, 7), date(12, 7), calendar: Self.calendar), "Dec 7"),
            (.picked(date(12, 28, year: 2025), date(1, 3), calendar: Self.calendar), "Dec 28, 2025 – Jan 3, 2026"),
        ]
        for (range, label) in labels {
            model.range = range
            #expect(model.rangeLabel == label)
        }
    }

    @Test func showOlderTakesPagesInsideTheRange() async throws {
        for n in 0..<55 { try take("today \(n)", daysAgo: Double(n) / 1_000) }
        for n in 0..<60 { try take("old \(n)", daysAgo: 40 + Double(n) / 1_000) }
        let model = model(observing: true)
        model.range = .today
        await pollUntil { model.takes.count == 50 && model.hasMore }
        model.loadOlder()
        await pollUntil { model.takes.count == 55 }
        #expect(model.takes.count == 55 && !model.hasMore)
        model.deactivate()
        #expect(model.range == .today, "the range lasts as long as the search does")
    }

    @Test func audioWithNoTextKeepsToTheRange() async throws {
        // Made at 9 p.m. on the 15th here, which was already the 16th in Tokyo.
        let failed = try store.begin(
            DictationStart(startedAt: Self.now.addingTimeInterval(-15 * 3_600), timeZone: TimeZone(identifier: "Asia/Tokyo")!))
        try store.finish(failed, status: .failed)
        let model = model()
        // The scan reads the stored day with the row. A recording with no row has none.
        var stored = recording(failed, daysAgo: 15.0 / 24)
        stored.day = "2026-12-16"
        let found = [stored, recording("orphan-today", daysAgo: 0), recording("orphan-old", daysAgo: 30)]
        model.saved = { found }
        model.range = .today
        await model.reload()
        #expect(Set(model.takes.map(\.id)) == [failed, "orphan-today"])
        model.range = .yesterday
        await model.reload()
        #expect(model.takes.isEmpty)
        model.range = .anyTime
        await model.reload()
        #expect(model.takes.count == 3)
    }

    @Test func aSlowReadForAnotherRangeIsDropped() async throws {
        try take("today", daysAgo: 0)
        try take("old", daysAgo: 60)
        for start in [HistoryRange.anyTime, .lastMonth] {
            let model = model()
            model.range = start
            let stale = FetchProbe()
            defer { stale.release() }
            model.fetchRecent = { store, limit in
                let rows = try store.recentTakes(limit: limit)
                stale.hold()
                return rows
            }
            model.fetchMatches = { store, limit, query, days in
                let matches = try store.historyMatches(limit: limit, query: query, days: days)
                stale.hold()
                return matches
            }
            let reading = Task { @MainActor in await model.loadText() }
            await pollUntil { stale.started }
            model.range = .yesterday
            stale.release()
            await reading.value
            #expect(model.takes.isEmpty, "\(start)")
        }
    }

    @Test(arguments: [false, true])
    func aReadFromBeforeTheHistoryChangedIsDropped(clearing: Bool) async throws {
        try take("budget old news", daysAgo: 40)
        let model = model(observing: true)
        model.range = .lastMonth
        await pollUntil { model.takes.count == 1 }
        let stale = FetchProbe()
        defer { stale.release() }
        model.fetchMatches = { store, limit, query, days in
            let matches = try store.historyMatches(limit: limit, query: query, days: days)
            stale.hold()
            return matches
        }
        let reading = Task { @MainActor in await model.loadText() }
        await pollUntil { stale.started }
        // Retention writes without telling the model, so only the live list hears of it.
        if clearing { #expect(await model.clearHistory()) } else { try store.pruneText(olderThan: Self.now) }
        await pollUntil { model.takes.isEmpty }
        stale.release()
        await reading.value
        #expect(model.takes.isEmpty)
        model.deactivate()
    }

    @Test func lockingTheScreenDropsAReadThatIsStillOut() async throws {
        try take("budget", daysAgo: 0)
        let model = model()
        let workspace = NotificationCenter(), distributed = NotificationCenter()
        model.screen = ScreenInterruptionObserver(workspaceCenter: workspace, distributedCenter: distributed, state: Unlocked())
        model.range = .today
        let stale = FetchProbe()
        defer { stale.release() }
        model.fetchMatches = { store, limit, query, days in
            let matches = try store.historyMatches(limit: limit, query: query, days: days)
            stale.hold()
            return matches
        }
        let reading = Task { @MainActor in await model.loadText() }
        await pollUntil { stale.started }
        distributed.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        stale.release()
        await reading.value
        #expect(model.takes.isEmpty)
    }

    @Test func todayMovesOnWhenTheDayChanges() async throws {
        let first = try take("wednesday", daysAgo: 0)
        let next = try take("thursday", daysAgo: -1)
        let model = HomeLogModel(observing: false)
        let clock = TestCell(Self.now)
        model.calendar = { Self.calendar }
        model.now = { clock.value }
        model.purgeCenter = NotificationCenter()
        model.store = store
        model.range = .today
        model.activate()
        await pollUntil { model.takes.map(\.id) == [first] }
        clock.value = Self.now.addingTimeInterval(86_400)
        model.purgeCenter.post(name: .NSCalendarDayChanged, object: nil)
        await pollUntil { model.takes.map(\.id) == [next] }
        #expect(model.takes.map(\.id) == [next])
        model.deactivate()

        // Reopened the day after, with no notification: yesterday's rows are not shown as today's.
        clock.value = Self.now.addingTimeInterval(2 * 86_400)
        model.activate()
        #expect(model.takes.isEmpty)
        model.deactivate()
    }

    @Test(arguments: [
        Notification.Name.NSCalendarDayChanged, .NSSystemClockDidChange, .NSSystemTimeZoneDidChange, NSWorkspace.didWakeNotification,
    ])
    func todayIsWorkedOutAgainWhenTheClockMayHaveMoved(name: Notification.Name) async throws {
        let first = try take("wednesday", daysAgo: 0)
        let next = try take("thursday", daysAgo: -1)
        let model = HomeLogModel(observing: false)
        let clock = TestCell(Self.now)
        model.calendar = { Self.calendar }
        model.now = { clock.value }
        model.purgeCenter = NotificationCenter()
        model.wakeCenter = NotificationCenter()
        model.store = store
        model.range = .today
        model.activate()
        await pollUntil { model.takes.map(\.id) == [first] }
        clock.value = Self.now.addingTimeInterval(86_400)
        (name == NSWorkspace.didWakeNotification ? model.wakeCenter : model.purgeCenter).post(name: name, object: nil)
        await pollUntil(deadline: .seconds(3)) { model.takes.map(\.id) == [next] }
        model.deactivate()
    }

    @Test func pickedDaysStayPutWhenTheTimeZoneMoves() async throws {
        let picked = try take("the sixteenth", daysAgo: 0)
        try take("the fifteenth", daysAgo: 1)
        let model = model()
        let zone = TestCell(Self.zone)
        model.calendar = {
            var calendar = Self.calendar
            calendar.timeZone = zone.value
            return calendar
        }
        model.range = .picked(date(12, 16), date(12, 16), calendar: Self.calendar)
        // Noon in New York is already the 17th in Kiritimati, 19 hours ahead.
        zone.value = TimeZone(identifier: "Pacific/Kiritimati")!
        await model.reload()
        #expect(model.takes.map(\.id) == [picked])
        #expect(model.rangeLabel == "Dec 16")
    }

    /// Samoa skipped 30 December 2011, and a take can still be stored under it.
    @Test func aDayTheTimeZoneSkippedStillReadsAsItself() throws {
        let model = model()
        model.calendar = {
            var calendar = Self.calendar
            calendar.timeZone = TimeZone(identifier: "Pacific/Apia")!
            return calendar
        }
        model.range = .dates(HistoryDays(first: "2011-12-30", last: "2011-12-30"))
        #expect(model.rangeLabel == "Dec 30, 2011")
    }

    @Test func aNewSearchOrRangeDropsTheOldShowOlderTakes() async throws {
        for n in 0...HomeLogModel.limit { try take("older \(n)", daysAgo: Double(n) / 1_000) }
        let model = model()
        await model.reload()
        #expect(model.hasMore)
        model.query = "zebra"
        #expect(model.takes.isEmpty && !model.hasMore)
        model.query = ""
        await model.reload()
        #expect(model.hasMore)
        model.range = .lastMonth
        #expect(model.takes.isEmpty && !model.hasMore)
    }

    /// Going back to Any time or clearing a search keeps the old list on screen until the full one answers.
    @Test func showOlderTakesWaitsForTheAnswerToWhatIsAsked() async throws {
        for n in 0...HomeLogModel.limit { try take("older \(n)", daysAgo: 7 + Double(n) / 1_000) }
        let model = model()
        model.range = .lastWeek
        await model.reload()
        #expect(model.hasMore)
        model.range = .anyTime
        #expect(!model.takes.isEmpty && !model.hasMore)
        await model.reload()
        #expect(model.hasMore)
        model.query = "older"
        await model.reload()
        #expect(model.hasMore)
        model.query = ""
        #expect(!model.takes.isEmpty && !model.hasMore)
    }

    @Test func takesSitUnderTheDayTheyWereMade() async throws {
        // Made at 9 p.m. on the 15th here, which was already the 16th in Tokyo.
        let tokyo = TimeZone(identifier: "Asia/Tokyo")!
        try take("from tokyo", daysAgo: 15.0 / 24, zone: tokyo)
        let failed = try store.begin(DictationStart(startedAt: Self.now.addingTimeInterval(-16 * 3_600), timeZone: tokyo))
        try store.finish(failed, status: .failed)
        let model = model()
        var found = recording(failed, daysAgo: 16.0 / 24)
        found.day = "2026-12-16"
        model.saved = { [found] in [found] }
        model.range = .today
        await model.reload()
        let groups = HomeDayGroup.group(model.takes, now: Self.now, calendar: Self.calendar)
        #expect(groups.map(\.title) == ["Today"])
        #expect(groups.first?.takes.count == 2)
    }

    /// Text expired on 60 newer takes and their audio is gone too, so the first page has nothing to draw.
    @Test func rowsWithMissingAudioDoNotHideOlderTakes() async throws {
        for n in 0..<3 { try take("older \(n)", daysAgo: 10 + Double(n)) }
        for n in 0..<60 {
            let id = try store.begin(DictationStart(startedAt: Self.now.addingTimeInterval(-Double(n) * 60), timeZone: Self.zone))
            try store.recordCapture(id, CaptureRecord(audioPath: "/tmp/gone-\(id).wav"))
            try store.recordInsertion(id, InsertionRecord(finalText: "", keepsText: false))
        }
        let model = model()
        await model.reload()
        #expect(model.takes.isEmpty && model.hasMore)
        #expect(!model.showsFirstTimeOutline)
        #expect(model.emptyMessage == "Nothing to show in the newest takes.")
        model.loadOlder()
        await model.reload()
        #expect(model.takes.count == 3 && !model.hasMore)
    }

    @Test func searchWordsDoNotListEverySavedRecording() async throws {
        let id = try take("budget", daysAgo: 0)
        let model = model()
        var listed = 0
        model.saved = {
            listed += 1
            return []
        }
        model.completedAudio = { rows in
            rows.map {
                RecoverableDictation(
                    id: $0.id, startedAt: Self.now, audioURL: URL(fileURLWithPath: "/tmp/kept.wav"), seconds: 4, isPartial: false,
                    isCompleted: true)
            }
        }
        model.query = "budget"
        model.range = .today
        await model.reload()
        #expect(listed == 0)
        #expect(model.takes.map(\.id) == [id] && model.takes.first?.recoverable != nil)
        model.query = ""
        await model.reload()
        #expect(listed == 1)
    }

    @Test func theSearchRowWrapsTheTakesControlsBeforeItCutsAnything() {
        let wide = HomeSearchRow.place(width: 620, date: 110, controls: 110)
        #expect(wide.oneRow && wide.search == 320)
        let tight = HomeSearchRow.place(width: 522, date: 110, controls: 110)
        #expect(tight.oneRow && tight.search == 522 - 110 - 8 - 110 - 12)
        let long = HomeSearchRow.place(width: 522, date: 230, controls: 220)
        #expect(!long.oneRow && long.search == 522 - 230 - 8)
        #expect(HomeSearchRow.place(width: 800, date: 100, controls: 100).search == 320)
    }
}
