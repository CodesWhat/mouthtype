import AppKit
import MouthtypeCore

/// The stats line and the last few takes, newest first. Choosing one copies its text.
@MainActor
final class HistoryMenuSection: NSObject, MenuSection {
    nonisolated static let recentCount = 5
    static let titleLimit = 50

    /// What one read of history returns.
    struct Snapshot: Sendable {
        var stats: StatsSummary
        var records: [TakeRecord]
    }

    private let store: TranscriptStore?
    private let now: @MainActor () -> Date
    private let statsItem = NSMenuItem()
    private let parent = NSMenuItem(title: "Recent Takes", action: nil, keyEquivalent: "")
    private let onError: @MainActor (String?) -> Void
    private let copy: @MainActor (String) -> Void
    private var recentItems: [NSMenuItem] = []
    /// The read behind the menu. Replaceable so a test can count or hold it.
    var fetch: @Sendable (TranscriptStore, Date) throws -> Snapshot = { store, now in
        Snapshot(stats: try store.stats(now: now), records: try store.recentTakes(limit: HistoryMenuSection.recentCount))
    }
    /// Called when the section's items appear or disappear after a read, so the menu can lay itself out again.
    var onItemsChanged: @MainActor () -> Void = {}
    private var isOpen = false
    private var generation = 0
    /// The read in flight, readable so a test can wait for it.
    private(set) var loadTask: Task<Void, Never>?

    var items: [NSMenuItem] { recentItems.isEmpty ? [] : [parent] }

    init(
        store: TranscriptStore?, now: @escaping @MainActor () -> Date = { Date() },
        onError: @escaping @MainActor (String?) -> Void = { _ in },
        copy: @escaping @MainActor (String) -> Void = { SystemClipboard().write($0) }
    ) {
        self.store = store
        self.now = now
        self.onError = onError
        self.copy = copy
        super.init()
        statsItem.isEnabled = false
        refresh()
    }

    var refreshesAfterTake: Bool { true }

    /// Reads nothing. History is read when the menu opens, so a closed menu costs no queries.
    func refresh() {
        if store == nil { onError("Recent takes are unavailable.") }
    }

    /// A take finished. A closed menu just waits for its next open; one that is open reads again.
    func takeFinished() {
        if isOpen { load() }
    }

    func prepareForMenuOpen() {
        isOpen = true
        load()
    }

    func menuDidClose() {
        isOpen = false
        // A read still in flight is dropped: nothing is showing it, and the next open reads again.
        generation += 1
        loadTask?.cancel()
        loadTask = nil
    }

    /// Reads off the main actor and applies the newest read when it comes back. An older read that finishes late is dropped.
    private func load() {
        guard let store else { return }
        generation += 1
        let current = generation
        let read = fetch
        let instant = now()
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            let outcome: Result<Snapshot, Error>
            do { outcome = .success(try await OffPool.run { try read(store, instant) }) } catch { outcome = .failure(error) }
            guard let self, self.generation == current, !Task.isCancelled else { return }
            self.apply(outcome)
        }
    }

    private func apply(_ outcome: Result<Snapshot, Error>) {
        let wasVisible = !recentItems.isEmpty
        switch outcome {
        case .success(let snapshot):
            statsItem.title = Self.statsLine(snapshot.stats)
            recentItems = snapshot.records.compactMap { record in
                guard let text = record.finalText else { return nil }
                let item = NSMenuItem(title: Self.shortened(text), action: #selector(copyRecent(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = text
                item.toolTip = text
                return item
            }
            onError(nil)
        case .failure(let error):
            recentItems = []
            onError(error.localizedDescription)
        }
        parent.submenu?.removeAllItems()
        let submenu = NSMenu(title: "Recent Takes")
        submenu.addItem(statsItem)
        recentItems.forEach(submenu.addItem)
        parent.submenu = submenu
        if wasVisible != !recentItems.isEmpty { onItemsChanged() }
    }

    @objc private func copyRecent(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        copy(text)
    }

    static func statsLine(_ stats: StatsSummary?) -> String {
        guard let stats, stats.wordsToday > 0 || stats.recentWPM > 0 || stats.currentStreakDays > 0 else {
            return "No dictations yet"
        }
        var parts = ["\(stats.wordsToday) \(stats.wordsToday == 1 ? "word" : "words") today"]
        if stats.recentWPM >= 0.5 { parts.append("\(Int(stats.recentWPM.rounded())) WPM") }
        if stats.currentStreakDays > 0 {
            parts.append("\(stats.currentStreakDays) day streak")
        }
        return parts.joined(separator: " \u{00B7} ")
    }

    /// One line of at most `limit` characters: whitespace runs collapse, and a longer text keeps the words that fit,
    /// cut at a word boundary with no ellipsis (the full text is the item's tooltip). A first word longer than
    /// `limit` is cut at the limit, since it has no boundary to cut at.
    static func shortened(_ text: String, limit: Int = titleLimit) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard flat.count > limit else { return flat }
        let head = flat.prefix(limit)
        let atBoundary = flat[head.endIndex].isWhitespace
        guard !atBoundary, let space = head.lastIndex(of: " ") else {
            return String(head).trimmingCharacters(in: .whitespaces)
        }
        return String(head[..<space])
    }
}
