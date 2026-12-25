import AppKit
import MouthtypeCore
import SwiftUI

/// A pixel trophy cup drawn from its template at whole pixels, scaled up with smoothing off. Decorative: the tile carries the label.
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
    /// Six columns at the page's full width.
    static let minimumTileWidth: CGFloat = 118
    static let spacing: CGFloat = 10
    static let rowSpacing: CGFloat = 14

    static func columns(for width: CGFloat) -> Int {
        max(1, Int((width + spacing) / (minimumTileWidth + spacing)))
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

/// One trophy: its cup, name, and the day it was earned or how far along it is.
struct AchievementTile: View {
    let entry: AchievementShelfEntry
    let today: String
    /// Under the pointer or holding keyboard focus.
    var highlighted = false

    private var isEarned: Bool { if case .earned = entry.state { true } else { false } }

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
                .font(DesignFont.sans(13)).foregroundStyle(isEarned ? DesignPalette.ink : DesignPalette.sideGlyph)
                .fixedSize(horizontal: false, vertical: true)
            Text(sub).font(DesignFont.sans(12.5)).foregroundStyle(DesignPalette.sideGlyph)
                .fixedSize(horizontal: false, vertical: true)
            if entry.isNew { NewTag() }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 2).padding(.vertical, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(RoundedRectangle(cornerRadius: 8).fill(highlighted ? DesignPalette.soft : Color.clear))
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityLabel(entry, today: today))
    }

    private var sub: String {
        switch entry.state {
        case .earned:
            let text = Self.earnedText(entry, today: today)
            return text == "Earned before trophies" ? "Before trophies" : String(text.dropFirst("Earned ".count))
        case .locked(let progress): return progress.line
        case .hidden: return "Keep talking"
        }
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

    /// Name, tier, the line of copy, and the earned date or the progress.
    static func accessibilityLabel(_ entry: AchievementShelfEntry, today: String) -> String {
        let tier = entry.tier.rawValue
        let tag = entry.isNew ? ", new" : ""
        switch entry.state {
        case .earned:
            return "\(entry.name), \(tier), \(earnedText(entry, today: today).lowercased())\(tag). \(entry.copy)"
        case .locked(let progress):
            return "\(entry.name), \(tier), locked. \(progress.line)"
        case .hidden:
            return "Hidden trophy, locked. Keep talking."
        }
    }
}

/// One group of the shelf: its heading, the line of the trophy being looked at, and the tiles.
private struct AchievementGroupView: View {
    let title: String
    let entries: [AchievementShelfEntry]
    let today: String
    @State private var hovered: String?
    @FocusState private var focused: String?

    private var shown: String? { hovered ?? focused }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            StatsHeading(title)
            // Every line is laid out so showing one never moves the tiles under the pointer.
            ZStack(alignment: .topLeading) {
                ForEach(entries) { entry in
                    Text(AchievementTile.line(entry))
                        .font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                        .fixedSize(horizontal: false, vertical: true)
                        .opacity(shown == entry.id ? 1 : 0)
                }
            }
            .accessibilityHidden(true)
            AchievementFlow {
                ForEach(entries) { entry in
                    AchievementTile(entry: entry, today: today, highlighted: shown == entry.id)
                        .focusable(true, interactions: .activate)
                        .focused($focused, equals: entry.id)
                        .onHover { inside in
                            if inside { hovered = entry.id } else if hovered == entry.id { hovered = nil }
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

/// The three latest trophies beside the high scores. With the shelf hidden it says so and offers to show it.
struct StatsRecentTrophies: View {
    let model: AchievementModel

    /// The latest earned first; ones with no known day come last.
    static func latest(_ entries: [AchievementShelfEntry], count: Int = 3) -> [AchievementShelfEntry] {
        let earned = entries.compactMap { entry -> (AchievementShelfEntry, String)? in
            guard case .earned(let day) = entry.state else { return nil }
            return (entry, day ?? "")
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
                    StatsHeading("Trophies · \(model.earnedCount) of \(model.entries.count)").padding(.bottom, 6)
                    ForEach(Self.latest(model.entries)) { entry in
                        HStack(spacing: 10) {
                            TrophyImage(spriteID: entry.id, face: .earned(entry.tier), scale: 1)
                            Text(entry.name).font(DesignFont.sans(14)).foregroundStyle(DesignPalette.ink)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            Text(entry.group.title).font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 4)
                        .help(entry.copy)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(entry.name), \(entry.group.title). \(entry.copy)")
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

/// The whole shelf at the bottom of Stats, grouped tiles, with a control to hide it.
struct AchievementShelfCard: View {
    let model: AchievementModel
    let today: String
    /// With no takes yet: the first three tiles and a line, instead of every group.
    var isEmptyState = false

    var body: some View {
        // Hidden, the shelf is gone from the page with history; the recent column says so there.
        if model.isEnabled, !model.entries.isEmpty, isEmptyState || !model.isShelfHidden {
            VStack(alignment: .leading, spacing: 0) {
                header
                if !model.isShelfHidden { shelf }
            }
            .onAppear { model.shelfShown() }
            .onDisappear { model.shelfSeen() }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            if model.isShelfHidden {
                Text("Trophies hidden.").font(DesignFont.sans(14)).foregroundStyle(DesignPalette.sideGlyph)
                if model.hasNew { NewTag() }
                Spacer(minLength: 8)
                Button("Show") { model.setShelfHidden(false) }.buttonStyle(.designSecondary).fixedSize()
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
                ForEach(model.entries.filter { !$0.isHidden }.prefix(3)) { AchievementTile(entry: $0, today: today) }
            }
            .padding(.top, 12)
            Text("Nothing yet. Your first take earns one.").font(DesignFont.sans(14)).foregroundStyle(DesignPalette.sideGlyph)
                .fixedSize(horizontal: false, vertical: true).padding(.top, 12)
        } else {
            ForEach(AchievementGroup.allCases, id: \.self) { group in
                let tiles = model.entries.filter { $0.group == group }
                if !tiles.isEmpty {
                    AchievementGroupView(title: group.title, entries: tiles, today: today).padding(.top, 18)
                }
            }
            Text("Turn trophies off in Settings, Mac. Cup colour is the tier: bronze, silver, gold.")
                .font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                .fixedSize(horizontal: false, vertical: true).padding(.top, 16)
        }
    }
}

private extension AchievementShelfEntry {
    /// A hidden-kind trophy, earned or not.
    var isHidden: Bool { group == .hidden }
}
