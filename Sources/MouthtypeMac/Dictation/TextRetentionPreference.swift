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
}
