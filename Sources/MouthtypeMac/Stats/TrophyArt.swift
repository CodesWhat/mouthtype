import CoreGraphics
import Foundation
import MouthtypeCore

/// A trophy's icon on nothing. Bronze, silver and gold are one metal grid in that palette, the last level is the icon's own
/// colors, locked is grey and a hidden one is the grey "?". The thin grey rim is drawn in dark mode only.
enum TrophyArt {
    static let width = TrophyIcons.size
    static let height = TrophyIcons.size

    enum Face: Equatable {
        case earned(AchievementTier)
        case locked
        case hidden
    }

    /// A tile's art at one pixel per art pixel. `spriteID` is the achievement's id.
    static func canvas(spriteID: String, face: Face, dark: Bool) -> PixelCanvas {
        var canvas = PixelCanvas(width: width, height: height)
        guard let icon = AchievementSprites.icon(for: face == .hidden ? AchievementSprites.hiddenID : spriteID) else { return canvas }
        let rows: [String]
        let palette: [Character: UInt32]
        switch face {
        case .earned(let tier):
            // One-step trophies have no metal grid and are only ever full.
            if tier != .full, let metal = icon.metal, let colors = TrophyIcons.tiers[tier.rawValue] {
                (rows, palette) = (metal, colors)
            } else {
                (rows, palette) = (icon.full, icon.palette)
            }
        case .locked, .hidden:
            (rows, palette) = (icon.locked, TrophyIcons.locked[dark ? "dark" : "light"] ?? [:])
        }
        canvas.draw(rows) { character in
            if character == "z" { return dark ? PixelColor(hex: TrophyIcons.rim) : nil }
            return palette[character].map { PixelColor(hex: $0) }
        }
        return canvas
    }
}
