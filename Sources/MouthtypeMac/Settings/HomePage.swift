import SwiftUI
import UniformTypeIdentifiers
import MouthtypeCore

/// One day of takes on Home, newest day first.
struct HomeDayGroup: Identifiable, Equatable {
    /// As `local_day` writes it.
    var day: String
    var title: String
    var takes: [HomeTake]
    var id: String { day }

    /// Groups takes already sorted newest first by the day each was made, newest day first. Today and Yesterday are named,
    /// older days show the date.
    static func group(_ takes: [HomeTake], now: Date = Date(), calendar: Calendar = .current) -> [HomeDayGroup] {
        var days: [String: [HomeTake]] = [:]
        for take in takes { days[day(of: take, calendar: calendar), default: []].append(take) }
        return days.sorted { $0.key > $1.key }.map { day, takes in
            HomeDayGroup(day: day, title: title(for: day, now: now, calendar: calendar), takes: takes)
        }
    }

    /// The day a take is listed under: the stored one, or the day here when it has no row.
    static func day(of take: HomeTake, calendar: Calendar) -> String {
        take.day ?? HistoryRange.day(for: take.startedAt, calendar: calendar)
    }

    static func title(for day: String, now: Date, calendar: Calendar) -> String {
        let today = HistoryRange.day(for: now, calendar: calendar)
        if day == today { return "Today" }
        if let before = calendar.date(byAdding: .day, value: -1, to: now), day == HistoryRange.day(for: before, calendar: calendar) {
            return "Yesterday"
        }
        guard let date = HistoryRange.date(for: day) else { return day }
        let sameYear = HistoryRange.dayCalendar(calendar).isDate(date, equalTo: HistoryRange.date(for: today) ?? now, toGranularity: .year)
        var style: Date.FormatStyle = sameYear ? .dateTime.weekday(.wide).month(.wide).day() : .dateTime.month(.wide).day().year()
        style.timeZone = .gmt
        return date.formatted(style)
    }
}

/// One lazily built element of the Home list: a day's heading, or one take with its place in that day.
enum HomeListItem: Identifiable, Equatable {
    case header(day: String, title: String)
    case take(HomeTake, isFirst: Bool, isLast: Bool)

    var id: String {
        switch self {
        case .header(let day, _): "day-" + day
        case .take(let take, _, _): "take-" + take.id
        }
    }

    static func items(_ groups: [HomeDayGroup]) -> [HomeListItem] {
        groups.flatMap { group in
            [HomeListItem.header(day: group.day, title: group.title)]
                + group.takes.enumerated().map { index, take in
                    .take(take, isFirst: index == 0, isLast: index == group.takes.count - 1)
                }
        }
    }
}

/// The Home heading: how to start a take with the user's own shortcut.
struct HomeTitle: Equatable {
    var verb: String
    var key: String
    var rest: String

    /// Hold-to-talk says Hold. A toggle, and Caps Lock which is always one, says Press.
    init(shortcut: String = "Fn", toggles: Bool = false) {
        if shortcut.isEmpty {
            (verb, key, rest) = ("Dictate from anywhere", "", "")
        } else {
            (verb, key, rest) = (toggles ? "Press" : "Hold", shortcut, "and speak")
        }
    }

    var spoken: String { [verb, key, rest].filter { !$0.isEmpty }.joined(separator: " ") }
}

/// The numbers beside the Home list, from the same snapshot as the Stats page. A number with nothing behind it is left out.
struct HomeStats: Equatable {
    struct Figure: Equatable {
        var value: String
        var label: String
        /// The same figure in the one line a narrow window shows.
        var short: String
    }
    var figures: [Figure] = []
    var saved: String?
    /// Nothing has ever been dictated.
    var isEmpty = false

    init?(snapshot: StatsSnapshot?) {
        guard let snapshot else { return nil }
        guard snapshot.hasHistory else {
            isEmpty = true
            return
        }
        let report = snapshot.report
        if report.wordsThisWeek > 0 {
            let value = StatsFormat.number(report.wordsThisWeek)
            let label = report.wordsThisWeek == 1 ? "word this week" : "words this week"
            figures.append(Figure(value: value, label: label, short: "\(value) \(label)"))
        }
        if report.wordsToday > 0 {
            let value = StatsFormat.number(report.wordsToday)
            figures.append(Figure(value: value, label: report.wordsToday == 1 ? "word today" : "words today", short: "\(value) today"))
        }
        if report.currentStreakDays > 0 {
            let value = StatsFormat.number(report.currentStreakDays)
            figures.append(Figure(value: value, label: "day streak", short: "\(value) day streak"))
        }
        if report.minutesSaved.rounded() >= 1 { saved = StatsFormat.savedHeadline(minutes: report.minutesSaved) }
        if figures.isEmpty, saved == nil { return nil }
    }

    /// "5,539 words this week · 534 today · 10 day streak".
    var line: String? {
        figures.isEmpty ? nil : figures.map(\.short).joined(separator: " · ")
    }

    static let emptyText = "No stats yet. Dictate something and your numbers show up here."
}

/// What the stats card beside the Home list holds. The card is always there, so the list keeps one width.
enum HomeStatsCard: Equatable {
    case numbers(HomeStats)
    case firstTime, loading, unavailable, failed, nothingRecent

    @MainActor init(_ stats: StatsModel?) {
        guard let stats, stats.store != nil else {
            self = .unavailable
            return
        }
        if let numbers = HomeStats(snapshot: stats.snapshot) {
            self = numbers.isEmpty ? .firstTime : .numbers(numbers)
        } else if stats.snapshot != nil {
            self = .nothingRecent
        } else {
            self = stats.error == nil ? .loading : .failed
        }
    }

    /// What the card says. Loading says nothing.
    var message: String? {
        switch self {
        case .numbers, .loading: nil
        case .firstTime: HomeStats.emptyText
        case .unavailable, .failed: "Stats aren’t available right now."
        case .nothingRecent: "Nothing this week yet."
        }
    }
}

/// "Try again" on stats that didn't load. One read at a time, however often it's pressed.
@MainActor @Observable final class HomeStatsRetry {
    private(set) var isRunning = false

    /// Nil while a read is already out.
    @discardableResult
    func start(_ stats: StatsModel) -> Task<Void, Never>? {
        guard !isRunning else { return nil }
        isRunning = true
        return Task { @MainActor in
            defer { isRunning = false }
            await stats.load()
            // The failure ended the model's watch on the store. A good read starts it again.
            if stats.error == nil, stats.isActive {
                stats.deactivate()
                stats.activate()
            }
        }
    }
}

/// Parts of the Home page, for the layout tests.
enum HomePart: Hashable { case page, title, list, card }

/// The Home page scrolling in the window: the list, with the stats beside it when there is room.
struct HomeScreen: View {
    /// The narrowest panel that has room for the stats column.
    static let wideWidth: CGFloat = 860
    var page: HomePage

    static func isWide(panelWidth: CGFloat) -> Bool { panelWidth >= wideWidth }

    var body: some View {
        GeometryReader { proxy in
            let wide = Self.isWide(panelWidth: proxy.size.width)
            ScrollView {
                page.wide(wide)
                    .frame(maxWidth: DesignFrame.homeWidth, alignment: .leading)
                    .padding(.horizontal, DesignFrame.margin).padding(.top, DesignFrame.top).padding(.bottom, DesignFrame.bottom)
                    .frame(maxWidth: .infinity)
            }
        }
        .background(DesignPalette.panel)
    }
}

/// The Home page: how to dictate, search, and recent takes in one bordered list under day headings. Full text wraps, never
/// truncates. Every take is its own element of the lazy stack, so a day with hundreds of takes only builds the rows on screen.
struct HomePage: View {
    static let sideWidth: CGFloat = 249
    static let sideGap: CGFloat = 25

    var model: HomeLogModel
    /// Why dictation needs attention, the same line the menu shows. Nil hides the banner.
    var attention: SettingsDiagnostics.Attention?
    var fix: () -> Void = {}
    var resumeHistory: (() -> Void)?
    var title = HomeTitle()
    var transcribe: () -> Void = {}
    /// Where the numbers come from. Nil shows none.
    var stats: StatsModel?
    var isWide = false
    /// Renders set this to draw selection mode, which otherwise starts from the menu.
    var startsSelecting = false
    /// Where the parts of the page ended up, for the layout tests.
    var onFrame: (HomePart, CGRect) -> Void = { _, _ in }

    private struct RerunSelection: Identifiable { let id: String }
    @State private var selection: RerunSelection?
    @State private var isSelectingTakes = false
    @State private var selectedTakeIDs: Set<String> = []
    @State private var confirmingSelectionDelete = false
    @State private var statsRetry = HomeStatsRetry()

    func wide(_ value: Bool) -> HomePage {
        var page = self
        page.isWide = value
        return page
    }

    private var numbers: HomeStats? { HomeStats(snapshot: stats?.snapshot) }
    /// The room kept for the stats column, the same whatever the card holds.
    private var sideSpace: CGFloat { isWide ? Self.sideWidth + Self.sideGap : 0 }

    var body: some View {
        // A stack, so the page is as tall as whichever of the list and the card is taller.
        ZStack(alignment: .topTrailing) {
            VStack(alignment: .leading, spacing: 0) {
                top
                content.modifier(HomeFrameReport(part: .list, report: onFrame))
            }
            .padding(.trailing, sideSpace)
            if isWide {
                HomeStatsPanel(card: HomeStatsCard(stats), retrying: statsRetry.isRunning, retry: { retryStats() })
                    .modifier(HomeFrameReport(part: .card, report: onFrame))
            }
        }
        .modifier(HomeFrameReport(part: .page, report: onFrame))
        .coordinateSpace(.named("home-page"))
        .sheet(item: $selection) { item in
            TakeRerunSheet(id: item.id, home: model)
        }
        .onAppear {
            model.activate()
            if startsSelecting { isSelectingTakes = true }
        }
        .onDisappear {
            finishSelectingTakes()
            model.deactivate()
        }
        .onChange(of: model.searchText) { _, _ in
            selectedTakeIDs.removeAll()
            confirmingSelectionDelete = false
        }
        .onChange(of: model.range) { _, _ in
            selectedTakeIDs.removeAll()
            confirmingSelectionDelete = false
        }
        .onChange(of: model.takes.map(\.id)) { _, ids in
            selectedTakeIDs.formIntersection(ids)
            if selectedTakeIDs.isEmpty { confirmingSelectionDelete = false }
        }
    }

    private func retryStats() {
        if let stats { statsRetry.start(stats) }
    }

    // MARK: Above the list

    private var top: some View {
        VStack(alignment: .leading, spacing: 0) {
            @Bindable var model = model
            HStack(alignment: .center, spacing: 8) {
                HomeHeading(title: title).frame(maxWidth: .infinity, alignment: .leading)
                Button("Transcribe a file…", action: transcribe)
                    .buttonStyle(HomeQuietButtonStyle()).fixedSize()
                    .accessibilityIdentifier("home-transcribe")
                    .padding(.trailing, -9)
            }
            .frame(minHeight: DesignFrame.titleRow)
            .modifier(HomeFrameReport(part: .title, report: onFrame))
            if !isWide, let line = numbers?.line {
                Text(line).font(DesignFont.sans(14)).foregroundStyle(DesignPalette.sideGlyph)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 14)
                    .accessibilityIdentifier("home-stats-line")
            }
            if let attention {
                HomeAttentionBanner(attention: attention, fix: fix).padding(.top, 20)
            }
            if let resumeHistory {
                HomeNotice {
                    Text("History is paused. New takes won’t save text or audio.")
                        .font(DesignFont.sans(14.5)).foregroundStyle(DesignPalette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Resume history", action: resumeHistory).buttonStyle(.designSecondary).fixedSize()
                        .accessibilityIdentifier("home-resume-history")
                }
                .padding(.top, 20)
            }
            HomeSearchRow {
                HomeSearchField(text: $model.searchText)
                HomeDateMenu(model: model)
                Group {
                    if isSelectingTakes {
                        selectionControls
                    } else {
                        manageMenu
                    }
                }
            }
            .padding(.top, DesignFrame.headerGap).padding(.bottom, 14)
            ForEach([model.exportError, model.playbackError, model.deleteError].compactMap { $0 }, id: \.self) { error in
                Text(error).font(DesignFont.sans(14.5)).foregroundStyle(DesignPalette.danger)
                    .fixedSize(horizontal: false, vertical: true).padding(.bottom, 14)
            }
            if let line = model.plainWordsLine {
                Text(line).font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                    .fixedSize(horizontal: false, vertical: true).padding(.bottom, 10)
                    .accessibilityIdentifier("home-plain-words")
            }
        }
    }

    private var manageMenu: some View {
        Menu {
            manageActions
        } label: {
            HStack(spacing: 7) {
                Text("Manage takes")
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold)).accessibilityHidden(true)
            }
            .font(DesignFont.sans(13.5, .medium)).foregroundStyle(DesignPalette.sideGlyph)
            .padding(.horizontal, 9).frame(minHeight: 32)
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .padding(.trailing, -9)
        .disabled(model.isDeletingSelection || model.isClearing)
        .accessibilityLabel("Manage takes")
        .accessibilityIdentifier("home-manage-takes")
    }

    /// What the Manage takes menu holds.
    @ViewBuilder var manageActions: some View {
        if !model.takes.isEmpty {
            Button("Select takes") { isSelectingTakes = true }
                .accessibilityIdentifier("home-select-takes")
        }
        Button("Export all history\u{2026}") { Self.chooseExport(model) }
            .disabled(model.isExporting)
            .accessibilityLabel("Export all history as Markdown")
            .accessibilityIdentifier("home-export")
    }

    private var selectionControls: some View {
        HStack(spacing: 12) {
            Button("Done", action: finishSelectingTakes)
                .buttonStyle(.designSecondary)
            Button("Delete selected (\(selectedTakeIDs.count))", role: .destructive) {
                confirmingSelectionDelete = true
            }
            .buttonStyle(.designSecondary)
            .disabled(selectedTakeIDs.isEmpty)
            .accessibilityIdentifier("home-delete-selected")
            .confirmationDialog("Delete selected takes?", isPresented: $confirmingSelectionDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    let ids = selectedTakeIDs
                    Task { @MainActor in
                        let removed = await model.deleteSelected(ids)
                        selectedTakeIDs.subtract(removed)
                        if selectedTakeIDs.isEmpty { finishSelectingTakes() }
                    }
                }
            } message: {
                Text("This permanently deletes the selected transcripts and any saved audio.")
            }
        }
        .fixedSize()
        .disabled(model.isDeletingSelection || model.isClearing)
    }

    private func finishSelectingTakes() {
        selectedTakeIDs.removeAll()
        confirmingSelectionDelete = false
        isSelectingTakes = false
    }

    /// Asks where to save, then writes every non-secure take as Markdown. A sheet on the Settings window when it is open.
    @MainActor private static func chooseExport(_ model: HomeLogModel) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = "mouthtype-history.md"
        panel.message = "Saves every take with text, grouped by day, with the text from before cleanup."
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in await model.exportHistory(to: url) }
        }
        if let window = SettingsNSWindow.existing {
            panel.beginSheetModal(for: window, completionHandler: handle)
        } else {
            panel.begin(completionHandler: handle)
        }
    }

    // MARK: The list

    @ViewBuilder private var content: some View {
        if model.takes.isEmpty {
            VStack(alignment: .leading, spacing: 20) {
                HomeEmptyList(
                    message: model.emptyMessage, showsOutline: model.showsFirstTimeOutline,
                    showAnyTime: model.range == .anyTime ? nil : { model.range = .anyTime },
                    clearSearch: model.showsClearSearch ? { model.clearSearch() } : nil)
                showOlder
            }
        } else {
            let items = HomeListItem.items(HomeDayGroup.group(model.takes))
            VStack(alignment: .leading, spacing: 20) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(items) { item in
                        Group {
                            switch item {
                            case .header(_, let title):
                                HomeDayHeading(text: title, follows: item.id != items.first?.id)
                            case .take(let take, let isFirst, _):
                                takeRow(take, separated: !isFirst)
                            }
                        }
                        .modifier(HomeListSegment(isFirst: item.id == items.first?.id, isLast: item.id == items.last?.id))
                    }
                }
                showOlder
            }
        }
    }

    @ViewBuilder private var showOlder: some View {
        if model.hasMore {
            Button("Show older takes") { model.loadOlder() }
                .buttonStyle(.designSecondary)
                .accessibilityIdentifier("home-show-older")
        }
    }

    /// A take's checkbox by name: the time its row shows and the day heading it sits under.
    static func selectionLabel(_ take: HomeTake, now: Date = Date(), calendar: Calendar = .current) -> String {
        let day = HomeDayGroup.day(of: take, calendar: calendar)
        return "Select take at \(HomeTakeRow.time(take)), \(HomeDayGroup.title(for: day, now: now, calendar: calendar))"
    }

    @ViewBuilder private func takeRow(_ take: HomeTake, separated: Bool) -> some View {
        // In selection mode the line runs above the checkbox too, so the outer stack draws it.
        let row = HomeTakeRow(take: take, model: model, separated: separated && !isSelectingTakes) {
            selection = RerunSelection(id: take.id)
        }
        if isSelectingTakes {
            HStack(alignment: .top, spacing: 0) {
                Toggle(
                    Self.selectionLabel(take),
                    isOn: Binding(
                        get: { selectedTakeIDs.contains(take.id) },
                        set: { selected in
                            if selected { selectedTakeIDs.insert(take.id) } else { selectedTakeIDs.remove(take.id) }
                        }
                    )
                )
                .toggleStyle(.checkbox)
                .labelsHidden()
                .padding(.leading, 12).padding(.top, 16)
                .accessibilityIdentifier("home-select-" + take.id)
                .disabled(model.isDeletingSelection)
                row.disabled(true)
            }
            .overlay(alignment: .top) { if separated { DesignHairline() } }
        } else {
            row
        }
    }
}

private struct HomeFrameReport: ViewModifier {
    let part: HomePart
    let report: (HomePart, CGRect) -> Void

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGRect.self) {
            $0.frame(in: .named("home-page"))
        } action: {
            report(part, $0)
        }
    }
}

/// A shape standing where text will go.
private struct HomeOutlineBar: View {
    var width: CGFloat
    var height: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: 4, style: .continuous).fill(DesignPalette.hair2).frame(width: width, height: height)
    }
}

/// The list with no takes in it: the message where a first row would be, then, before the first take ever, the outline of
/// three rows.
private struct HomeEmptyList: View {
    let message: String
    let showsOutline: Bool
    /// Set while a date range is on.
    var showAnyTime: (() -> Void)?
    /// Set when a search found nothing, as the way back.
    var clearSearch: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text(message)
                    .font(DesignFont.sans(15)).foregroundStyle(DesignPalette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if showAnyTime != nil || clearSearch != nil {
                    HStack(spacing: 8) {
                        if let clearSearch {
                            Button("Clear search", action: clearSearch)
                                .buttonStyle(.designSecondary)
                                .accessibilityIdentifier("home-clear-search")
                        }
                        if let showAnyTime {
                            Button("Show any time", action: showAnyTime)
                                .buttonStyle(.designSecondary)
                                .accessibilityIdentifier("home-empty-any-time")
                        }
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 14)
            .frame(minHeight: 53, alignment: .top)
            if showsOutline {
                ForEach(Array([0.9, 0.65, 0.8].enumerated()), id: \.offset) { _, share in
                    row(share)
                }
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DesignPalette.hair2, lineWidth: 1))
    }

    /// The columns of a take row: time, text and the copy button's place.
    private func row(_ share: Double) -> some View {
        HStack(alignment: .top, spacing: 16) {
            HomeOutlineBar(width: 48, height: 10)
                .frame(width: HomeTakeRow.whenWidth, alignment: .leading).padding(.top, 5)
            GeometryReader { proxy in
                HomeOutlineBar(width: proxy.size.width * share, height: 10)
            }
            .frame(height: 10).padding(.top, 11)
            HomeOutlineBar(width: 14, height: 14)
                .frame(width: 30, height: 30)
                .frame(width: HomeTakeRow.actionsWidth, alignment: .trailing)
                .padding(.top, 3)
        }
        .padding(.init(top: 8, leading: 16, bottom: 8, trailing: 10))
        .frame(minHeight: 53, alignment: .top)
        .overlay(alignment: .top) { DesignHairline() }
        .accessibilityHidden(true)
    }
}

struct HomeHeading: View {
    let title: HomeTitle

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 8) { words }
            VStack(alignment: .leading, spacing: 4) { words }
        }
        .accessibilityRepresentation {
            Text(title.spoken).accessibilityAddTraits(.isHeader).accessibilityIdentifier("home-title")
        }
    }

    @ViewBuilder private var words: some View {
        text(title.verb)
        if !title.key.isEmpty {
            Text(title.key).font(DesignFont.mono(19)).foregroundStyle(DesignPalette.ink).fixedSize()
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background {
                    ZStack {
                        RoundedRectangle(cornerRadius: 5).fill(DesignPalette.ink3).offset(y: 3)
                        RoundedRectangle(cornerRadius: 5).fill(DesignPalette.key)
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DesignPalette.ink3, lineWidth: 1))
                .padding(.bottom, 3)
        }
        if !title.rest.isEmpty { text(title.rest) }
    }

    private func text(_ value: String) -> some View {
        Text(value).font(DesignFont.serif(DesignFont.headline)).foregroundStyle(DesignPalette.ink).fixedSize()
    }
}

/// The search field and the date menu, with the takes controls on the right, or under them when the list is too narrow for
/// all three. A layout rather than a choice of stacks, so the field keeps its focus when the row wraps.
struct HomeSearchRow: Layout {
    static let spacing: CGFloat = 12
    static let dateSpacing: CGFloat = 8
    static let searchWidth: ClosedRange<CGFloat> = 200...320

    static func place(width: CGFloat, date: CGFloat, controls: CGFloat) -> (oneRow: Bool, search: CGFloat) {
        let oneRow = searchWidth.lowerBound + dateSpacing + date + spacing + controls <= width
        let taken = dateSpacing + date + (oneRow ? spacing + controls : 0)
        return (oneRow, min(searchWidth.upperBound, max(0, width - taken)))
    }

    private func frames(width: CGFloat, _ subviews: Subviews) -> [CGRect] {
        let date = subviews[1].sizeThatFits(.unspecified), controls = subviews[2].sizeThatFits(.unspecified)
        let place = Self.place(width: width, date: date.width, controls: controls.width)
        let search = CGSize(
            width: place.search, height: subviews[0].sizeThatFits(ProposedViewSize(width: place.search, height: nil)).height)
        let first = max(search.height, date.height, place.oneRow ? controls.height : 0)
        func centred(_ x: CGFloat, _ size: CGSize) -> CGRect {
            CGRect(origin: CGPoint(x: x, y: (first - size.height) / 2), size: size)
        }
        let right = width - controls.width
        return [
            centred(0, search), centred(search.width + Self.dateSpacing, date),
            place.oneRow ? centred(right, controls) : CGRect(origin: CGPoint(x: right, y: first + Self.dateSpacing), size: controls),
        ]
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? Self.searchWidth.upperBound * 2
        return CGSize(width: width, height: frames(width: width, subviews).map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(width: bounds.width, subviews)) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }
}

/// The date menu beside the search: the chosen range is its label, with a button back to Any time while a range is on.
struct HomeDateMenu: View {
    var model: HomeLogModel

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 2) {
            Menu {
                actions
            } label: {
                HStack(spacing: 7) {
                    Text(model.rangeLabel)
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold)).accessibilityHidden(true)
                }
                .font(DesignFont.sans(13.5, .medium)).foregroundStyle(model.range == .anyTime ? DesignPalette.sideGlyph : DesignPalette.ink)
                .padding(.horizontal, 11).frame(minHeight: 34)
                .background(RoundedRectangle(cornerRadius: 8).fill(DesignPalette.surface))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesignPalette.hair, lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 8))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .accessibilityLabel("Date range")
            .accessibilityValue(model.rangeLabel)
            .accessibilityIdentifier("home-date-range")
            .popover(isPresented: $model.choosingDates, arrowEdge: .bottom) { form }
            if model.range != .anyTime {
                Button {
                    model.range = .anyTime
                } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).frame(width: 10, height: 16)
                }
                .buttonStyle(HomeQuietButtonStyle())
                .help("Show takes from any time")
                .accessibilityLabel("Show takes from any time")
                .accessibilityIdentifier("home-date-clear")
            }
        }
        .fixedSize()
    }

    /// What the date menu holds.
    @ViewBuilder var actions: some View {
        ForEach(HistoryRange.presets, id: \.menuTitle) { preset in
            Toggle(preset.menuTitle, isOn: Binding(get: { model.range == preset }, set: { _ in model.range = preset }))
        }
        Divider()
        Button("Choose dates\u{2026}") { model.choosingDates = true }
    }

    /// The Choose dates form, wired to the list.
    var form: HomeDatesForm {
        // The pickers and Show's conversion share one zone that skips no day.
        let calendar = HistoryRange.dayCalendar(model.calendar())
        let today = HistoryRange.date(for: HistoryRange.day(for: model.now(), calendar: model.calendar())) ?? model.now()
        return HomeDatesForm(
            range: model.range, now: today, calendar: calendar,
            show: { [model] from, to in
                model.choosingDates = false
                model.range = .picked(from, to, calendar: calendar)
            }, cancel: { [model] in model.choosingDates = false })
    }
}

/// The from and to days behind Choose dates. Either may be the earlier one.
struct HomeDatesForm: View {
    @State private var from: Date
    @State private var to: Date
    private let calendar: Calendar
    private let show: (Date, Date) -> Void
    private let cancel: () -> Void

    init(range: HistoryRange, now: Date, calendar: Calendar, show: @escaping (Date, Date) -> Void, cancel: @escaping () -> Void) {
        // Reopened, it starts from the days already picked.
        var (first, last) = (now, now)
        if case .dates(let days) = range {
            first = HistoryRange.date(for: days.first) ?? now
            last = HistoryRange.date(for: days.last) ?? now
        }
        _from = State(initialValue: first)
        _to = State(initialValue: last)
        self.calendar = calendar
        self.show = show
        self.cancel = cancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // A grid, so the two fields line up under each other. The hidden labels still name them for VoiceOver.
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("From").accessibilityHidden(true)
                    DatePicker("From", selection: $from, displayedComponents: .date).labelsHidden()
                }
                GridRow {
                    Text("To").accessibilityHidden(true)
                    DatePicker("To", selection: $to, displayedComponents: .date).labelsHidden()
                }
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Cancel", action: cancel).buttonStyle(.designSecondary).keyboardShortcut(.cancelAction)
                Button("Show") { show(from, to) }.buttonStyle(.designPrimary).keyboardShortcut(.defaultAction)
            }
        }
        .datePickerStyle(.stepperField)
        .font(DesignFont.sans(13.5)).foregroundStyle(DesignPalette.ink)
        .padding(14).frame(width: 230)
        .environment(\.calendar, calendar)
        .environment(\.timeZone, calendar.timeZone)
    }
}

private struct HomeSearchField: View {
    @Binding var text: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(DesignPalette.sideGlyph).accessibilityHidden(true)
            TextField("Search saved takes", text: $text, prompt: Text("Search saved takes").foregroundStyle(DesignPalette.sideGlyph))
                .textFieldStyle(.plain).font(DesignFont.sans(14)).foregroundStyle(DesignPalette.ink)
                .accessibilityLabel("Search saved takes")
                .accessibilityIdentifier("home-search")
                .onExitCommand(perform: text.isEmpty ? nil : { text = "" })
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(DesignPalette.sideGlyph)
                }
                .buttonStyle(.plain).accessibilityLabel("Clear search")
                .accessibilityIdentifier("home-search-clear")
            }
        }
        .padding(.horizontal, 11).frame(minHeight: 34)
        .frame(maxWidth: 320)
        .background(RoundedRectangle(cornerRadius: 8).fill(DesignPalette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesignPalette.hair, lineWidth: 1))
    }
}

/// Text with no border or fill until it is pressed. `shown` false keeps its place, its focus and its accessibility, and only
/// stops drawing it.
struct HomeQuietButtonStyle: ButtonStyle {
    var shown = true

    func makeBody(configuration: Configuration) -> some View {
        QuietBody(configuration: configuration, shown: shown)
    }

    private struct QuietBody: View {
        let configuration: Configuration
        let shown: Bool
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(DesignFont.sans(13.5, .medium))
                .foregroundStyle(shown ? DesignPalette.sideGlyph.opacity(isEnabled ? 1 : 0.45) : Color.clear)
                .padding(.horizontal, 9).frame(minHeight: 30)
                .background(RoundedRectangle(cornerRadius: 8).fill(configuration.isPressed ? DesignPalette.sel : Color.clear))
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
    }
}

/// The stats column beside the list.
struct HomeStatsPanel: View {
    let card: HomeStatsCard
    /// A second read is out, so "Try again" waits for it.
    var retrying = false
    var retry: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if case let .numbers(numbers) = card {
                ForEach(numbers.figures, id: \.label) { figure in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(figure.value).font(DesignFont.serif(30)).foregroundStyle(DesignPalette.ink)
                        Text(figure.label).font(DesignFont.sans(14.5)).foregroundStyle(DesignPalette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
                if let saved = numbers.saved {
                    if !numbers.figures.isEmpty { DesignHairline().padding(.vertical, 6) }
                    note(saved)
                }
            } else if card == .failed {
                // No outline here, which would look like it was still loading.
                if let message = card.message { note(message, color: DesignPalette.danger) }
                Button("Try again", action: retry)
                    .buttonStyle(.designSecondary).disabled(retrying)
                    .accessibilityIdentifier("home-stats-retry")
            } else {
                outline
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Loading your stats")
                    .accessibilityHidden(card != .loading)
                if let message = card.message { note(message).padding(.top, 4) }
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 20)
        .frame(width: HomePage.sideWidth, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(DesignPalette.soft))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("home-stats")
    }

    /// Where the numbers go: three figures, a line and a sentence. Still, so it never looks like it is loading for good.
    private var outline: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array([96.0, 80, 70].enumerated()), id: \.offset) { _, label in
                HStack(spacing: 8) {
                    HomeOutlineBar(width: 44, height: 22)
                    HomeOutlineBar(width: label, height: 10)
                }
                .frame(height: 36)
            }
            DesignHairline().padding(.vertical, 6)
            HomeOutlineBar(width: 160, height: 10)
        }
    }

    private func note(_ text: String, color: Color = DesignPalette.sideGlyph) -> some View {
        Text(text).font(DesignFont.sans(13)).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }
}

/// A line above the list with its button on the right.
struct HomeNotice<Content: View>: View {
    /// Red instead of grey, from the danger red.
    var serious = false
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(spacing: 12) { content() }
            .padding(.init(top: 10, leading: 16, bottom: 10, trailing: 10))
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(serious ? DesignPalette.danger.opacity(HomeAttentionBanner.fillOpacity) : DesignPalette.soft)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(serious ? DesignPalette.danger.opacity(0.45) : DesignPalette.hair, lineWidth: 1))
    }
}

/// One line saying what is wrong with dictation, with a Fix button that opens Settings on Health. A serious problem is red, with
/// a warning triangle and "Problem" for VoiceOver, so the colour isn't the only sign.
struct HomeAttentionBanner: View {
    /// Light enough that the danger red on it holds 4.5:1.
    static let fillOpacity = 0.08

    let attention: SettingsDiagnostics.Attention
    let fix: () -> Void

    private var serious: Bool { attention.severity == .serious }

    /// The menu's line without its ellipsis: the Fix button is right here.
    var text: String { attention.text.hasSuffix("…") ? String(attention.text.dropLast()) : attention.text }

    var spoken: String { serious ? "Problem: \(text)" : text }

    var body: some View {
        HomeNotice(serious: serious) {
            HStack(spacing: 8) {
                if serious {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 13)).accessibilityHidden(true)
                }
                Text(text).font(DesignFont.sans(14.5))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(spoken)
            }
            .foregroundStyle(serious ? DesignPalette.danger : DesignPalette.ink)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Fix", action: fix)
                .buttonStyle(.designSecondary).fixedSize()
                .accessibilityLabel("Fix: open Health in Settings")
                .accessibilityIdentifier("home-attention-fix")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("home-attention")
    }
}

private struct HomeDayHeading: View {
    let text: String
    /// A line above, for every day but the first.
    let follows: Bool

    var body: some View {
        Text(text).font(DesignFont.sans(13, .semibold)).foregroundStyle(DesignPalette.sideGlyph)
            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            .padding(.init(top: 14, leading: 16, bottom: 6, trailing: 16))
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .top) { if follows { DesignHairline() } }
    }
}

/// One lazy element's share of the list's single outline: the outline reaches past it on the sides that join a neighbour, so
/// only the list's outer edge shows.
private struct HomeListSegment: ViewModifier {
    let isFirst: Bool
    let isLast: Bool

    private var shape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: isFirst ? 12 : 0, bottomLeadingRadius: isLast ? 12 : 0,
            bottomTrailingRadius: isLast ? 12 : 0, topTrailingRadius: isFirst ? 12 : 0, style: .continuous)
    }

    func body(content: Content) -> some View {
        content
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(DesignPalette.hair2, lineWidth: 1)
                    .padding(.top, isFirst ? 0 : -16).padding(.bottom, isLast ? 0 : -16)
            }
            .clipped()
    }
}

/// One take: time and app, the transcript, Copy and an action menu. An active recording also has a Stop button.
struct HomeTakeRow: View {
    static let whenWidth: CGFloat = 72
    static let actionsWidth: CGFloat = 94

    enum Action: Hashable { case stop, recover, copy, menu }

    let take: HomeTake
    var model: HomeLogModel
    var separated = false
    var showRerun: () -> Void = {}
    /// Tests set this to stand in for the pointer.
    var forcedHover: Bool?
    /// Reports where the transcript sits in the row.
    var textFrame: ((CGRect) -> Void)?
    @State private var hovering = false
    @FocusState private var focused: Action?

    private var playing: Bool { model.playingID == take.id }
    private var copied: Bool { model.lastCopiedID == take.id }
    private var confirmingDelete: Bool { model.confirmingDeleteID == take.id }

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 0) {
                Text(Self.time(take))
                // "Playing" is drawn over the app name, which keeps its place, so the row holds its height.
                ZStack(alignment: .topLeading) {
                    if let app = take.appName, !app.isEmpty {
                        Text(app).fixedSize(horizontal: false, vertical: true).opacity(playing ? 0 : 1).accessibilityHidden(playing)
                    }
                    if playing { Text("Playing").fontWeight(.semibold).foregroundStyle(DesignPalette.accentText) }
                }
            }
            .font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
            .frame(width: Self.whenWidth, alignment: .leading).padding(.top, 1)
            VStack(alignment: .leading, spacing: 6) {
                Text(take.text ?? "No transcript. The audio is saved.")
                    .font(DesignFont.sans(15))
                    .foregroundStyle(take.text == nil ? DesignPalette.sideGlyph : DesignPalette.ink)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGRect.self) {
                        $0.frame(in: .named("home-row"))
                    } action: {
                        textFrame?($0)
                    }
                if let source = take.importedFrom {
                    Text(HistoryImportSource.takeLabel(source))
                        .font(DesignFont.sans(DesignFont.detail)).foregroundStyle(DesignPalette.sideGlyph)
                        .accessibilityIdentifier("home-imported-" + take.id)
                }
                if confirmingDelete {
                    Button("Click again to delete", role: .destructive) { model.requestDelete(take) }
                        .buttonStyle(.designSecondary)
                        .accessibilityLabel("Click again to delete this take")
                        .accessibilityIdentifier("home-delete-" + take.id)
                }
            }
            .padding(.top, 6)
            takeActions
        }
        .padding(.init(top: 8, leading: 16, bottom: 8, trailing: 10))
        .frame(minHeight: 53, alignment: .top)
        .coordinateSpace(.named("home-row"))
        .background((forcedHover ?? hovering) ? DesignPalette.soft : Color.clear)
        .overlay(alignment: .top) { if separated { DesignHairline() } }
        .contentShape(Rectangle())
        .contextMenu { menuActions }
        .onHover { hovering = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityActions { secondaryActions }
    }

    private var takeActions: some View {
        HStack(spacing: 2) {
            if take.recoverable != nil {
                Button {
                    model.togglePlayback(take)
                } label: {
                    Image(systemName: "stop.fill")
                }
                .buttonStyle(WordsIconButtonStyle(shown: playing))
                .focusable(playing)
                .focused($focused, equals: .stop)
                .disabled(!playing)
                .allowsHitTesting(playing)
                .accessibilityHidden(!playing)
                .accessibilityLabel("Stop this recording")
                .accessibilityIdentifier("home-stop-" + take.id)
                if take.text == nil {
                    Button("Recover") { model.recover(take) }
                        .buttonStyle(HomeQuietButtonStyle())
                        .focused($focused, equals: .recover)
                        .disabled(!model.recoverEnabled)
                        .help("Recover this take from its saved audio")
                        .accessibilityIdentifier("home-recover-" + take.id)
                }
            }
            WordsRowMenu(label: "Actions for this take") { menuActions }
                .focused($focused, equals: .menu)
                .accessibilityIdentifier("home-actions-" + take.id)
            if take.text != nil {
                Button {
                    model.copy(take)
                } label: {
                    Image(systemName: copied ? "checkmark" : "square.on.square").font(.system(size: 14))
                        .frame(width: 12, height: 16)
                }
                .buttonStyle(HomeQuietButtonStyle())
                .focused($focused, equals: .copy)
                .help(copied ? "Copied" : "Copy this take")
                .accessibilityLabel(copied ? "Copied" : "Copy this take")
                .accessibilityIdentifier("home-copy-" + take.id)
            }
        }
        .fixedSize()
        .frame(minWidth: Self.actionsWidth, alignment: .trailing)
        .padding(.top, 3)
    }

    /// The right-click menu: every action on the take.
    @ViewBuilder var menuActions: some View {
        if take.text != nil { Button("Copy") { model.copy(take) } }
        if take.recoverable != nil {
            Button(playing ? "Stop" : "Play") { model.togglePlayback(take) }.disabled(!model.playbackEnabled)
            Button("Recover") { model.recover(take) }.disabled(!model.recoverEnabled)
        }
        secondaryActions
    }

    @ViewBuilder private var secondaryActions: some View {
        if canRerun {
            Button("Run again…", action: showRerun)
                .accessibilityIdentifier("home-rerun-" + take.id)
        }
        if take.rawText != nil { Button("Copy before cleanup") { model.copyRaw(take) } }
        Button(confirmingDelete ? "Confirm deleting this take" : "Delete this take", role: .destructive) {
            model.requestDelete(take)
        }
    }

    /// Run again, where the earlier result is compared with the new one, needs finished audio or an earlier run.
    var canRerun: Bool { take.text != nil && (take.recoverable?.isCompleted == true || take.rerunText != nil) }

    static func time(_ take: HomeTake) -> String {
        take.startedAt.formatted(date: .omitted, time: .shortened)
    }
}
