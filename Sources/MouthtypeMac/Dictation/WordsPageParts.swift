import SwiftUI

// Pieces the Dictionary and Transforms pages and their sheets share. Sizes come from the redesign drawings.

/// A 30 pt glyph button. `shown` false keeps its place, its focus and its accessibility, and only stops drawing it.
struct WordsIconButtonStyle: ButtonStyle {
    var shown = true
    var tint = DesignPalette.sideGlyph

    func makeBody(configuration: Configuration) -> some View {
        IconBody(configuration: configuration, shown: shown, tint: tint)
    }

    private struct IconBody: View {
        let configuration: Configuration
        let shown: Bool
        let tint: Color
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.system(size: 14))
                .foregroundStyle(shown ? tint.opacity(isEnabled ? 1 : 0.45) : Color.clear)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 8).fill(configuration.isPressed ? DesignPalette.sel : Color.clear))
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
    }
}

/// One list row. The content learns whether to draw its quiet actions: the pointer is on the row or one of its controls has
/// keyboard focus. Nothing is added or removed, so the layout never moves.
struct WordsRow<Content: View>: View {
    @ViewBuilder var content: (_ shown: Bool, _ focus: FocusState<Int?>.Binding) -> Content
    @State private var hovering = false
    @FocusState private var focused: Int?

    var body: some View {
        HStack(spacing: 12) { content(hovering || focused != nil, $focused) }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 53, alignment: .leading)
            .background(hovering ? DesignPalette.soft : Color.clear)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .accessibilityElement(children: .contain)
    }
}

struct WordsRowMenu<Items: View>: View {
    let label: String
    @ViewBuilder var items: () -> Items

    var body: some View {
        Menu(content: items) {
            Image(systemName: "ellipsis")
                .font(.system(size: 14))
                .foregroundStyle(DesignPalette.sideGlyph)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(label)
    }
}

/// The pencil and trash at the end of a row. The row itself already edits, so the pencil is for the pointer only.
struct WordsRowActions: View {
    let shown: Bool
    var focus: FocusState<Int?>.Binding
    var disabled: Bool
    let deleteLabel: String
    let edit: () -> Void
    let delete: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            Button(action: edit) { Image(systemName: "pencil") }
                .buttonStyle(WordsIconButtonStyle(shown: shown))
                .focusable(false).accessibilityHidden(true)
            Button(action: delete) { Image(systemName: "trash") }
                .buttonStyle(WordsIconButtonStyle(shown: shown))
                .focused(focus, equals: 2)
                .accessibilityLabel(deleteLabel)
        }
        .disabled(disabled)
        .frame(width: 62)
    }
}

/// The quiet line above a list that says what the list does.
struct WordsIntro: View {
    let text: String

    var body: some View {
        Text(text).font(DesignFont.sans(14.5)).foregroundStyle(DesignPalette.ink)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(DesignPalette.soft))
    }
}

/// A bordered box that stands where a list would, with why it's empty.
struct WordsEmptyNote: View {
    let text: String
    let identifier: String

    var body: some View {
        Text(text).font(DesignFont.sans(15)).foregroundStyle(DesignPalette.ink)
            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity).padding(.horizontal, 24).padding(.vertical, 40)
            .wordsListBorder()
            .accessibilityIdentifier(identifier)
    }
}

struct WordsErrorLine: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.circle").font(DesignFont.sans(13)).foregroundStyle(DesignPalette.danger)
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension View {
    /// The bordered, rounded edge of a list. Unlike `DesignList` it wraps a lazy stack without building every row.
    func wordsListBorder() -> some View {
        clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DesignPalette.hair2, lineWidth: 1))
    }

    /// The bordered box around a text field in a sheet, with the accent ring while it has focus.
    func wordsField(focused: Bool, minHeight: CGFloat = 34) -> some View {
        padding(.horizontal, 11).frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(DesignPalette.surface))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(focused ? DesignPalette.accentMark : DesignPalette.hair, lineWidth: focused ? 2 : 1))
    }
}

/// The frame of a New or Edit sheet: a serif title, the close button in the corner and the fields.
struct WordsSheet<Content: View>: View {
    let title: String
    var width: CGFloat = 500
    var unsaved = false
    var closeLabel = "Close without saving"
    var closeIdentifier = ""
    var escapeCloses = false
    let close: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title).font(DesignFont.serif(DesignFont.headline)).foregroundStyle(DesignPalette.ink)
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if unsaved { Text("Unsaved changes").font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph) }
            }
            .padding(.trailing, 48)
            content()
        }
        .padding(24)
        .frame(width: width)
        .background(DesignPalette.surface)
        .overlay(alignment: .topTrailing) {
            DesignCloseButton(label: closeLabel, action: close)
                .keyboardShortcut(escapeCloses ? .cancelAction : nil)
                .accessibilityIdentifier(closeIdentifier)
                .padding(14)
        }
    }
}

/// A sheet label over its field and the note under it.
struct WordsField<Content: View>: View {
    let label: String
    var note: String?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(DesignFont.sans(14.5, .medium)).foregroundStyle(DesignPalette.ink)
            content()
            if let note {
                Text(note).font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Delete or the keyboard hint on the left, Cancel and Save on the right.
struct WordsSheetFooter<Save: View>: View {
    var delete: (() -> Void)?
    var deleteDisabled = false
    var deleteLabel = "Delete"
    var showsHint = true
    var escapeCancels = false
    let cancel: () -> Void
    @ViewBuilder var save: () -> Save

    var body: some View {
        HStack(spacing: 8) {
            if let delete {
                Button("Delete", role: .destructive, action: delete).buttonStyle(.designSecondaryLarge)
                    .disabled(deleteDisabled).accessibilityLabel(deleteLabel).fixedSize()
            }
            if showsHint {
                Text("\u{2318}\u{21A9} saves, Esc cancels").font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button("Cancel", action: cancel).buttonStyle(HomeQuietButtonStyle())
                .keyboardShortcut(escapeCancels ? .cancelAction : nil).fixedSize()
            save().buttonStyle(.designPrimaryLarge).fixedSize()
        }
        .padding(.top, 6)
    }
}
