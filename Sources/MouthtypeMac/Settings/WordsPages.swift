import SwiftUI

/// The Dictionary page, or why there is none. `SpellingEditorView` is the whole page: title row, suggestions and words.
struct SavedSpellingsPage: View {
    var model: SettingsModel

    var body: some View {
        if let spellingEditor {
            spellingEditor
        } else {
            DesignPage(title: SettingsPage.dictionary.headline, titleIdentifier: "dictionary-title") {
                WordsEmptyNote(text: "Saved spellings are unavailable.", identifier: "spelling-unavailable")
            }
        }
    }

    var spellingEditor: SpellingEditorView? {
        guard let editor = model.spellings, let suggestions = model.spellingSuggestions else { return nil }
        return SpellingEditorView(
            editor: editor, suggestions: suggestions, revealAdvanced: { if model.resolveDraft(.leaving) { model.revealAdvanced(.boostWords) } })
    }
}

/// The Transforms page, or why there is none. `PhraseEditorView` is the whole page: title row, tabs and lists.
struct PhrasesPage: View {
    var model: SettingsModel
    var cleaner: (any CleanupModelManaging)?

    var body: some View {
        if let editor = model.phrases {
            PhraseEditorView(editor: editor, transformModel: cleaner as? CleanupSelection, settings: model, customTransforms: model.customTransforms)
        } else {
            DesignPage(title: SettingsPage.transforms.headline, titleIdentifier: "transforms-title") {
                WordsEmptyNote(text: "Phrases are unavailable.", identifier: "phrase-unavailable")
            }
        }
    }
}
