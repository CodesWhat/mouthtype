import MouthtypeCore
import SwiftUI

/// Suggestions at the top of the Dictionary page: one card of rows, then a collapsed Maybe row for the weaker guesses.
/// One short note when there is nothing to offer and no words yet; with words and nothing to say, the section takes no room.
struct SpellingSuggestionsSection: View {
    var model: SpellingSuggestionsModel
    var editor: SpellingEditor
    /// Opens the first row's examples. Previews use it; the app starts with every row collapsed.
    var expandFirst = false
    @State private var showMaybe = false

    var body: some View {
        if !model.suggestions.isEmpty || editor.items.isEmpty || model.undo != nil || model.error != nil {
            content.padding(.bottom, 22)
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !model.suggestions.isEmpty {
                Text("Suggestions, heard a lot lately").font(DesignFont.sans(14.5, .semibold)).foregroundStyle(DesignPalette.ink)
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                DesignList {
                    ForEach(model.confident) { row($0, expanded: expandFirst && $0.id == model.confident.first?.id) }
                    if !model.maybe.isEmpty {
                        maybeToggle
                        if showMaybe { ForEach(model.maybe) { row($0, expanded: false) } }
                    }
                }
            } else if editor.items.isEmpty {
                Text("No suggestions yet. Mouthtype looks at your recent takes for names it keeps mishearing.")
                    .font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("spelling-suggestions-empty")
            }
            if let undo = model.undo {
                HStack(spacing: 8) {
                    Label(undo.message, systemImage: "checkmark.circle").font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Undo") { model.undoLast() }.buttonStyle(.designSecondary).disabled(editor.isDirty || editor.loadFailed)
                        .accessibilityLabel("Undo: \(undo.message)").accessibilityIdentifier("spelling-suggestion-undo")
                }
            }
            if let error = model.error {
                WordsErrorLine(text: error)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Suggestions")
    }

    private var maybeToggle: some View {
        let count = model.maybe.count
        return Button {
            showMaybe.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: showMaybe ? "chevron.down" : "chevron.right").font(.system(size: 10, weight: .semibold)).frame(width: 10)
                    .accessibilityHidden(true)
                Text("Maybe · \(count) weaker guess\(count == 1 ? "" : "es")").fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
            .padding(.horizontal, 14).frame(maxWidth: .infinity, minHeight: 40, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Maybe, \(count) weaker guess\(count == 1 ? "" : "es")")
        .accessibilityValue(showMaybe ? "Shown" : "Hidden")
        .accessibilityHint("Shows or hides the weaker guesses")
        .accessibilityIdentifier("spelling-suggestions-maybe")
    }

    private func row(_ suggestion: SpellingSuggestion, expanded: Bool) -> some View {
        SpellingSuggestionRow(suggestion: suggestion, model: model, busy: editor.isDirty || editor.loadFailed, expanded: expanded)
    }
}

struct SpellingSuggestionRow: View {
    let suggestion: SpellingSuggestion
    var model: SpellingSuggestionsModel
    var busy: Bool
    @State private var expanded: Bool

    init(suggestion: SpellingSuggestion, model: SpellingSuggestionsModel, busy: Bool, expanded: Bool = false) {
        self.suggestion = suggestion
        self.model = model
        self.busy = busy
        _expanded = State(initialValue: expanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 12) {
                    summary.frame(maxWidth: .infinity, alignment: .leading)
                    actions
                }
                VStack(alignment: .leading, spacing: 6) {
                    summary.frame(maxWidth: .infinity, alignment: .leading)
                    actions
                }
            }
            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    if suggestion.kind != .removeHazard {
                        Text(Self.reason(suggestion)).font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                    }
                    ForEach(Array(suggestion.evidence.prefix(5).enumerated()), id: \.offset) { _, item in
                        Text(Self.highlighted(item.fragment, terms: suggestion.heardForms + [suggestion.written]))
                            .font(DesignFont.sans(13)).foregroundStyle(DesignPalette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }.padding(.bottom, 4)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8).frame(minHeight: 53)
        .accessibilityElement(children: .contain)
    }

    private var summary: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if suggestion.kind == .removeHazard {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.title(suggestion)).font(DesignFont.sans(14.5, .semibold)).foregroundStyle(DesignPalette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(Self.reason(suggestion)).font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                HeardFlow(spacing: 8) {
                    Text(suggestion.written).font(DesignFont.sans(14.5, .semibold)).foregroundStyle(DesignPalette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("for").font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                    ForEach(suggestion.heardForms, id: \.self) { HeardChip(text: $0) }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.title(suggestion) + ". " + Self.reason(suggestion))
    }

    private var actions: some View {
        HStack(spacing: 8) {
            if !suggestion.evidence.isEmpty {
                Button(expanded ? "Hide examples" : "Examples") { expanded.toggle() }
                    .buttonStyle(HomeQuietButtonStyle()).fixedSize()
                    .accessibilityLabel(expanded ? "Hide examples for \(Self.title(suggestion))" : "Show examples for \(Self.title(suggestion))")
            }
            if suggestion.kind == .removeHazard {
                Button("Remove") { model.remove(suggestion) }.buttonStyle(.designSecondaryLarge).disabled(busy).fixedSize()
                    .accessibilityLabel("Remove: \(Self.title(suggestion))")
            } else {
                Button("Add") { model.add(suggestion) }.buttonStyle(.designSecondaryLarge).disabled(busy).fixedSize()
                    .accessibilityLabel("Add: \(Self.title(suggestion))")
            }
            Button {
                model.dismiss(suggestion)
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(WordsIconButtonStyle()).accessibilityLabel("Dismiss: \(Self.title(suggestion))")
        }
    }

    static func title(_ suggestion: SpellingSuggestion) -> String {
        if suggestion.kind == .removeHazard {
            let pairs =
                suggestion.hazardRules.isEmpty
                ? ["‘\(suggestion.heardForms.first ?? "")’ → \(suggestion.written)"]
                : suggestion.hazardRules.map { "‘\($0.heard)’ → \($0.written)" }
            let list =
                pairs.count <= 2
                ? pairs.joined(separator: " and ")
                : pairs.dropLast().joined(separator: ", ") + ", and " + pairs[pairs.count - 1]
            return "Remove " + list
        }
        return suggestion.heardForms.joined(separator: ", ") + " → " + suggestion.written
    }

    static func reason(_ suggestion: SpellingSuggestion) -> String {
        let times = suggestion.count == 1 ? "1 time" : "\(suggestion.count) times"
        if suggestion.kind == .removeHazard {
            return suggestion.count == 0 ? "Matched nothing in your recent takes." : "Rewrites an everyday English word. Heard \(times)."
        }
        return "Heard \(times)"
    }

    /// Bolds each match of a heard or written form, ignoring case.
    static func highlighted(_ fragment: String, terms: [String]) -> AttributedString {
        var text = AttributedString(fragment)
        for term in terms where !term.isEmpty {
            var from = text.startIndex
            while from < text.endIndex, let range = text[from...].range(of: term, options: .caseInsensitive) {
                text[range].font = DesignFont.sans(DesignFont.detail, .semibold)
                text[range].backgroundColor = DesignPalette.sel
                from = range.upperBound
            }
        }
        return text
    }
}
