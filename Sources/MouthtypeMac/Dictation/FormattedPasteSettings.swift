import Foundation

/// The apps where Markdown in a dictation is pasted as formatted text, kept in UserDefaults by bundle ID. Empty by default,
/// so every app gets plain text until the user opts one in.
struct FormattedPasteSettings {
    enum Key {
        static let bundleIDs = "formattedPasteBundleIDs"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var bundleIDs: Set<String> {
        Set(defaults.stringArray(forKey: Key.bundleIDs) ?? [])
    }

    func isEnabled(bundleID: String) -> Bool {
        !bundleID.isEmpty && bundleIDs.contains(bundleID)
    }

    func add(_ bundleID: String) {
        guard !bundleID.isEmpty else { return }
        store(bundleIDs.union([bundleID]))
    }

    func remove(_ bundleID: String) {
        store(bundleIDs.subtracting([bundleID]))
    }

    private func store(_ ids: Set<String>) {
        defaults.set(ids.sorted(), forKey: Key.bundleIDs)
    }
}
