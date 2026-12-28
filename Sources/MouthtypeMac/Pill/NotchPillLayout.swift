import CoreGraphics
import Foundation

/// What a screen's notch measures. Pure: it reads the numbers `PillPlacement.Screen` carries, so it runs the same on a
/// notch Mac, a notchless one and an external display, and the tests don't need hardware.
enum NotchGeometry {
    struct Notch: Equatable, Sendable {
        /// True for the camera housing, false for the virtual one a notchless screen gets.
        var hasNotch: Bool
        var width: CGFloat
        /// The menu bar band the notch occupies. The pill hangs `NotchPillLayout.drop` below it.
        var height: CGFloat
    }

    /// Hairline cover on each side of a measured notch, so the pill never shows a gap against the bezel.
    static let tuck: CGFloat = 2
    /// The notch width when a notch screen doesn't report its two top areas.
    static let fallbackWidth: CGFloat = 180
    /// The core a notchless screen gets in the notch's place, so the wings and their content share one code path.
    static let virtualWidth: CGFloat = 40
    static let fallbackHeight: CGFloat = 24

    /// What a notchless screen with a standard menu bar measures. Used where no screen is known.
    static let virtual = Notch(hasNotch: false, width: virtualWidth, height: fallbackHeight)

    /// The menu bar's height: what the visible frame gives up at the top, else the system status bar's thickness.
    static func menuBarHeight(_ screen: PillPlacement.Screen, statusBarThickness: CGFloat = fallbackHeight) -> CGFloat {
        let band = screen.frame.maxY - screen.visibleFrame.maxY
        if band > 0 { return band }
        return statusBarThickness > 0 ? statusBarThickness : fallbackHeight
    }

    /// A screen has a notch when its safe area takes room off the top. The width is what its two top areas leave of the
    /// full width (their coordinates don't matter, only their widths), plus the tuck either side.
    static func measure(_ screen: PillPlacement.Screen, statusBarThickness: CGFloat = fallbackHeight) -> Notch {
        guard screen.safeAreaTop > 0 else {
            return Notch(hasNotch: false, width: virtualWidth, height: menuBarHeight(screen, statusBarThickness: statusBarThickness))
        }
        var core = fallbackWidth
        if let left = screen.auxLeftWidth, let right = screen.auxRightWidth, left >= 0, right >= 0 {
            let between = screen.frame.width - left - right
            if between > 0 { core = between }
        }
        return Notch(hasNotch: true, width: core + 2 * tuck, height: screen.safeAreaTop)
    }
}

/// The notch pill's measurements and the maths behind them, with no layers in it. The pill is a black tab hanging from
/// the top edge of its panel: the notch's own width and height in the middle, a wing on each side, and a lip a few
/// points under the menu bar band. Widths snap to an even number of device pixels so the centred body has both edges on
/// the grid.
enum NotchPillLayout {
    typealias Notch = NotchGeometry.Notch

    /// How far the body hangs under the notch's band.
    static let drop: CGFloat = 6
    static let holdWing: CGFloat = 88
    /// Room for the cancel and stop discs beside the lamp and the meter.
    static let lockedWing: CGFloat = 124
    static let topRadius: CGFloat = 8
    static let bottomRadius: CGFloat = 16
    /// Where wing content starts, in from the wing's outer edge, clear of the bottom corner.
    static let wingInset: CGFloat = 14
    static let controlDiameter: CGFloat = 20
    static let controlInset: CGFloat = 10
    static let lampDiameter: CGFloat = 8
    static let lampGap: CGFloat = 6
    static let timerWidth: CGFloat = 46
    static let timerHeight: CGFloat = 18
    static let barWidth: CGFloat = 3
    static let barPitch: CGFloat = 5
    static let maxBarHeight: CGFloat = 18
    /// Wide enough for the widest body: the largest notch seen plus the locked wings, and a message at its cap.
    static let panelSize = CGSize(width: 560, height: 200)

    static let headlineSize: CGFloat = 15
    static let detailSize: CGFloat = 13
    /// An error's warning sign, and the width it takes beside the headline.
    static let markSize: CGFloat = 14
    static let markRoom: CGFloat = 24
    /// A one-line message's height under the notch row.
    static let messageLineRoom: CGFloat = 30
    static let dotRadius: CGFloat = 3.5
    static let dotSpacing: CGFloat = 12
    /// "Paused" sits this far left of the right wing's middle once the stop disc takes the end of it.
    static let pausedShift: CGFloat = 8

    /// The message metrics: Small's, with the notch's own one-line height.
    static var messageMetrics: ClassicPillLayout.Metrics {
        var m = ClassicPillLayout.Metrics.small
        m.height = messageLineRoom
        m.messagePadding = 16
        return m
    }

    enum Mode: Equatable {
        case hold, locked, processing
        case message(width: CGFloat, height: CGFloat)
    }

    static func wing(_ mode: Mode) -> CGFloat {
        mode == .locked ? lockedWing : holdWing
    }

    /// The tab's height with nothing under the notch row.
    static func restingHeight(_ notch: Notch) -> CGFloat { notch.height + drop }

    /// What a message's text may take under the notch row, so the tab never outgrows its panel.
    static func messageRoom(_ notch: Notch) -> CGFloat { PillGeometry.maxPillSize.height - restingHeight(notch) }

    static func bodySize(_ mode: Mode, notch: Notch, scale: CGFloat) -> CGSize {
        let rest = restingHeight(notch)
        switch mode {
        case .message(let width, let height):
            let base = notch.width + 2 * holdWing
            return CGSize(
                width: ClassicPillLayout.evenCeil(max(base, width), scale: scale),
                height: ClassicPillLayout.snap(rest + height, scale: scale)
            )
        case .hold, .locked, .processing:
            return CGSize(
                width: ClassicPillLayout.evenCeil(notch.width + 2 * wing(mode), scale: scale),
                height: ClassicPillLayout.snap(rest, scale: scale)
            )
        }
    }

    /// The tab inside a view of `bounds`: centred across, flush with the top edge, so a taller one grows downward.
    static func bodyRect(_ mode: Mode, notch: Notch, bounds: CGSize, scale: CGFloat) -> CGRect {
        let size = bodySize(mode, notch: notch, scale: scale)
        return CGRect(
            x: ClassicPillLayout.snap((bounds.width - size.width) / 2, scale: scale), y: bounds.height - size.height,
            width: size.width, height: size.height
        )
    }

    /// The notch itself: where the tab starts from and goes back to, so it grows out of the hardware.
    static func collapsedRect(notch: Notch, bounds: CGSize, scale: CGFloat) -> CGRect {
        let width = ClassicPillLayout.evenCeil(notch.width, scale: scale)
        let height = ClassicPillLayout.snap(notch.height, scale: scale)
        return CGRect(
            x: ClassicPillLayout.snap((bounds.width - width) / 2, scale: scale), y: bounds.height - height, width: width, height: height
        )
    }

    /// The two wings beside the notch, in the menu bar band only: the lip under it holds nothing.
    static func wingRects(body: CGRect, notch: Notch, scale: CGFloat) -> (left: CGRect, right: CGRect) {
        let width = ClassicPillLayout.evenCeil(notch.width, scale: scale)
        let notchMinX = ClassicPillLayout.snap(body.midX - width / 2, scale: scale)
        let notchMaxX = notchMinX + width
        let band = ClassicPillLayout.snap(notch.height, scale: scale)
        let y = body.maxY - band
        return (
            CGRect(x: body.minX, y: y, width: notchMinX - body.minX, height: band),
            CGRect(x: notchMaxX, y: y, width: body.maxX - notchMaxX, height: band)
        )
    }

    /// The cancel disc at the left end of the left wing and the stop disc at the right end of the right one.
    static func controlFrames(wings: (left: CGRect, right: CGRect)) -> [PillControl: CGRect] {
        let d = controlDiameter
        return [
            .cancel: CGRect(x: wings.left.minX + controlInset, y: wings.left.midY - d / 2, width: d, height: d),
            .stop: CGRect(x: wings.right.maxX - controlInset - d, y: wings.right.midY - d / 2, width: d, height: d),
        ]
    }

    /// The REC lamp and timer, left-aligned in the left wing and after the cancel disc once it is there.
    static func clusterFrame(leftWing: CGRect, locked: Bool) -> CGRect {
        let start = leftWing.minX + (locked ? controlInset + controlDiameter + lampGap + 4 : wingInset)
        let width = lampDiameter + lampGap + timerWidth
        return CGRect(x: start, y: leftWing.midY - timerHeight / 2, width: width, height: timerHeight)
    }

    /// The lamp inside the cluster, in the cluster's own coordinates.
    static func lampFrame(cluster: CGRect) -> CGRect {
        CGRect(x: 0, y: (cluster.height - lampDiameter) / 2, width: lampDiameter, height: lampDiameter)
    }

    /// The timer inside the cluster, in the cluster's own coordinates.
    static func timerFrame(cluster: CGRect) -> CGRect {
        CGRect(x: lampDiameter + lampGap, y: 0, width: timerWidth, height: cluster.height)
    }

    /// The bars' room in the right wing: all of it when held, and what the stop disc leaves when locked.
    static func barsRegion(rightWing: CGRect, locked: Bool) -> CGRect {
        guard locked else { return rightWing.insetBy(dx: wingInset, dy: 0) }
        return CGRect(x: rightWing.minX, y: rightWing.minY, width: rightWing.width - controlInset - controlDiameter - 16, height: rightWing.height)
    }

    /// Width of the bars alone, first edge to last.
    static var barsSpan: CGFloat { CGFloat(BarModel.barCount - 1) * barPitch + barWidth }

    /// A smoothed 0...1 fraction as a bar height: 0 is the resting dot, 1 the tallest bar.
    static func barHeight(fraction: Float, scale: CGFloat) -> CGFloat {
        let f = fraction.isFinite ? min(1, max(0, fraction)) : 0
        let range = barWidth...maxBarHeight
        return ClassicPillLayout.snapEven(range.lowerBound + (range.upperBound - range.lowerBound) * CGFloat(f), scale: scale)
            .clamped(to: range)
    }

    /// One frame per bar, centred on `region`.
    static func barFrames(region: CGRect, heights: [CGFloat], scale: CGFloat) -> [CGRect] {
        heights.enumerated().map { i, raw in
            let h = raw.clamped(to: barWidth...maxBarHeight)
            let centre = region.midX + (CGFloat(i) - CGFloat(heights.count - 1) / 2) * barPitch
            return CGRect(x: ClassicPillLayout.snap(centre - barWidth / 2, scale: scale), y: region.midY - h / 2, width: barWidth, height: h)
        }
    }

    /// The tab's outline: a flat top whose corners flare outward into the bezel, straight sides and rounded bottom corners.
    /// It fills `rect` exactly, so the drawn width is the layout's.
    static func bodyPath(rect: CGRect, topRadius: CGFloat = topRadius, bottomRadius: CGFloat = bottomRadius) -> CGPath {
        let top = max(0, min(topRadius, rect.height / 2, rect.width / 4))
        let bottom = max(0, min(bottomRadius, rect.height - top, (rect.width - 2 * top) / 2))
        let left = rect.minX + top, right = rect.maxX - top
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: left, y: rect.maxY - top), control: CGPoint(x: left, y: rect.maxY))
        path.addLine(to: CGPoint(x: left, y: rect.minY + bottom))
        path.addQuadCurve(to: CGPoint(x: left + bottom, y: rect.minY), control: CGPoint(x: left, y: rect.minY))
        path.addLine(to: CGPoint(x: right - bottom, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: right, y: rect.minY + bottom), control: CGPoint(x: right, y: rect.minY))
        path.addLine(to: CGPoint(x: right, y: rect.maxY - top))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.maxY), control: CGPoint(x: right, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}
