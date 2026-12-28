import Foundation
import Testing
@testable import MouthtypeMac

@Suite struct HomeDayGroupTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func take(_ id: String, _ date: Date) -> HomeTake {
        HomeTake(id: id, startedAt: date, text: id, appName: nil, recoverable: nil)
    }

    @Test func groupsByDayKeepingNewestFirstOrder() {
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 15))!
        let takes = [
            take("a", now.addingTimeInterval(-60)),
            take("b", now.addingTimeInterval(-3600)),
            take("c", now.addingTimeInterval(-86_400)),
            take("d", now.addingTimeInterval(-86_400 * 5)),
        ]
        let groups = HomeDayGroup.group(takes, now: now, calendar: calendar)
        #expect(groups.map(\.title).prefix(2) == ["Today", "Yesterday"])
        #expect(groups.map { $0.takes.map(\.id) } == [["a", "b"], ["c"], ["d"]])
        #expect(groups[2].title != "Today" && groups[2].title != "Yesterday")
    }

    /// After travel a later take can carry an earlier day, and each day still gets one heading.
    @Test func groupsByTheStoredDayOnce() {
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 15))!
        func take(_ id: String, hoursAgo: Double, day: String) -> HomeTake {
            var take = self.take(id, now.addingTimeInterval(-hoursAgo * 3_600))
            take.day = day
            return take
        }
        let groups = HomeDayGroup.group(
            [take("a", hoursAgo: 1, day: "2026-10-19"), take("b", hoursAgo: 2, day: "2026-10-20"), take("c", hoursAgo: 3, day: "2026-10-19")],
            now: now, calendar: calendar)
        #expect(groups.map(\.title) == ["Today", "Yesterday"])
        #expect(groups.map { $0.takes.map(\.id) } == [["b"], ["a", "c"]])
    }

    /// Samoa skipped 30 December 2011, and a take can still be stored under it.
    @Test func aDayTheTimeZoneSkippedKeepsItsOwnHeading() {
        var apia = calendar
        apia.timeZone = TimeZone(identifier: "Pacific/Apia")!
        var skipped = take("a", Date(timeIntervalSince1970: 1_325_239_000))
        skipped.day = "2011-12-30"
        var after = take("b", Date(timeIntervalSince1970: 1_325_282_400))
        after.day = "2011-12-31"
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 15))!
        let groups = HomeDayGroup.group([after, skipped], now: now, calendar: apia)
        #expect(groups.map(\.id) == ["2011-12-31", "2011-12-30"])
        #expect(groups.map(\.title).last?.contains("30") == true)
        #expect(HomeListItem.items(groups).map(\.id).contains("day-2011-12-30"))
    }

    @MainActor @Test func aCheckboxIsNamedByItsRowsTimeAndDayHeading() {
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 15))!
        var traveled = take("a", now.addingTimeInterval(-3_600))
        traveled.day = "2026-10-19"
        #expect(
            HomePage.selectionLabel(traveled, now: now, calendar: calendar)
                == "Select take at \(HomeTakeRow.time(traveled)), Yesterday")
    }

    @Test func emptyInputMakesNoGroups() {
        #expect(HomeDayGroup.group([], now: Date(), calendar: calendar).isEmpty)
    }
}
