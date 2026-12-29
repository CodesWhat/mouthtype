import Foundation
import MouthtypeCore
import Observation

@MainActor @Observable final class PhraseEditor {
    let store: FilePhrases
    private(set) var items: [Snippet] = []
    private(set) var original: Snippet?
    var trigger = ""
    var expansion = ""
    private(set) var error: String?
    private(set) var loadFailed = false
    /// True while its New or Edit sheet is up.
    private(set) var isEditing = false

    var isDirty: Bool { trigger != (original?.trigger ?? "") || expansion != (original?.expansion ?? "") }
    var canSave: Bool {
        !loadFailed && isDirty && !FilePhrases.triggerKey(trigger).isEmpty
            && !expansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init(store: FilePhrases) {
        self.store = store
        reload()
    }

    /// Writes the phrases to `url` as `trigger,expansion` CSV. Returns whether it was written; failure lands in `error`.
    @discardableResult
    func exportCSV(to url: URL) -> Bool {
        do {
            try Data(SpellingCSV.export(items).utf8).write(to: url, options: .atomic)
            return true
        } catch {
            self.error = "Could not export: \(error.localizedDescription)"
            return false
        }
    }

    func reload() {
        guard !isDirty else { return }
        do {
            items = try store.all()
            loadFailed = false
            error = nil
            if let original { setDraft(items.first { FilePhrases.triggerKey($0.trigger) == FilePhrases.triggerKey(original.trigger) }) }
        } catch {
            self.error = error.localizedDescription
            loadFailed = true
        }
    }

    func select(_ phrase: Snippet) {
        guard !isDirty else { return }
        setDraft(phrase)
        isEditing = true
        error = nil
    }

    func newPhrase() {
        guard !isDirty else { return }
        setDraft(nil)
        isEditing = true
        error = nil
    }

    func cancel() {
        setDraft(original)
        error = nil
        isEditing = false
    }

    /// The sheet went away with its page, which keeps the draft.
    func endEditing() { isEditing = false }

    func save() {
        guard canSave else { return }
        do {
            let phrase = Snippet(trigger: trigger.split(whereSeparator: \.isWhitespace).joined(separator: " "), expansion: expansion)
            try store.save(original: original, phrase: phrase)
            setDraft(phrase)
            reload()
        } catch { self.error = error.localizedDescription }
    }

    /// The sheet's Delete. It takes out the saved phrase and drops any draft typed over it, so the sheet asks first when there is one.
    /// Returns how to put the phrase back, or nil when nothing was deleted.
    @discardableResult
    func delete() -> DeletedItem? {
        guard !loadFailed, let original else { return nil }
        do {
            let index = try store.remove(original)
            setDraft(nil)
            reload()
            return deleted(original, at: index)
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    /// The trash on a phrase's row, which leaves the draft alone.
    @discardableResult
    func delete(_ phrase: Snippet) -> DeletedItem? {
        guard !isDirty, !loadFailed else { return nil }
        do {
            let index = try store.remove(phrase)
            reload()
            return deleted(phrase, at: index)
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    private func deleted(_ phrase: Snippet, at index: Int) -> DeletedItem {
        DeletedItem(name: phrase.trigger) { [self] in
            do {
                try store.insert(phrase, at: index)
                reload()
                return nil
            } catch {
                return error.localizedDescription
            }
        }
    }

    func draftSnapshot() -> DraftRecovery.Draft? {
        isDirty ? DraftRecovery.Draft(kind: .phrase, trigger: trigger, expansion: expansion) : nil
    }

    private func setDraft(_ phrase: Snippet?) {
        original = phrase
        trigger = phrase?.trigger ?? ""
        expansion = phrase?.expansion ?? ""
    }
}

/// The kind tag on a Transforms page row, worked out from the saved text. A clipboard placeholder wins, then a date placeholder,
/// then a multi-line body, and everything else is plain text. The data format has no kind field.
enum TransformKind: Equatable {
    case text, lines(Int), clipboard, date

    var title: String {
        switch self {
        case .text: "TEXT"
        case let .lines(count): "\(count) LINES"
        case .clipboard: "CLIPBOARD"
        case .date: "DATE"
        }
    }

    static func of(_ phrase: Snippet) -> TransformKind {
        let text = phrase.expansion
        if text.localizedCaseInsensitiveContains("{clipboard}") { return .clipboard }
        if text.localizedCaseInsensitiveContains("{date}") { return .date }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
        return lines > 1 ? .lines(lines) : .text
    }
}

extension PhraseEditor {
    /// The saved phrases that match a search, by trigger, text or kind. An empty search matches everything.
    func matching(_ query: String) -> [Snippet] {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return items }
        return items.filter { phrase in
            terms.allSatisfy { term in
                phrase.trigger.localizedCaseInsensitiveContains(term) || phrase.expansion.localizedCaseInsensitiveContains(term)
                    || TransformKind.of(phrase).title.localizedCaseInsensitiveContains(term)
            }
        }
    }
}
