import SwiftUI
import UniformTypeIdentifiers
import MouthtypeCore

/// One day of takes on Home, newest day first.
struct HomeDayGroup: Identifiable, Equatable {
    var title: String
    var takes: [HomeTake]
    var id: String { title }

    /// Groups takes already sorted newest first. Today and Yesterday are named, older days show the date.
    static func group(_ takes: [HomeTake], now: Date = Date(), calendar: Calendar = .current) -> [HomeDayGroup] {
        var groups: [HomeDayGroup] = []
        var currentDay: Date?
        for take in takes {
            let day = calendar.startOfDay(for: take.startedAt)
            if day == currentDay, !groups.isEmpty {
                groups[groups.count - 1].takes.append(take)
            } else {
                currentDay = day
                groups.append(HomeDayGroup(title: title(for: take.startedAt, now: now, calendar: calendar), takes: [take]))
            }
        }
        return groups
    }

    static func title(for date: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        let sameYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
        return date.formatted(sameYear ? .dateTime.weekday(.wide).month(.wide).day() : .dateTime.month(.wide).day().year())
    }
}

/// One lazily built element of the Home list: a day's heading, or one take with its place in that day's card.
enum HomeListItem: Identifiable, Equatable {
    case header(String)
    case take(HomeTake, isFirst: Bool, isLast: Bool)

    var id: String {
        switch self {
        case .header(let title): "day-" + title
        case .take(let take, _, _): "take-" + take.id
        }
    }

    static func items(_ groups: [HomeDayGroup]) -> [HomeListItem] {
        groups.flatMap { group in
            [HomeListItem.header(group.title)]
                + group.takes.enumerated().map { index, take in
                    .take(take, isFirst: index == 0, isLast: index == group.takes.count - 1)
                }
        }
    }
}

/// The Home page: recent takes grouped by day, one card per day. Full text wraps, never truncates. Every take is its own
/// element of the lazy stack, so a day with hundreds of takes only builds the rows on screen.
struct HomePage: View {
    var model: HomeLogModel
    /// Why dictation needs attention, the same line the menu shows. Nil hides the banner.
    var attention: String?
    var fix: () -> Void = {}
    var resumeHistory: (() -> Void)?
    private struct RerunSelection: Identifiable { let id: String }
    @State private var selection: RerunSelection?
    @State private var isSelectingTakes = false
    @State private var selectedTakeIDs: Set<String> = []
    @State private var confirmingSelectionDelete = false

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            @Bindable var model = model
            VStack(alignment: .leading, spacing: 20) {
                if let attention {
                    HomeAttentionBanner(text: attention, fix: fix)
                }
                if let resumeHistory {
                    HStack {
                        Text("History is paused. New takes won’t save text or audio.")
                        Spacer()
                        Button("Resume history", action: resumeHistory).buttonStyle(.designSecondary)
                            .accessibilityIdentifier("home-resume-history")
                    }
                }
                HStack(spacing: 12) {
                    TextField("Search saved takes", text: $model.searchText)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Search saved takes")
                        .accessibilityIdentifier("home-search")
                    if isSelectingTakes || !model.takes.isEmpty {
                        takeSelectionControls.fixedSize()
                    }
                    if !isSelectingTakes {
                        Button("Export all history\u{2026}") { Self.chooseExport(model) }
                            .buttonStyle(.designSecondary).fixedSize()
                            .disabled(model.isExporting)
                            .accessibilityLabel("Export all history as Markdown")
                            .accessibilityIdentifier("home-export")
                    }
                }
                if let error = model.exportError {
                    Text(error).font(DesignFont.sans(DesignFont.body)).foregroundStyle(DesignPalette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let error = model.playbackError {
                    Text(error).font(DesignFont.sans(DesignFont.body)).foregroundStyle(DesignPalette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let error = model.deleteError {
                    Text(error).font(DesignFont.sans(DesignFont.body)).foregroundStyle(DesignPalette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            content
        }
        .sheet(item: $selection) { item in
            TakeRerunSheet(id: item.id, home: model)
        }
        .onAppear { model.activate() }
        .onDisappear {
            finishSelectingTakes()
            model.deactivate()
        }
        .onChange(of: model.searchText) { _, _ in
            selectedTakeIDs.removeAll()
            confirmingSelectionDelete = false
        }
        .onChange(of: model.takes.map(\.id)) { _, ids in
            selectedTakeIDs.formIntersection(ids)
            if selectedTakeIDs.isEmpty { confirmingSelectionDelete = false }
        }
    }

    private var takeSelectionControls: some View {
        HStack(spacing: 12) {
            if isSelectingTakes {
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
            } else {
                Button("Select takes") { isSelectingTakes = true }
                    .buttonStyle(.designSecondary)
                    .accessibilityIdentifier("home-select-takes")
            }
        }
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

    @ViewBuilder private var content: some View {
        if model.takes.isEmpty {
            DesignSection(eyebrow: "Recent takes") {
                Text(model.emptyMessage)
                    .font(DesignFont.sans(DesignFont.body)).foregroundStyle(DesignPalette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }
            .padding(.top, 20)
        } else {
            ForEach(HomeListItem.items(HomeDayGroup.group(model.takes))) { item in
                switch item {
                case .header(let title):
                    DesignEyebrow(title).padding(.top, 20).padding(.bottom, 6)
                case .take(let take, let isFirst, let isLast):
                    takeRow(take, isFirst: isFirst, isLast: isLast)
                }
            }
            if model.hasMore {
                Button("Show older takes") { model.loadOlder() }
                    .buttonStyle(.designSecondary)
                    .accessibilityIdentifier("home-show-older")
                    .padding(.top, 20)
            }
        }
    }

    @ViewBuilder private func takeRow(_ take: HomeTake, isFirst: Bool, isLast: Bool) -> some View {
        let row = HomeTakeRow(take: take, model: model, isFirst: isFirst, isLast: isLast) {
            selection = RerunSelection(id: take.id)
        }
        if isSelectingTakes {
            HStack(alignment: .top, spacing: 8) {
                Toggle(
                    "Select take at \(take.startedAt.formatted(date: .abbreviated, time: .shortened))",
                    isOn: Binding(
                        get: { selectedTakeIDs.contains(take.id) },
                        set: { selected in
                            if selected { selectedTakeIDs.insert(take.id) } else { selectedTakeIDs.remove(take.id) }
                        }
                    )
                )
                .toggleStyle(.checkbox)
                .labelsHidden()
                .padding(.top, 12)
                .accessibilityIdentifier("home-select-" + take.id)
                .disabled(model.isDeletingSelection)
                row.disabled(true)
            }
        } else {
            row
        }
    }
}

/// One line saying what is wrong with dictation, with a Fix button that opens Settings on Health.
struct HomeAttentionBanner: View {
    let text: String
    let fix: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(text).font(DesignFont.sans(DesignFont.body)).foregroundStyle(DesignPalette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Fix", action: fix)
                .buttonStyle(.designSecondary).fixedSize()
                .accessibilityLabel("Fix: open Health in Settings")
                .accessibilityIdentifier("home-attention-fix")
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 8).fill(DesignPalette.hair2))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("home-attention")
    }
}

struct HomeTakeRow: View {
    let take: HomeTake
    var model: HomeLogModel
    /// Where the row sits in its day's card, which decides its corners, borders and the line above it.
    var isFirst = true
    var isLast = true
    var showRerun: () -> Void = {}
    @State private var hovering = false

    private var playing: Bool { model.playingID == take.id }
    private var copied: Bool { model.lastCopiedID == take.id }
    private var confirmingDelete: Bool { model.confirmingDeleteID == take.id }
    private var cardShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: isFirst ? 12 : 0, bottomLeadingRadius: isLast ? 12 : 0,
            bottomTrailingRadius: isLast ? 12 : 0, topTrailingRadius: isFirst ? 12 : 0, style: .continuous)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.time(take)).font(DesignFont.mono(11)).foregroundStyle(DesignPalette.ink2)
                if let app = take.appName, !app.isEmpty {
                    Text(app).font(DesignFont.sans(11)).foregroundStyle(DesignPalette.ink3).fixedSize(horizontal: false, vertical: true)
                }
            }.frame(width: 72, alignment: .leading).padding(.top, 2)
            VStack(alignment: .leading, spacing: 6) {
                Text(take.text ?? "No transcript. The audio is saved.")
                    .font(DesignFont.sans(DesignFont.body))
                    .foregroundStyle(take.text == nil ? DesignPalette.ink3 : DesignPalette.ink)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let source = take.importedFrom {
                    Text(HistoryImportSource.takeLabel(source))
                        .font(DesignFont.sans(DesignFont.detail)).foregroundStyle(DesignPalette.ink3)
                        .accessibilityIdentifier("home-imported-" + take.id)
                }
                takeActions
                if confirmingDelete {
                    Button("Click again to delete") { model.requestDelete(take) }
                        .buttonStyle(.designSecondary)
                        .accessibilityLabel("Confirm deleting this take")
                        .accessibilityIdentifier("home-delete-" + take.id)
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(hovering ? DesignPalette.hair2 : Color.clear)
        .background(DesignPalette.surface)
        .overlay(alignment: .top) { if !isFirst { DesignHairline() } }
        .clipShape(cardShape)
        .overlay {
            // The outline reaches past the row on the sides that join a neighbour, so only the card's outer edge shows.
            cardShape.strokeBorder(DesignPalette.hair2, lineWidth: 1)
                .padding(.top, isFirst ? 0 : -16).padding(.bottom, isLast ? 0 : -16)
        }
        .clipped()
        .contentShape(Rectangle())
        .contextMenu {
            if take.text != nil { Button("Copy") { model.copy(take) } }
            secondaryActions
        }
        .onHover { hovering = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityActions { secondaryActions }
    }

    private var takeActions: some View {
        HStack(spacing: 6) {
            if take.text != nil {
                Button {
                    model.copy(take)
                } label: {
                    Image(systemName: copied ? "checkmark" : "square.on.square")
                        .frame(width: 12)
                }
                .buttonStyle(.designSecondary)
                .help(copied ? "Copied" : "Copy this take")
                .accessibilityLabel(copied ? "Copied" : "Copy this take")
                .accessibilityIdentifier("home-copy-" + take.id)
            }
            if take.recoverable != nil {
                Button(playing ? "Stop" : "Play") { model.togglePlayback(take) }
                    .buttonStyle(.designSecondary)
                    .disabled(!model.playbackEnabled)
                    .accessibilityLabel(playing ? "Stop this recording" : "Play this recording")
                    .accessibilityIdentifier("home-play-" + take.id)
                Button("Recover") { model.recover(take) }
                    .buttonStyle(.designSecondary)
                    .disabled(!model.recoverEnabled)
                    .accessibilityLabel("Recover this take from its saved audio")
                    .accessibilityIdentifier("home-recover-" + take.id)
                if playing {
                    HStack(spacing: 4) {
                        Circle().fill(DesignPalette.accentMark).frame(width: 4, height: 4)
                            .accessibilityHidden(true)
                        Text("Playing audio").font(DesignFont.sans(DesignFont.detail))
                            .foregroundStyle(DesignPalette.accentText)
                    }
                }
            }
        }
    }

    @ViewBuilder private var secondaryActions: some View {
        if take.text != nil && (take.recoverable?.isCompleted == true || take.rerunText != nil) {
            Button("Run again…", action: showRerun)
                .accessibilityIdentifier("home-rerun-" + take.id)
        }
        if take.rawText != nil { Button("Copy before cleanup") { model.copyRaw(take) } }
        Button(confirmingDelete ? "Confirm deleting this take" : "Delete this take", role: .destructive) {
            model.requestDelete(take)
        }
    }

    static func time(_ take: HomeTake) -> String {
        take.startedAt.formatted(date: .omitted, time: .shortened)
    }
}
