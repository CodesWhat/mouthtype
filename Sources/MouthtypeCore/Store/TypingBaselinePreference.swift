import Foundation

/// The saved typing speed used by time-saved estimates.
public enum TypingBaselinePreference {
    public static let key = "typingBaselineWPM"
    public static let validWPM: ClosedRange<Double> = 1...400

    public static func current(_ defaults: UserDefaults = .standard) -> Double {
        saved(defaults) ?? StatsEngine.defaultTypingWPM
    }

    public static func saved(_ defaults: UserDefaults = .standard) -> Double? {
        let stored = defaults.double(forKey: key)
        return validWPM.contains(stored) ? stored : nil
    }
}
