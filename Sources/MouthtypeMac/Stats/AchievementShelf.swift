import AppKit
import MouthtypeCore
import SwiftUI

/// A trophy's pixel icon, scaled up by a whole number with smoothing off. Decorative: the tile carries the label.
struct TrophyImage: View {
    @Environment(\.colorScheme) private var scheme
    let spriteID: String
    let face: TrophyArt.Face
    var scale: CGFloat = 2

    var body: some View {
        let canvas = TrophyArt.canvas(spriteID: spriteID, face: face, dark: scheme == .dark)
        Group {
            if let image = canvas.image {
                Image(decorative: image, scale: 1).resizable().interpolation(.none)
            } else {
                Color.clear
            }
        }
        .frame(width: CGFloat(TrophyArt.width) * scale, height: CGFloat(TrophyArt.height) * scale)
        .accessibilityHidden(true)
    }
}

/// Equal-width tiles in as many columns as fit, every tile in a row as tall as the tallest.
struct AchievementFlow: Layout {
    /// Six columns at the page's full width, and never more.
    static let minimumTileWidth: CGFloat = 118
    static let spacing: CGFloat = 10
    static let rowSpacing: CGFloat = 14

    static func columns(for width: CGFloat) -> Int {
        min(6, max(1, Int((width + spacing) / (minimumTileWidth + spacing))))
    }

    private func rows(_ subviews: Subviews, width: CGFloat) -> (tile: CGFloat, heights: [CGFloat], columns: Int) {
        let columns = Self.columns(for: width)
        let tile = (width - Self.spacing * CGFloat(columns - 1)) / CGFloat(columns)
        var heights: [CGFloat] = []
        var index = 0
        while index < subviews.count {
            let row = subviews[index..<min(subviews.count, index + columns)]
            heights.append(row.map { $0.sizeThatFits(ProposedViewSize(width: tile, height: nil)).height }.max() ?? 0)
            index += columns
        }
        return (tile, heights, columns)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? DesignFrame.columnWidth
        let layout = rows(subviews, width: width)
        let height = layout.heights.reduce(0, +) + Self.rowSpacing * CGFloat(max(0, layout.heights.count - 1))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = rows(subviews, width: bounds.width)
        var y = bounds.minY
        for (rowIndex, height) in layout.heights.enumerated() {
            for column in 0..<layout.columns {
                let index = rowIndex * layout.columns + column
                guard index < subviews.count else { break }
                subviews[index].place(
                    at: CGPoint(x: bounds.minX + CGFloat(column) * (layout.tile + Self.spacing), y: y), anchor: .topLeading,
                    proposal: ProposedViewSize(width: layout.tile, height: height))
            }
            y += height + Self.rowSpacing
        }
    }
}

/// One trophy at its highest level: icon, the level's name, the level and its day, and how far the next one is.
struct AchievementTile: View {
    let trophy: AchievementTrophy
    let today: String
    /// Under the pointer or holding keyboard focus.
    var highlighted = false

    private var entry: AchievementShelfEntry { trophy.level }

    private var face: TrophyArt.Face {
        switch entry.state {
        case .earned: .earned(entry.tier)
        case .locked: .locked
        case .hidden: .hidden
        }
    }

    var body: some View {
        VStack(spacing: 4) {
            TrophyImage(spriteID: entry.id, face: face)
            Text(entry.state == .hidden ? "Hidden" : entry.name)
                .font(DesignFont.sans(13)).foregroundStyle(trophy.isEarned ? DesignPalette.ink : DesignPalette.sideGlyph)
                .fixedSize(horizontal: false, vertical: true)
            Text(sub).font(DesignFont.sans(12.5)).foregroundStyle(DesignPalette.sideGlyph)
                .fixedSize(horizontal: false, vertical: true)
            if let next = Self.nextLine(trophy) {
                Text(next).font(DesignFont.sans(12.5)).foregroundStyle(DesignPalette.sideGlyph)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if entry.isNew { NewTag() }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 2).padding(.vertical, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(RoundedRectangle(cornerRadius: 8).fill(highlighted ? DesignPalette.soft : Color.clear))
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityLabel(trophy, today: today))
    }

    private var sub: String {
        switch entry.state {
        case .earned: Self.levelText(entry, today: today)
        case .locked(let progress): progress.line
        case .hidden: "Keep talking"
        }
    }

    /// "Silver · Oct 9", or just the level when no day is known. VoiceOver keeps "earned before trophies".
    static func levelText(_ entry: AchievementShelfEntry, today: String) -> String {
        let text = earnedText(entry, today: today)
        if text == "Earned before trophies" { return entry.tier.title }
        return "\(entry.tier.title) · \(text.dropFirst("Earned ".count))"
    }

    static func nextLine(_ trophy: AchievementTrophy) -> String? {
        guard case .locked(let progress) = trophy.next?.state else { return nil }
        return progress.line
    }

    /// The line a hovered or focused trophy shows under its group's heading.
    static func line(_ entry: AchievementShelfEntry) -> String {
        switch entry.state {
        case .earned: "\(entry.name): \(entry.copy)"
        case .locked(let progress): "\(entry.name): locked. \(progress.line)"
        case .hidden: "Hidden: Keep talking."
        }
    }

    static func earnedText(_ entry: AchievementShelfEntry, today: String) -> String {
        guard case .earned(let day) = entry.state else { return "" }
        if entry.isApproximate || day == nil { return "Earned before trophies" }
        return "Earned \(StatsFormat.recordDate(day ?? "", today: today))"
    }

    /// Name, level, the earned date and the line of copy or the progress, then what's next.
    static func accessibilityLabel(_ trophy: AchievementTrophy, today: String) -> String {
        let entry = trophy.level
        let tier = entry.tier.title.lowercased()
        let tag = entry.isNew ? ", new" : ""
        switch entry.state {
        case .earned:
            let next = nextLine(trophy).map { " Next, \(trophy.next?.name ?? ""): \($0)" } ?? ""
            return "\(entry.name), \(tier), \(earnedText(entry, today: today).lowercased())\(tag). \(entry.copy)\(next)"
        case .locked(let progress):
            return "\(entry.name), \(tier), locked. \(progress.line)"
        case .hidden:
            return "Hidden trophy, locked. Keep talking."
        }
    }
}

/// Every trophy in one grid, with one line above it for the trophy being looked at.
private struct AchievementGrid: View {
    let trophies: [AchievementTrophy]
    let today: String
    @State private var hovered: String?
    @FocusState private var focused: String?

    private var shown: String? { hovered ?? focused }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Every line is laid out so showing one never moves the tiles under the pointer.
            ZStack(alignment: .topLeading) {
                ForEach(trophies) { trophy in
                    Text(AchievementTile.line(trophy.level))
                        .font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                        .fixedSize(horizontal: false, vertical: true)
                        .opacity(shown == trophy.id ? 1 : 0)
                }
            }
            .accessibilityHidden(true)
            AchievementFlow {
                ForEach(trophies) { trophy in
                    AchievementTile(trophy: trophy, today: today, highlighted: shown == trophy.id)
                        .focusable(true, interactions: .activate)
                        .focused($focused, equals: trophy.id)
                        .onHover { inside in
                            if inside { hovered = trophy.id } else if hovered == trophy.id { hovered = nil }
                        }
                }
            }
        }
    }
}

/// The small NEW pill, on a tile and on the hidden shelf.
private struct NewTag: View {
    var body: some View {
        Text("NEW").font(DesignFont.mono(DesignFont.eyebrow).weight(.bold)).tracking(1)
            .foregroundStyle(DesignPalette.onAccent)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(DesignPalette.accent))
            .accessibilityLabel("New trophies")
    }
}

/// The three latest levels beside the high scores. With the shelf hidden it says so and offers to show it.
struct StatsRecentTrophies: View {
    let model: AchievementModel
    let today: String

    /// The latest levels reached first, one per trophy; ones with no known day come last.
    static func latest(_ entries: [AchievementShelfEntry], count: Int = 3) -> [AchievementShelfEntry] {
        let earned = AchievementEngine.trophies(entries).compactMap { trophy -> (AchievementShelfEntry, String)? in
            guard case .earned(let day) = trophy.level.state else { return nil }
            return (trophy.level, day ?? "")
        }
        return earned.sorted { $0.1 > $1.1 }.prefix(count).map(\.0)
    }

    var body: some View {
        if model.isEnabled, !model.entries.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                if model.isShelfHidden {
                    StatsHeading("Trophies").padding(.bottom, 6)
                    HStack(spacing: 8) {
                        Text("Trophies hidden.").font(DesignFont.sans(14)).foregroundStyle(DesignPalette.sideGlyph)
                        if model.hasNew { NewTag() }
                        Spacer(minLength: 0)
                        Button("Show") { model.setShelfHidden(false) }.buttonStyle(.designSecondary).fixedSize()
                            .accessibilityLabel("Show trophies").accessibilityIdentifier("stats-show-trophies")
                    }
                } else {
                    StatsHeading("Trophies · \(model.earnedCount) of \(model.trophies.count)").padding(.bottom, 6)
                    ForEach(Self.latest(model.entries)) { entry in
                        HStack(spacing: 10) {
                            TrophyImage(spriteID: entry.id, face: .earned(entry.tier), scale: 1)
                            Text(entry.name).font(DesignFont.sans(14)).foregroundStyle(DesignPalette.ink)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            Text(AchievementTile.levelText(entry, today: today)).font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 4)
                        .help(entry.copy)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(AchievementTile.accessibilityLabel(AchievementTrophy(level: entry), today: today))
                    }
                    if model.earnedCount == 0 {
                        Text("Nothing yet. Your first take earns one.").font(DesignFont.sans(14)).foregroundStyle(DesignPalette.sideGlyph)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The whole shelf at the bottom of Stats, one grid, with a control to hide it.
struct AchievementShelfCard: View {
    let model: AchievementModel
    let today: String
    /// With no takes yet: the first three tiles and a line, instead of every group.
    var isEmptyState = false
    /// The expanded shelf has been on screen since its NEW tags were last cleared.
    @State private var wasSeen = false

    /// How much of the shelf has to be in the window. Small, as the whole shelf is often taller than it.
    private static let seenFraction = 0.1

    var body: some View {
        // Hidden, the shelf is gone from the page with history; the recent column says so there.
        if model.isEnabled, !model.entries.isEmpty, isEmptyState || !model.isShelfHidden {
            VStack(alignment: .leading, spacing: 0) {
                header
                if !model.isShelfHidden {
                    // Stats builds the whole page at once, so appearing doesn't mean it can be seen.
                    VStack(alignment: .leading, spacing: 0) { shelf }
                        .onScrollVisibilityChange(threshold: Self.seenFraction) { isVisible in
                            if isVisible {
                                wasSeen = true
                                model.shelfShown()
                            } else {
                                leave()
                            }
                        }
                        .onDisappear(perform: leave)
                }
            }
        }
    }

    private func leave() {
        guard wasSeen else { return }
        wasSeen = false
        model.shelfSeen()
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            if model.isShelfHidden {
                Text("Trophies hidden.").font(DesignFont.sans(14)).foregroundStyle(DesignPalette.sideGlyph)
                if model.hasNew { NewTag() }
                Spacer(minLength: 8)
                Button("Show") {
                    model.setShelfHidden(false)
                    model.shelfShown()
                }.buttonStyle(.designSecondary).fixedSize()
                    .accessibilityLabel("Show trophies").accessibilityIdentifier("stats-show-trophies")
            } else {
                StatsHeading("All trophies", size: 16)
                Spacer(minLength: 8)
                Button("Hide trophies") { model.setShelfHidden(true) }.buttonStyle(HomeQuietButtonStyle()).fixedSize()
                    .padding(.trailing, -9)
                    .accessibilityIdentifier("stats-hide-trophies")
            }
        }
    }

    @ViewBuilder private var shelf: some View {
        if isEmptyState {
            AchievementFlow {
                ForEach(model.trophies.prefix(3)) { AchievementTile(trophy: $0, today: today) }
            }
            .padding(.top, 12)
            Text("Nothing yet. Your first take earns one.").font(DesignFont.sans(14)).foregroundStyle(DesignPalette.sideGlyph)
                .fixedSize(horizontal: false, vertical: true).padding(.top, 12)
        } else {
            // Catalog order, which ends with the three hidden ones.
            AchievementGrid(trophies: model.trophies, today: today).padding(.top, 6)
            Text("Levels go bronze, silver, gold, then full color. Turn trophies off in Settings, Mac.")
                .font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                .fixedSize(horizontal: false, vertical: true).padding(.top, 16)
        }
    }
}
