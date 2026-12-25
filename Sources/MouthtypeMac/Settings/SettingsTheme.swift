import AppKit
import SwiftUI

/// Colours and type for the Settings window. The lime accent replaces the system blue for tint, switches and selection.
enum SettingsTheme {
    /// Tint for switches, buttons, pickers and selection: the accent-mark green in light (#4A6A12, 3:1 or better on white), lime in dark.
    static let controlNS = DesignPalette.NS.accentMark
    static let control = Color(nsColor: controlNS)

    /// The content size the window opens at, and the smallest it resizes to. Both shrink to a screen that is smaller.
    static let windowSize = NSSize(width: 1350, height: 850)
    static let minimumSize = NSSize(width: 900, height: 620)
    static let sidebarWidth: CGFloat = 216
    /// The tinted strip above the sidebar and page: traffic lights, sidebar toggle, window drag.
    static let headerHeight: CGFloat = 48
    /// The page panel's gap from the window edges, and its corner radius.
    static let panelInset: CGFloat = 8
    static let panelRadius: CGFloat = 12
}

/// Every point size the Settings window uses. Nothing may go below `minimum`.
enum SettingsFont {
    static let minimum: CGFloat = 10
    static let sansName = FontRegistry.sansNames[0]
    static let serifName = FontRegistry.serifName
    static let monoName = FontRegistry.monoName

    static let wordmark: CGFloat = 28
    static let title: CGFloat = 22
    static let headerDescription: CGFloat = 12.5
    static let body: CGFloat = 13
    static let detail: CGFloat = 11.5
    static let eyebrow: CGFloat = 10
    static let footer: CGFloat = 10

    static let all: [CGFloat] = [wordmark, title, headerDescription, body, detail, eyebrow, footer]
}
