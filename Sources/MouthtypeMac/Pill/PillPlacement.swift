import CoreGraphics

enum PillPlacement {
    struct Screen: Equatable {
        var frame: CGRect
        var visibleFrame: CGRect
        /// How much of the top the camera housing takes, 0 on a screen without one.
        var safeAreaTop: CGFloat = 0
        /// The widths of the two strips either side of the housing, nil when the screen reports none.
        var auxLeftWidth: CGFloat?
        var auxRightWidth: CGFloat?
        /// The display's identity (its CGDirectDisplayID), nil when unknown. A pill that is up stays on the display it began on.
        var id: UInt32?
        /// Device pixels per point.
        var backing: CGFloat = 2
    }

    /// Distance from the bottom of the visible frame (above the Dock) to the bottom of the pill.
    static let bottomInset: CGFloat = 12
    /// Distance from the top of the visible frame (below the menu bar) to the top of the pill.
    static let topInset: CGFloat = 12

    /// The screen with identity `preferring` if it is still there, else the one containing `pointer`, else the first. Nil
    /// when there are no screens.
    static func screen(pointer: CGPoint, screens: [Screen], preferring id: UInt32? = nil) -> Screen? {
        if let id, let kept = screens.first(where: { $0.id == id }) { return kept }
        return screens.first(where: { $0.frame.contains(pointer) }) ?? screens.first
    }

    /// Origin for a panel of `panelSize` whose pill sits `pillPadding` in from the panel's bottom edge (bottom) or top
    /// edge (top): bottom or top centre of the screen containing `pointer`, else the first screen. The top sits under
    /// the menu bar and the notch band, because it measures from the visible frame. Nil when there are no screens.
    static func origin(
        pointer: CGPoint, screens: [Screen], panelSize: CGSize, pillPadding: CGFloat, position: PillPosition = .bottom,
        preferring id: UInt32? = nil
    ) -> CGPoint? {
        guard let screen = screen(pointer: pointer, screens: screens, preferring: id) else { return nil }
        let visible = screen.visibleFrame
        let y =
            switch position {
            case .bottom: visible.minY + bottomInset - pillPadding
            case .top: visible.maxY - topInset - panelSize.height + pillPadding
            }
        return CGPoint(x: visible.midX - panelSize.width / 2, y: y)
    }

    /// Origin for the notch pill's panel, whose top edge is the pill's: centred on the notch and flush with the top of the
    /// screen the pointer is on (or `id`, if it is still there), else the first. A screen without a notch has the tab hang from the bottom of the menu bar
    /// instead, so it never covers a menu. The notch measured for that screen comes back with it. Nil when there are no
    /// screens.
    static func notchOrigin(
        pointer: CGPoint, screens: [Screen], panelSize: CGSize, statusBarThickness: CGFloat = NotchGeometry.fallbackHeight,
        preferring id: UInt32? = nil
    ) -> (origin: CGPoint, notch: NotchGeometry.Notch)? {
        guard let screen = screen(pointer: pointer, screens: screens, preferring: id) else { return nil }
        let notch = NotchGeometry.measure(screen, statusBarThickness: statusBarThickness)
        let top = notch.hasNotch ? screen.frame.maxY : screen.visibleFrame.maxY
        // Centred on the display, not the visible frame, which a Dock on either side shifts.
        let midX = screen.frame.midX
        return (CGPoint(x: midX - panelSize.width / 2, y: top - panelSize.height), notch)
    }
}
