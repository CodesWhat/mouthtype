import CoreGraphics

enum PillPlacement {
    struct Screen: Equatable {
        var frame: CGRect
        var visibleFrame: CGRect
    }

    /// Distance from the bottom of the visible frame (above the Dock) to the bottom of the pill.
    static let bottomInset: CGFloat = 12
    /// Distance from the top of the visible frame (below the menu bar) to the top of the pill.
    static let topInset: CGFloat = 12

    /// The screen containing `pointer`, else the first. Nil when there are no screens.
    static func screen(pointer: CGPoint, screens: [Screen]) -> Screen? {
        screens.first(where: { $0.frame.contains(pointer) }) ?? screens.first
    }

    /// Origin for a panel of `panelSize` whose pill sits `pillPadding` in from the panel's bottom edge (bottom) or top
    /// edge (top): bottom or top centre of the screen containing `pointer`, else the first screen. The top sits under
    /// the menu bar and the notch band, because it measures from the visible frame. Nil when there are no screens.
    static func origin(
        pointer: CGPoint, screens: [Screen], panelSize: CGSize, pillPadding: CGFloat, position: PillPosition = .bottom
    ) -> CGPoint? {
        guard let screen = screen(pointer: pointer, screens: screens) else { return nil }
        let visible = screen.visibleFrame
        let y =
            switch position {
            case .bottom: visible.minY + bottomInset - pillPadding
            case .top: visible.maxY - topInset - panelSize.height + pillPadding
            }
        return CGPoint(x: visible.midX - panelSize.width / 2, y: y)
    }
}
