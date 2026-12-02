import Foundation

/// "Pause History". Off by default. While it is on, a take is still dictated and counted in Stats, but its row keeps no
/// text and no audio. It stays on until it is turned off, across launches.
enum HistoryPauseSetting {
    static let key = "pauseHistory"

    static func isPaused(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: key)
    }

    static func set(_ paused: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(paused, forKey: key)
    }
}
