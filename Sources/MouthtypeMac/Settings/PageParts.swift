import SwiftUI

// Pieces the Style and Appearance pages share. Sizes come from the redesign drawings.

extension EnvironmentValues {
    /// The side padding of a `PageRow`: 14 pt inside a bordered list, none for rows that stand on the page.
    @Entry var pageRowInset: CGFloat = 14
}

/// A group of rows under a heading, in one bordered list.
struct PageSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PageHeading(title)
            DesignList(content: content)
        }
        .padding(.top, 12)
    }
}

struct PageHeading: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(DesignFont.sans(16, .semibold)).foregroundStyle(DesignPalette.ink)
            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
    }
}

/// A setting: title and detail left, controls right, or below when they don't fit beside the label.
struct PageRow<Controls: View>: View {
    @Environment(\.pageRowInset) private var inset
    let title: String
    var detail: String?
    @ViewBuilder var controls: () -> Controls

    private var label: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(DesignFont.sans(14.5, .medium)).foregroundStyle(DesignPalette.ink)
                .fixedSize(horizontal: false, vertical: true)
            if let detail, !detail.isEmpty { PageNote(detail) }
        }
    }

    private var trailing: some View { HStack(spacing: 8) { controls() } }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 24) {
                label.frame(minWidth: 180, idealWidth: 180, maxWidth: .infinity, alignment: .leading)
                trailing.layoutPriority(1)
            }
            VStack(alignment: .leading, spacing: 8) {
                label.frame(maxWidth: .infinity, alignment: .leading)
                trailing
            }
        }
        .padding(.horizontal, inset).padding(.vertical, 9)
        .frame(minHeight: 62)
    }
}

/// Secondary text on a page.
struct PageNote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension View {
    /// The edge of a card that is one of a row of choices: a hairline, or a 2 pt ink ring when picked.
    func choiceCard(selected: Bool) -> some View {
        padding(.horizontal, 14).padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(DesignPalette.surface))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(selected ? DesignPalette.ink : DesignPalette.hair2, lineWidth: selected ? 2 : 1))
    }
}

/// The name of a choice card, with a tick when it is the one picked.
struct ChoiceCardTitle: View {
    let title: String
    let selected: Bool

    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(DesignFont.serif(21)).foregroundStyle(DesignPalette.ink)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            if selected {
                Image(systemName: "checkmark").font(.system(size: 13, weight: .medium)).foregroundStyle(DesignPalette.ink)
                    .accessibilityHidden(true)
            }
        }
    }
}
