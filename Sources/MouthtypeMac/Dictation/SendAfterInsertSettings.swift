import Foundation
import MouthtypeCore

/// The apps where a finished dictation is followed by a Return, kept in UserDefaults by bundle ID. Empty by default,
/// so nothing is ever sent until the user opts an app in.
struct SendAfterInsertSettings {
    enum Key {
        static let bundleIDs = "sendAfterInsertBundleIDs"
        static let spokenSendEnabled = "spokenSendEnabled"
        static let spokenSendPhrases = "spokenSendPhrases"
    }

    /// What a take can end with to be sent, until the user changes the list.
    static let defaultSpokenSendPhrases = ["send it", "send message"]

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var bundleIDs: Set<String> {
        Set(defaults.stringArray(forKey: Key.bundleIDs) ?? [])
    }

    /// "Say a phrase at the end to send". Off by default.
    var spokenSendEnabled: Bool {
        get { defaults.bool(forKey: Key.spokenSendEnabled) }
        nonmutating set { defaults.set(newValue, forKey: Key.spokenSendEnabled) }
    }

    var spokenSendPhrases: [String] {
        get { defaults.stringArray(forKey: Key.spokenSendPhrases) ?? Self.defaultSpokenSendPhrases }
        nonmutating set { defaults.set(newValue, forKey: Key.spokenSendPhrases) }
    }

    /// The matcher a take is checked with, or nil while the setting is off.
    var spokenSend: SpokenSend? {
        spokenSendEnabled ? SpokenSend(phrases: spokenSendPhrases) : nil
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
