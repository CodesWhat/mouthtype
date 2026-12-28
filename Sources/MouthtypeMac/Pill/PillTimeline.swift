import Foundation

/// The small clocked pieces of the pill, pure so they can be tested without a view.
enum PillTimeline {
    /// `M:SS`, then `MM:SS` from ten minutes, held at 59:59: the longest take is an hour.
    static func timerText(seconds: Int) -> String {
        let s = min(max(0, seconds), 59 * 60 + 59)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// The REC lamp: steady while a hold recording runs, about 1 Hz while locked hands-free.
    static func ledOn(elapsed: TimeInterval, locked: Bool) -> Bool {
        guard locked else { return true }
        return Int(max(0, elapsed) * 2) % 2 == 0
    }
}

/// How a message sits in the VFD window: centred when it fits, otherwise shown from its start, held, scrolled once
/// until its end is flush with the window edge, and held again. Offsets are whole pixels.
enum Marquee {
    enum Layout: Equatable {
        case centered(offset: Int)
        case scrolling(distance: Int)
    }

    static let hold: TimeInterval = 0.6
    /// Under Reduce Motion the text doesn't travel: it steps through in pages, each moving on by this share of the window
    /// and held this long.
    static let pageShare = 0.8
    static let pageHold: TimeInterval = 1.2
    /// Points a second, unless the skin's face is wide enough to ask for more (`PillSkinView.messageScrollSpeed`).
    static let pixelsPerSecond: Double = 30

    static func layout(textWidth: Int, windowWidth: Int) -> Layout {
        textWidth <= windowWidth ? .centered(offset: (windowWidth - textWidth) / 2) : .scrolling(distance: textWidth - windowWidth)
    }

    /// How far each Reduce Motion page moves on in a window `window` points long.
    private static func pageStep(window: Int) -> Int { max(1, Int(Double(window) * pageShare)) }

    /// `window` is the length of the window along the way the text moves.
    static func duration(distance: Int, window: Int, speed: Double = pixelsPerSecond, reduceMotion: Bool = false) -> TimeInterval {
        guard reduceMotion else { return hold + Double(distance) / speed + hold }
        let step = pageStep(window: window)
        // The first page, then as many steps as it takes to reach the end.
        return Double(1 + (distance + step - 1) / step) * pageHold
    }

    /// Offset of the text at `time`, 0 at the start down to `-distance` at the end.
    static func offset(distance: Int, window: Int, at time: TimeInterval, speed: Double = pixelsPerSecond, reduceMotion: Bool = false) -> Int {
        if reduceMotion { return -min(distance, Int(max(0, time) / pageHold) * pageStep(window: window)) }
        let travelled = Int(max(0, time - hold) * speed)
        return -min(distance, travelled)
    }
}
