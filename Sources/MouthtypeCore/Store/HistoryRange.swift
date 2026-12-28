import Foundation

/// The days Home's date menu narrows history to. Nothing here reads the clock or the user's settings.
public enum HistoryRange: Equatable, Sendable {
    case anyTime, today, yesterday, thisWeek, lastWeek, thisMonth, lastMonth
    /// The days the user picked, fixed when they were picked.
    case dates(HistoryDays)

    /// Two picked dates, in either order, as the days they were in `calendar`, so a later time zone change can't move them.
    public static func picked(_ one: Date, _ other: Date, calendar: Calendar) -> HistoryRange {
        .dates(HistoryDays(first: day(for: min(one, other), calendar: calendar), last: day(for: max(one, other), calendar: calendar)))
    }

    /// The first and last day in range, nil for Any Time. Weeks and months are `calendar`'s, and the days are written the way
    /// `local_day` stores them, so a take stays on the day it was made where it was made.
    public func days(now: Date, calendar: Calendar) -> HistoryDays? {
        func span(_ first: Date, _ last: Date) -> HistoryDays {
            HistoryDays(first: Self.day(for: first, calendar: calendar), last: Self.day(for: last, calendar: calendar))
        }
        /// The week or month holding `date`, or with `back` the one before it.
        func period(_ unit: Calendar.Component, _ date: Date, back: Bool = false) -> HistoryDays {
            guard var interval = calendar.dateInterval(of: unit, for: date) else { return span(date, date) }
            // The second before this period starts is in the one before, whatever its length.
            if back, let before = calendar.dateInterval(of: unit, for: interval.start.addingTimeInterval(-1)) { interval = before }
            return span(interval.start, interval.end.addingTimeInterval(-1))
        }
        switch self {
        case .anyTime: return nil
        case .today: return span(now, now)
        case .yesterday:
            let before = calendar.startOfDay(for: now).addingTimeInterval(-1)
            return span(before, before)
        case .thisWeek: return period(.weekOfYear, now)
        case .lastWeek: return period(.weekOfYear, now, back: true)
        case .thisMonth: return period(.month, now)
        case .lastMonth: return period(.month, now, back: true)
        case .dates(let days): return days
        }
    }

    /// `date` as `local_day` writes it: Gregorian, in `calendar`'s time zone.
    public static func day(for date: Date, calendar: Calendar) -> String {
        Streaks.localDay(for: date, in: calendar.timeZone)
    }

    /// `calendar` in GMT, where no day is skipped. Stored days are shown and picked in it, whatever zone the Mac is in.
    public static func dayCalendar(_ calendar: Calendar) -> Calendar {
        var fixed = calendar
        fixed.timeZone = .gmt
        return fixed
    }

    /// Noon GMT on a stored day, to show or pick with `dayCalendar`. Nil if `day` isn't one.
    public static func date(for day: String) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return dayCalendar(Calendar(identifier: .gregorian))
            .date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
    }
}

/// An inclusive span of `local_day` values.
public struct HistoryDays: Equatable, Sendable {
    public var first: String
    public var last: String

    public init(first: String, last: String) {
        self.first = first
        self.last = last
    }

    public func contains(_ day: String) -> Bool { day >= first && day <= last }
}
