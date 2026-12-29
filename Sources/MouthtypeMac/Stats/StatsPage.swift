import SwiftUI
import MouthtypeCore

/// The Stats sidebar page: live numbers from the model, or a plain empty state when there is no history yet.
struct StatsHostPage: View {
    var model: StatsModel

    /// Today's tape shows whenever there is a take today, even when the history is only audio with no transcript.
    static func showsTape(_ snapshot: StatsSnapshot) -> Bool { !snapshot.todayTakes.isEmpty }

    var body: some View {
        // Once a minute, so the Now marker on the tape keeps up without a reload.
        TimelineView(.periodic(from: .now, by: 60)) { _ in
            // The model's clock and zone, which are the system's unless a test or the screenshot renders set them.
            let (date, zone) = (model.now(), model.timeZoneProvider())
            // One typing speed card under whatever is above it, so an open test survives history appearing, being cleared or
            // failing to read.
            VStack(alignment: .leading, spacing: 0) {
                if let page = page(at: date) {
                    page.overview
                } else {
                    VStack(alignment: .leading, spacing: StatsPage.groupGap) {
                        Text(model.error ?? HomeStats.emptyText)
                            .font(DesignFont.sans(15)).foregroundStyle(model.error == nil ? DesignPalette.ink : DesignPalette.danger)
                            .fixedSize(horizontal: false, vertical: true)
                        if let snapshot = model.snapshot, Self.showsTape(snapshot) {
                            StatsTapeSection(
                                takes: snapshot.todayTakes,
                                nowSeconds: StatsTimeline.secondsIntoDay(of: date, in: zone),
                                typingWPM: snapshot.report.typingWPM)
                        }
                    }
                }
                TypingCalibrationCard(model: model.calibration)
                    .padding(.top, StatsPage.groupGap)
                if let page = page(at: date) {
                    page.footer
                } else {
                    AchievementShelfCard(
                        model: model.achievements, today: StatsTimeline.localDay(for: Date(), in: .autoupdatingCurrent), isEmptyState: true
                    )
                    .padding(.top, StatsPage.groupGap)
                }
            }
        }
    }

    /// The page with numbers, once there is history to show.
    private func page(at date: Date) -> StatsPage? {
        guard let snapshot = model.snapshot, snapshot.hasHistory else { return nil }
        return StatsPage(snapshot: snapshot, now: date, timeZone: model.timeZoneProvider(), achievements: model.achievements, calibration: model.calibration)
    }
}

/// The Stats page from one `StatsSnapshot`: the time saved, four totals, today's tape, three columns, high scores and the latest
/// trophies, the typing speed and the whole shelf. Nothing is shortened: text wraps and the page scrolls.
struct StatsPage: View {
    nonisolated static let groupGap: CGFloat = 40
    nonisolated static let columnGap: CGFloat = 40

    let snapshot: StatsSnapshot
    var now: Date = Date()
    var timeZone: TimeZone = .autoupdatingCurrent
    /// The trophy model. Nil draws no trophies.
    var achievements: AchievementModel?
    /// The typing test. Nil draws no typing speed row.
    var calibration: TypingCalibrationModel?

    private var report: StatsReport { snapshot.report }
    private var today: String { StatsTimeline.localDay(for: now, in: timeZone) }
    private var nowSeconds: Int { StatsTimeline.secondsIntoDay(of: now, in: timeZone) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            overview
            if let calibration { TypingCalibrationCard(model: calibration).padding(.top, Self.groupGap) }
            footer
        }
    }

    /// Everything above the typing speed card.
    var overview: some View {
        VStack(alignment: .leading, spacing: 0) {
            StatsHero(report: report).padding(.top, 4)
            StatsTapeSection(takes: snapshot.todayTakes, nowSeconds: nowSeconds, typingWPM: report.typingWPM).statsSection()
                .padding(.top, Self.groupGap)
            StatsColumns(minimumColumnWidth: 160) {
                StatsSpeedColumn(report: report).statsSection(fillsHeight: true)
                StatsStreakColumn(daily: snapshot.daily, current: report.currentStreakDays, longest: report.longestStreakDays).statsSection(fillsHeight: true)
                StatsDayColumn(hourly: snapshot.hourlyWords).statsSection(fillsHeight: true)
            }
            .padding(.top, Self.groupGap)
            StatsColumns(minimumColumnWidth: 300) {
                StatsHighScores(records: snapshot.records, today: today).statsSection(fillsHeight: true)
                if let achievements { StatsRecentTrophies(model: achievements, today: today).statsSection(fillsHeight: true) }
            }
            .padding(.top, Self.groupGap)
        }
    }

    /// Everything below it.
    var footer: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Worked out on this Mac. Nothing is sent anywhere.")
                .font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                .fixedSize(horizontal: false, vertical: true).padding(.top, 10)
                .help("Everything here is worked out on this Mac from your own log. Nothing is shared or sent anywhere, and takes from password fields are never counted.")
            if snapshot.hasHistory { StatsPictureButton(report: report).padding(.top, 10) }
            if let achievements { AchievementShelfCard(model: achievements, today: today).padding(.top, Self.groupGap) }
        }
    }
}

/// Columns of equal width side by side, each as tall as the tallest, stacked at their own heights when the page is too narrow for all of them.
struct StatsColumns: Layout {
    var minimumColumnWidth: CGFloat
    var spacing: CGFloat = StatsPage.columnGap
    var stackedSpacing: CGFloat = StatsPage.groupGap

    private func columnWidth(_ width: CGFloat, count: Int) -> CGFloat? {
        let count = CGFloat(max(1, count))
        let each = (width - spacing * (count - 1)) / count
        return each >= minimumColumnWidth ? each : nil
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? DesignFrame.columnWidth
        if let each = columnWidth(width, count: subviews.count) {
            let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: each, height: nil)).height }
            return CGSize(width: width, height: heights.max() ?? 0)
        }
        let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        return CGSize(width: width, height: heights.reduce(0, +) + stackedSpacing * CGFloat(max(0, subviews.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        if let each = columnWidth(bounds.width, count: subviews.count) {
            for (index, view) in subviews.enumerated() {
                view.place(
                    at: CGPoint(x: bounds.minX + CGFloat(index) * (each + spacing), y: bounds.minY), anchor: .topLeading,
                    proposal: ProposedViewSize(width: each, height: bounds.height))
            }
        } else {
            var y = bounds.minY
            for view in subviews {
                let height = view.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
                view.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: height))
                y += height + stackedSpacing
            }
        }
    }
}

/// The small heading over a column or group.
struct StatsHeading: View {
    let text: String
    var size: CGFloat = 14.5
    init(_ text: String, size: CGFloat = 14.5) { (self.text, self.size) = (text, size) }

    var body: some View {
        Text(text).font(DesignFont.sans(size, .semibold)).foregroundStyle(DesignPalette.ink)
            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
    }
}

@MainActor private func secondary(_ text: String, size: CGFloat = 13) -> some View {
    Text(text).font(DesignFont.sans(size)).foregroundStyle(DesignPalette.sideGlyph).fixedSize(horizontal: false, vertical: true)
}

/// Short bars along a baseline, one per day or hour.
struct StatsBars: View {
    let values: [Int]
    /// The bar drawn in the accent.
    let highlight: Int?

    var body: some View {
        let top = max(1, values.max() ?? 1)
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(values.indices, id: \.self) { index in
                RoundedRectangle(cornerRadius: 2)
                    .fill(index == highlight ? DesignPalette.accentMark : DesignPalette.barMuted)
                    .frame(maxWidth: .infinity)
                    // An empty day or hour draws nothing, except the highlighted one, which marks where today is.
                    .frame(height: values[index] == 0 ? 2 : max(3, 56 * CGFloat(values[index]) / CGFloat(top)))
                    .opacity(values[index] == 0 && index != highlight ? 0 : 1)
            }
        }
        .frame(height: 56, alignment: .bottom)
    }
}

private struct StatsAxis: View {
    let labels: [String]

    var body: some View {
        HStack {
            ForEach(labels.indices, id: \.self) { index in
                if index > 0 { Spacer(minLength: 4) }
                Text(labels[index])
            }
        }
        .font(DesignFont.sans(12.5)).foregroundStyle(DesignPalette.sideGlyph)
        .accessibilityHidden(true)
    }
}

// MARK: Time saved and totals

/// The time-saved line over the talking time and the four word totals.
struct StatsHero: View {
    let report: StatsReport

    /// The headline without its full stop, as a heading.
    static func lead(minutes: Double) -> String {
        String(StatsFormat.savedHeadline(minutes: minutes).dropLast())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(Self.lead(minutes: report.minutesSaved))
                .font(DesignFont.sans(40, .semibold)).tracking(-0.4).foregroundStyle(DesignPalette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .help("Time saved is measured against typing at \(Int(report.typingWPM)) words per minute.")
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("stats-lead")
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .bottom, spacing: 36) {
                    talking
                    Spacer(minLength: 0)
                    figures
                }
                VStack(alignment: .leading, spacing: 14) {
                    talking
                    HStack(alignment: .bottom, spacing: 36) { figures }
                }
            }
        }
    }

    private var talking: some View {
        Text("\(StatsFormat.talking(minutes: report.speakingMinutes)) talking")
            .font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph).fixedSize()
    }

    @ViewBuilder private var figures: some View {
        figure(report.wordsToday, "today")
        figure(report.wordsThisWeek, "this week")
        figure(report.wordsAllTime, "all time")
            .help(report.firstDay.map { "Since \(StatsFormat.shortDay($0))" } ?? "")
        figure(report.dictationCount, report.dictationCount == 1 ? "take" : "takes")
    }

    /// What VoiceOver says for one total: "1 word today", "49 takes".
    static func spoken(_ value: Int, _ label: String) -> String {
        label.hasPrefix("take") ? "\(StatsFormat.number(value)) \(label)" : "\(StatsFormat.words(value)) \(label)"
    }

    private func figure(_ value: Int, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(StatsFormat.number(value)).font(DesignFont.sans(20, .semibold)).foregroundStyle(DesignPalette.ink)
            Text(label).font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.spoken(value, label))
    }
}

// MARK: Today's tape

/// The hours the tape spans: from a little before the day's first take (or now, if that is earlier) to a little after now or the
/// last take, never less than three hours, so a busy afternoon gets the room instead of a fixed 8 AM to 8 PM.
struct TapeRange: Equatable {
    static let minimumHours = 3
    var start: Int
    var end: Int

    init(takes: [TodayTake], nowSeconds: Int) {
        let first = min(takes.map(\.secondsIntoDay).min() ?? nowSeconds, nowSeconds)
        let last = max(takes.map(\.secondsIntoDay).max() ?? 0, nowSeconds)
        var lower = max(0, (first - 15 * 60) / 3_600)
        var upper = min(24, (last + 10 * 60 + 3_599) / 3_600)
        if upper - lower < Self.minimumHours {
            upper = min(24, lower + Self.minimumHours)
            lower = max(0, upper - Self.minimumHours)
        }
        start = lower
        end = upper
    }

    var span: Double { Double(end - start) * 3_600 }
    func fraction(_ seconds: Int) -> Double { min(1, max(0, Double(seconds - start * 3_600) / span)) }

    /// Hours that get a gridline and a label; the right edge is labelled separately.
    var ticks: [Int] {
        let hours = end - start
        let step = hours <= 6 ? 1 : (hours <= 12 ? 2 : (hours <= 18 ? 3 : 4))
        return stride(from: start, to: end, by: step).map { $0 }
    }

    static func label(_ hour: Int, edge: Bool) -> String {
        if hour == 12 { return "Noon" }
        if edge { return StatsFormat.hourName(hour) }
        return "\(hour % 12 == 0 ? 12 : hour % 12)"
    }
}

/// One needle on the tape: a single take, or several that would have landed closer together than the minimum spacing.
struct TapeSlot: Equatable {
    var x: Double
    var count: Int
    var words: Int
    /// Takes in the slot that saved audio but produced no transcript.
    var hollow: Int
    var firstSeconds: Int
    var lastSeconds: Int
    /// The take itself when the slot holds exactly one.
    var take: TodayTake?

    var isAllHollow: Bool { hollow == count }
    var hasHollowCap: Bool { hollow > 0 && hollow < count }

    /// "2:50 to 2:58 PM", or just "2:50 PM" for one moment.
    var timeLabel: String {
        let first = StatsFormat.clock(seconds: firstSeconds), last = StatsFormat.clock(seconds: lastSeconds)
        if first == last { return first }
        let firstPeriod = first.suffix(2), lastPeriod = last.suffix(2)
        return (firstPeriod == lastPeriod ? String(first.dropLast(3)) : first) + " to " + last
    }

    /// "3 takes · 412 words · 2:50 to 2:58 PM".
    var summary: String {
        var text = "\(count) \(count == 1 ? "take" : "takes") · \(StatsFormat.words(words)) · \(timeLabel)"
        if hollow > 0 { text += " · \(hollow) audio only" }
        return text
    }
}

enum TapeSlots {
    static let minimumSpacing: Double = 6
    static let maximumHeight: Double = 58

    /// Takes in time order, grouped so no two slots start closer than `minSpacing` points apart at this width. Each slot sits where its
    /// first take falls, and its words are the sum.
    static func merge(_ takes: [TodayTake], range: TapeRange, width: Double, minSpacing: Double = minimumSpacing) -> [TapeSlot] {
        var slots: [TapeSlot] = []
        for take in takes.sorted(by: { $0.secondsIntoDay < $1.secondsIntoDay }) {
            let x = width * range.fraction(take.secondsIntoDay)
            if var last = slots.last, x - last.x < minSpacing {
                last.count += 1
                last.words += take.words
                last.hollow += take.hasTranscript ? 0 : 1
                last.lastSeconds = take.secondsIntoDay
                last.take = nil
                slots[slots.count - 1] = last
            } else {
                slots.append(
                    TapeSlot(
                        x: x, count: 1, words: take.words, hollow: take.hasTranscript ? 0 : 1,
                        firstSeconds: take.secondsIntoDay, lastSeconds: take.secondsIntoDay, take: take))
            }
        }
        return slots
    }

    /// Which slot the pointer is over, if any. Nil when the pointer is gone or no needle is within `minimumSpacing` of it. The resting
    /// peak is not a hover, so nothing derived from this (ring, callout) shows once the pointer leaves.
    static func hoveredIndex(_ slots: [TapeSlot], pointerX: Double?) -> Int? {
        guard let pointerX else { return nil }
        let nearest = slots.indices.min { abs(slots[$0].x - pointerX) < abs(slots[$1].x - pointerX) }
        return nearest.flatMap { abs(slots[$0].x - pointerX) <= minimumSpacing ? $0 : nil }
    }

    /// Square-root scale so one long take doesn't flatten the rest. Still strictly taller for more words.
    static func height(words: Int, maxWords: Int) -> Double {
        guard words > 0 else { return 8 }
        return 4 + (maximumHeight - 4) * (Double(words) / Double(max(1, maxWords))).squareRoot()
    }
}

struct StatsTapeSection: View {
    static let height: CGFloat = 74

    let takes: [TodayTake]
    let nowSeconds: Int
    let typingWPM: Double
    @State private var hovered: Int?

    private var range: TapeRange { TapeRange(takes: takes, nowSeconds: nowSeconds) }

    var body: some View {
        let summary = TodaySummary(takes: takes, typingWPM: typingWPM)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                StatsHeading("Today’s tape")
                Spacer(minLength: 0)
                secondary("Taller means more words.")
            }
            tape.padding(.top, 18)
            axis.padding(.top, 4)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    line(summary)
                    Spacer(minLength: 0)
                    legend
                }
                VStack(alignment: .leading, spacing: 6) {
                    secondary(Self.summaryLine(summary))
                    legend
                }
            }
            .padding(.top, 6)
        }
        .help("Every take as a needle at its time of day. Takes closer together than the needles can show are merged, and their words added.")
    }

    static func summaryLine(_ summary: TodaySummary) -> String {
        [
            "\(summary.takes) \(summary.takes == 1 ? "take" : "takes")", StatsFormat.words(summary.words),
            "\(StatsFormat.talking(ms: summary.speakingMs)) talking", "\(StatsFormat.talking(minutes: summary.minutesAvoided)) of typing avoided",
        ].joined(separator: " · ")
    }

    private func line(_ summary: TodaySummary) -> some View {
        Text(Self.summaryLine(summary)).font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph).fixedSize()
    }

    private var legend: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 2).strokeBorder(DesignPalette.sideGlyph, lineWidth: 1.5).frame(width: 8, height: 10)
            Text("Audio saved, no transcript").font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph).fixedSize()
        }
        .accessibilityElement(children: .combine)
    }

    private var tape: some View {
        let range = range
        return GeometryReader { proxy in
            let width = proxy.size.width, height = proxy.size.height
            let slots = TapeSlots.merge(takes, range: range, width: Double(width))
            let maxWords = max(1, slots.map(\.words).max() ?? 1)
            let biggest = slots.indices.filter { slots[$0].words > 0 }.max { slots[$0].words < slots[$1].words }
            let hoveredSlot = hovered.flatMap { $0 < slots.count ? $0 : nil }
            ZStack(alignment: .topLeading) {
                Rectangle().fill(DesignPalette.hair).frame(width: width, height: 1).offset(y: height - 1)
                ForEach(slots.indices, id: \.self) { index in
                    needle(slots[index], maxWords: maxWords, marked: index == biggest || index == hoveredSlot, height: height)
                }
                let nowX = width * range.fraction(nowSeconds)
                Rectangle().fill(DesignPalette.ink).frame(width: 1.5, height: height).offset(x: min(nowX, width - 1.5))
                Text("Now").font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph).fixedSize()
                    .alignmentGuide(.leading) { $0[.leading] - (nowX + 40 > width ? nowX - $0.width - 8 : nowX + 8) }
                if let hoveredSlot {
                    let slot = slots[hoveredSlot]
                    let anchor: CGFloat = slot.x < width * 0.22 ? 0 : (slot.x > width * 0.78 ? 1 : 0.5)
                    callOut(slot).fixedSize()
                        .alignmentGuide(.leading) { $0.width * anchor - slot.x }
                        .offset(y: 6)
                }
            }
            .frame(width: width, height: height, alignment: .topLeading)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    hovered = TapeSlots.hoveredIndex(slots, pointerX: point.x)
                case .ended:
                    hovered = nil
                }
            }
        }
        .frame(height: Self.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel(takes.filter(\.hasTranscript).max { $0.words < $1.words }))
    }

    private var axis: some View {
        let range = range
        return GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .topLeading) {
                ForEach(range.ticks, id: \.self) { hour in
                    let x = width * range.fraction(hour * 3_600)
                    axisLabel(TapeRange.label(hour, edge: hour == range.start))
                        .alignmentGuide(.leading) { $0.width * (hour == range.start ? 0 : 0.5) - x }
                }
                axisLabel(TapeRange.label(range.end, edge: true))
                    .alignmentGuide(.leading) { $0.width - width }
            }
            .frame(width: width, alignment: .topLeading)
        }
        .frame(height: 18)
        .accessibilityHidden(true)
    }

    private func axisLabel(_ text: String) -> some View {
        Text(text).font(DesignFont.sans(12.5)).foregroundStyle(DesignPalette.sideGlyph).fixedSize()
    }

    private func needle(_ slot: TapeSlot, maxWords: Int, marked: Bool, height: CGFloat) -> some View {
        let tall = CGFloat(TapeSlots.height(words: slot.words, maxWords: maxWords))
        let wide: CGFloat = 4
        // The accent is only on the biggest or hovered needle.
        let mark = marked ? DesignPalette.accentMark : DesignPalette.sideGlyph
        let shape = UnevenRoundedRectangle(topLeadingRadius: 2, topTrailingRadius: 2)
        return ZStack {
            if slot.isAllHollow {
                shape.strokeBorder(mark, lineWidth: 1)
            } else {
                shape.fill(mark)
            }
        }
        .frame(width: wide, height: tall)
        .overlay(alignment: .top) {
            if slot.hasHollowCap {
                Circle().fill(DesignPalette.panel).overlay(Circle().strokeBorder(mark, lineWidth: 1))
                    .frame(width: 5, height: 5).offset(y: -6)
            }
        }
        .offset(x: slot.x - wide / 2, y: height - tall)
        .accessibilityHidden(true)
    }

    private func callOut(_ slot: TapeSlot) -> some View {
        Group {
            if let take = slot.take {
                let parts = [StatsFormat.clock(seconds: take.secondsIntoDay), take.appName].compactMap { $0 }.joined(separator: " · ")
                let tail = StatsFormat.speaking(ms: take.durationMs).map { " · \($0)" } ?? ""
                Text("\(parts) · \(StatsFormat.words(take.words))\(tail)")
            } else {
                Text(slot.summary)
            }
        }
        .font(DesignFont.sans(12.5)).foregroundStyle(DesignPalette.panel)
        .padding(.horizontal, 9).padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 6).fill(DesignPalette.ink))
    }

    private func accessibilityLabel(_ biggest: TodayTake?) -> String {
        guard let first = takes.first, let last = takes.last else { return "No takes yet today" }
        var text = "\(takes.count) \(takes.count == 1 ? "take" : "takes") today between \(StatsFormat.clock(seconds: first.secondsIntoDay)) and \(StatsFormat.clock(seconds: last.secondsIntoDay))"
        if let biggest {
            text += "; the biggest at \(StatsFormat.clock(seconds: biggest.secondsIntoDay))" + (biggest.appName.map { " in \($0)" } ?? "") + ", \(StatsFormat.words(biggest.words))"
        }
        let hollow = takes.filter { !$0.hasTranscript }.count
        if hollow > 0 { text += "; \(hollow) with audio saved and no transcript" }
        return text
    }
}

// MARK: Speaking speed, streak, your day

struct StatsSpeedColumn: View {
    let report: StatsReport

    private var rounded: (average: Int?, best: Int?) {
        (report.averageWPM.map { Int($0.rounded()) }, report.bestWPM.map { Int($0.rounded()) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            StatsHeading("Speaking speed")
            if let average = rounded.average {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(average)").font(DesignFont.sans(30, .semibold)).foregroundStyle(DesignPalette.ink)
                    secondary("WPM average")
                }
            } else {
                secondary("No speed yet.")
            }
            secondary(detail)
            if let ratio = StatsFormat.typistRatio(wpm: report.averageWPM, typingWPM: report.typingWPM) {
                Text(ratio).font(DesignFont.sans(14.5, .medium)).foregroundStyle(DesignPalette.ink)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help("Words over speaking time, from takes of at least \(StatsEngine.minWPMWords) words and \(StatsEngine.minWPMDurationMs / 1_000) seconds.")
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        [rounded.best.map { "Peak \($0)." }, "A typist: \(Int(report.typingWPM))."].compactMap { $0 }.joined(separator: " ")
    }
}

struct StatsStreakColumn: View {
    let daily: [DailyWords]
    let current: Int
    let longest: Int

    static func barsLabel(days: Int, lit: Int, todayEmpty: Bool) -> String {
        "\(days) bars, one per day; the last \(lit) \(lit == 1 ? "is" : "are") in the streak"
            + (todayEmpty ? "; today is empty until you dictate" : "")
    }

    var body: some View {
        let lit = StatsTimeline.streakLit(daily: daily, currentStreak: current)
        VStack(alignment: .leading, spacing: 6) {
            StatsHeading("Streak")
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(current)").font(DesignFont.sans(30, .semibold)).foregroundStyle(DesignPalette.ink)
                secondary("\(current == 1 ? "day" : "days"), longest \(longest)")
            }
            if !daily.isEmpty {
                VStack(spacing: 4) {
                    StatsBars(values: daily.map(\.words), highlight: daily.count - 1)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(
                            Self.barsLabel(days: daily.count, lit: lit.filter { $0 }.count, todayEmpty: daily.last?.words == 0))
                    StatsAxis(labels: ["Last \(StatsSnapshot.dailyWindowDays) days", "Today"])
                }
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help("A day counts with one take, and today carries until midnight.")
    }
}

struct StatsDayColumn: View {
    let hourly: [Int]

    var body: some View {
        let peak = StatsTimeline.peakHour(hourly)
        let total = hourly.reduce(0, +)
        VStack(alignment: .leading, spacing: 6) {
            StatsHeading("Your day")
            Text(peak.map { "A \(StatsFormat.hourName($0)) talker." } ?? "No pattern yet.")
                .font(DesignFont.sans(14.5, .medium)).foregroundStyle(DesignPalette.ink)
                .fixedSize(horizontal: false, vertical: true)
            if let peak, total > 0 {
                VStack(spacing: 4) {
                    StatsBars(values: hourly, highlight: peak)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(
                            "Words by hour of day over the last \(StatsTimeline.hourWindowDays) days, peaking at \(StatsFormat.hourName(peak))")
                    StatsAxis(labels: ["12 AM", "Noon", "11 PM"])
                }
                .padding(.top, 2)
                secondary("\(Int((Double(hourly[peak]) / Double(total) * 100).rounded()))% of your words, last \(StatsTimeline.hourWindowDays) days")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: High scores

struct StatsHighScores: View {
    let records: ArcadeRecords
    let today: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            StatsHeading("High scores").padding(.bottom, 6)
            score("Fastest speaking", records.wpm.map { "\(Int($0.value.rounded())) WPM" }, records.wpm?.setOn)
            score("Biggest day", records.biggestDay.map { StatsFormat.number($0.value) }, records.biggestDay?.setOn)
            score("Longest streak", records.longestStreak.map { StatsFormat.days($0.value) }, records.longestStreak?.setOn)
            score(
                "Longest take", records.longestDictation.map { StatsFormat.words($0.value.words) }, records.longestDictation?.setOn,
                extra: StatsFormat.speaking(ms: records.longestDictation?.value.durationMs))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func score(_ title: String, _ value: String?, _ day: String?, extra: String? = nil) -> some View {
        let date = day.map { StatsFormat.recordDate($0, today: today) }
        let detail = [date, extra].compactMap { $0 }.joined(separator: " · ")
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title).font(DesignFont.sans(14)).foregroundStyle(DesignPalette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let extra { secondary(extra) }
            Text(value ?? "None yet").font(DesignFont.sans(14, value == nil ? .regular : .semibold))
                .foregroundStyle(value == nil ? DesignPalette.sideGlyph : DesignPalette.ink).fixedSize()
            Text(date ?? "").font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                .frame(minWidth: 52, alignment: .trailing).fixedSize()
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title): \(value ?? "none yet")" + (detail.isEmpty ? "" : ", \(detail)"))
    }
}

private extension View {
    /// The light background behind a section. `fillsHeight` stretches it to the height it is offered, for cards in a row.
    func statsSection(fillsHeight: Bool = false) -> some View {
        frame(maxWidth: .infinity, maxHeight: fillsHeight ? .infinity : nil, alignment: .topLeading)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(DesignPalette.soft)
                    .padding(-12)
            }
    }
}
