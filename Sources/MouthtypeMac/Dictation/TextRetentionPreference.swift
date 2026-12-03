import Foundation
import MouthtypeCore

/// "Keep text for". Forever until the user picks a limit, so an upgrade deletes nothing.
enum TextRetentionPreference {
    static let key = "textRetentionAge"

    static func load(_ defaults: UserDefaults = .standard) -> TextRetentionAge {
        (defaults.object(forKey: key) as? String).flatMap(TextRetentionAge.init(rawValue:)) ?? .forever
    }

    static func set(_ value: TextRetentionAge, in defaults: UserDefaults = .standard) {
        defaults.set(value.rawValue, forKey: key)
    }

    /// Drops the text of takes past `age`, which touches the store, so it runs off the main thread. Returns the cutoff when
    /// any take lost its text, so a cached Paste Last or Copy Last transcript can be checked against it. The one place the
    /// startup and the periodic sweep both prune text, so a launch prunes once.
    static func prune(_ store: TranscriptStore, age: TextRetentionAge, now: Date) throws -> Date? {
        guard let cutoff = age.cutoff(at: now) else { return nil }
        return try store.pruneText(olderThan: cutoff) > 0 ? cutoff : nil
    }
}
