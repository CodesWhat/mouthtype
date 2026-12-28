import Foundation
import Testing

@testable import MouthtypeCore

struct HistoryRangeTests {
    private func calendar(
        _ zone: String = "America/New_York", firstWeekday: Int = 1, _ identifier: Calendar.Identifier = .gregorian
    ) -> Calendar {
        var calendar = Calendar(identifier: identifier)
        calendar.timeZone = TimeZone(identifier: zone)!
        calendar.firstWeekday = firstWeekday
        return calendar
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12, minute: Int = 0, zone: String = "America/New_York") -> Date {
        calendar(zone).date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func days(_ range: HistoryRange, _ now: Date, _ calendar: Calendar) -> String {
        range.days(now: now, calendar: calendar).map { "\($0.first) \($0.last)" } ?? "any"
    }

    @Test func anyTimeHasNoDays() {
        #expect(HistoryRange.anyTime.days(now: date(2026, 12, 28), calendar: calendar()) == nil)
    }

    @Test func daysAndMonthsCrossTheYear() {
        let now = date(2027, 1, 1)
        let us = calendar()
        #expect(days(.today, now, us) == "2027-01-01 2027-01-01")
        #expect(days(.yesterday, now, us) == "2026-12-31 2026-12-31")
        #expect(days(.thisMonth, now, us) == "2027-01-01 2027-01-31")
        #expect(days(.lastMonth, now, us) == "2026-12-01 2026-12-31")
    }

    @Test func weeksStartWhereTheCalendarSays() {
        let now = date(2027, 1, 1)
        #expect(days(.thisWeek, now, calendar(firstWeekday: 1)) == "2026-12-27 2027-01-02")
        #expect(days(.lastWeek, now, calendar(firstWeekday: 1)) == "2026-12-20 2026-12-26")
        #expect(days(.thisWeek, now, calendar(firstWeekday: 2)) == "2026-12-28 2027-01-03")
        #expect(days(.lastWeek, now, calendar(firstWeekday: 2)) == "2026-12-21 2026-12-27")
        // The first day of a week belongs to that week, the day before to the one before it.
        #expect(days(.thisWeek, date(2026, 12, 28, hour: 0), calendar(firstWeekday: 2)) == "2026-12-28 2027-01-03")
        #expect(days(.thisWeek, date(2026, 12, 27, hour: 23), calendar(firstWeekday: 2)) == "2026-12-21 2026-12-27")
    }

    @Test func monthEndsFollowTheMonth() {
        #expect(days(.lastMonth, date(2028, 3, 31), calendar()) == "2028-02-01 2028-02-29")
        #expect(days(.lastMonth, date(2027, 3, 31), calendar()) == "2027-02-01 2027-02-28")
        #expect(days(.lastMonth, date(2027, 5, 1, hour: 0), calendar()) == "2027-04-01 2027-04-30")
    }

    @Test func daylightSavingDoesNotShiftADay() {
        let us = calendar()
        // Clocks went forward on Sunday 14 March 2027.
        #expect(days(.yesterday, date(2027, 3, 15, hour: 0, minute: 30), us) == "2027-03-14 2027-03-14")
        #expect(days(.thisWeek, date(2027, 3, 15), us) == "2027-03-14 2027-03-20")
        #expect(days(.lastWeek, date(2027, 3, 15), us) == "2027-03-07 2027-03-13")
        #expect(days(.today, date(2027, 3, 14, hour: 23, minute: 30), us) == "2027-03-14 2027-03-14")
        // Back on 1 November 2026.
        #expect(days(.yesterday, date(2026, 11, 2, hour: 0, minute: 30), us) == "2026-11-01 2026-11-01")
        #expect(days(.lastMonth, date(2026, 11, 1), us) == "2026-10-01 2026-10-31")
        // Cuba skips midnight itself, so that day starts at 1:00.
        let cuba = calendar("America/Havana")
        let noon = date(2027, 3, 14, zone: "America/Havana")
        #expect(days(.today, noon, cuba) == "2027-03-14 2027-03-14")
        #expect(days(.yesterday, noon, cuba) == "2027-03-13 2027-03-13")
        #expect(days(.thisWeek, noon, cuba) == "2027-03-14 2027-03-20")
        #expect(days(.lastWeek, noon, cuba) == "2027-03-07 2027-03-13")
    }

    @Test func pickedDaysAreSwappedWhenBackwards() {
        let now = date(2026, 12, 28)
        #expect(days(.picked(date(2026, 12, 1), date(2026, 12, 7), calendar: calendar()), now, calendar()) == "2026-12-01 2026-12-07")
        #expect(days(.picked(date(2026, 12, 7), date(2026, 12, 1), calendar: calendar()), now, calendar()) == "2026-12-01 2026-12-07")
        #expect(days(.picked(date(2026, 12, 7, hour: 1), date(2026, 12, 7, hour: 23), calendar: calendar()), now, calendar()) == "2026-12-07 2026-12-07")
    }

    @Test func anotherCalendarStillWritesStoredDays() {
        let buddhist = calendar(firstWeekday: 1, .buddhist)
        #expect(days(.today, date(2026, 12, 28), buddhist) == "2026-12-28 2026-12-28")
        #expect(days(.lastMonth, date(2026, 12, 28), buddhist) == "2026-11-01 2026-11-30")
    }
}
