import MouthtypeCore

/// Which art in `TrophyIcons` each achievement draws: one icon per trophy, the same at every level.
enum AchievementSprites {
    /// The face of a hidden trophy that is not earned yet.
    static let hiddenID = "?"

    static let iconKeys = [
        "words": "words", "takes": "takes", "longest": "monologue", "streak": "streak", "wpm": "speed", "saved": "saved",
        "voice": "edits", "transforms": "transforms", "snippets": "snippets", "spellings": "spellings", "apps": "apps",
        "hands": "handsfree", "first_words": "first", "triple_speed": "triple", "honest_baseline": "baseline", "night_owl": "owl",
        "filibuster": "filibuster", "welcome_back": "welcome", hiddenID: "unknown",
    ]

    static func icon(for id: String) -> TrophyIcons.Icon? {
        let trophy = AchievementCatalog.definition(id: id)?.trophy ?? id
        return iconKeys[trophy].flatMap { TrophyIcons.icons[$0] }
    }
}
