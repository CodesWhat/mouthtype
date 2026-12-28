import CoreGraphics
import Foundation

/// The delivery card's measurements and the maths behind them, with no views in it. Coordinates have their origin at
/// the card's top left. The face is 224 pt wide at the Small pill size, 336 at Standard and 448 at Large, each with its
/// own whole-point values; the title, detail, transcript and buttons share one left edge; the transcript grows to five
/// lines and then scrolls inside.
enum CardLayout {
    /// The Small face's width, which the Hi-Fi card draws its art to.
    static let width: CGFloat = 224
    static let maxTranscriptLines = 5
    /// Room around the face for the shadow, at Small.
    static let shadowMargin: CGFloat = 16
    /// The gap between the card's bottom and the pill's top, at Small.
    static let pillGap: CGFloat = 8

    struct Metrics: Equatable, Sendable {
        var width: CGFloat = 224
        /// Padding at the top and both sides, and under the buttons.
        var padding: CGFloat = 13
        /// Under the buttons of a card folded into the pill, whose readout row follows.
        var mergedBottom: CGFloat = 9
        var radius: CGFloat = 15
        var dismiss: CGFloat = 24
        /// The dismiss control's distance in from the right edge, closer than the text so its ring lines up.
        var dismissInset: CGFloat = 8
        var crossHalf: CGFloat = 3.4
        var crossWidth: CGFloat = 1.4
        var titleSize: CGFloat = 13
        var textSize: CGFloat = 12
        var buttonSize: CGFloat = 11
        var line: CGFloat = 17
        var row: CGFloat = 18
        var textTop: CGFloat = 4
        var buttonTop: CGFloat = 11
        var buttonHeight: CGFloat = 24
        var minButtonWidth: CGFloat = 60
        var buttonPadding: CGFloat = 12
        var buttonGap: CGFloat = 6
        var markSize: CGFloat = 12
        var markRoom: CGFloat = 18
        var ringWidth: CGFloat = 2
        /// The drop shadow's multiple.
        var shadow: CGFloat = 1

        init(_ scale: PillScale) {
            switch scale {
            case .small: break
            case .standard:
                (width, padding, mergedBottom, radius, dismiss, dismissInset) = (336, 20, 14, 22, 30, 14)
                (crossHalf, crossWidth, titleSize, textSize, buttonSize) = (5, 2, 16, 15, 14)
                (line, row, textTop, buttonTop, buttonHeight) = (22, 22, 6, 16, 34)
                (minButtonWidth, buttonPadding, buttonGap, markSize, markRoom, ringWidth, shadow) = (84, 18, 8, 16, 26, 2.5, 1.35)
            case .large:
                (width, padding, mergedBottom, radius, dismiss, dismissInset) = (448, 27, 19, 29, 40, 19)
                (crossHalf, crossWidth, titleSize, textSize, buttonSize) = (6.7, 2.7, 21, 20, 19)
                (line, row, textTop, buttonTop, buttonHeight) = (29, 29, 8, 21, 45)
                (minButtonWidth, buttonPadding, buttonGap, markSize, markRoom, ringWidth, shadow) = (112, 24, 11, 21, 35, 3.3, 1.6)
            }
        }

        var contentWidth: CGFloat { width - 2 * padding }
        /// How far the countdown ring reaches past the dismiss control.
        var ringOutset: CGFloat { (2 + ringWidth / 2).rounded(.up) }
        var buttonRadius: CGFloat { 10 * buttonHeight / 26 }

        /// The title's room beside the dismiss control, and beside the warning sign after it on a failure.
        func titleWidth(isError: Bool) -> CGFloat {
            contentWidth - dismiss - 8 - (isError ? markRoom : 0)
        }

        func buttonWidth(label: CGFloat) -> CGFloat {
            max(minButtonWidth, ceil(label) + 2 * buttonPadding)
        }
    }

    struct Input {
        /// Height of the title laid out at `titleWidth`, and of the detail under it at `contentWidth`, nil without one.
        var titleTextHeight: CGFloat
        var detailTextHeight: CGFloat? = nil
        /// Height of the whole transcript laid out at `contentWidth`, nil when the card has none.
        var transcriptTextHeight: CGFloat?
        var transcriptLineHeight: CGFloat
        /// Intrinsic label width of each button, in order.
        var buttonLabelWidths: [CGFloat]
        var isError: Bool = false
        var hasCountdown: Bool
        /// Folded into a pill, over its readout row.
        var merged: Bool = false
        /// The tallest the whole face may be, for a card folded into a pill on a short screen. The transcript gives up
        /// lines (and scrolls) to fit, down to one; nil is no limit.
        var maxHeight: CGFloat?
    }

    struct Frames: Equatable {
        var size: CGSize
        var header: CGRect
        var detail: CGRect?
        var dismiss: CGRect
        var transcript: CGRect?
        /// The transcript is taller than five lines, so it scrolls inside its frame.
        var transcriptScrolls: Bool
        var buttons: [CGRect]
        /// The countdown ring around the dismiss control.
        var ring: CGRect?
    }

    /// The card at a pill size, every frame on `backing`'s pixel grid. `input` is measured at that size already.
    static func make(_ input: Input, scale: PillScale = .small, backing: CGFloat = 2) -> Frames {
        let m = Metrics(scale)
        let left = m.padding
        var y = m.padding

        let headerHeight = max(m.row, ceil(input.titleTextHeight))
        let header = CGRect(
            x: left, y: y + (headerHeight - ceil(input.titleTextHeight)) / 2,
            width: m.titleWidth(isError: input.isError), height: ceil(input.titleTextHeight))
        // Centred on the first line, so the taller control reaches into the padding, not the content.
        let dismiss = CGRect(
            x: m.width - m.dismissInset - m.dismiss, y: y + m.row / 2 + 1 - m.dismiss / 2, width: m.dismiss, height: m.dismiss)
        y += headerHeight

        var detail: CGRect?
        if let height = input.detailTextHeight {
            y += m.textTop
            detail = CGRect(x: left, y: y, width: m.contentWidth, height: ceil(height))
            y += ceil(height)
        }

        let bottom = input.merged ? m.mergedBottom : m.padding
        var transcript: CGRect?
        var scrolls = false
        if let textHeight = input.transcriptTextHeight {
            var cap = CGFloat(maxTranscriptLines) * input.transcriptLineHeight
            if let maxHeight = input.maxHeight {
                let below = (input.buttonLabelWidths.isEmpty ? 0 : m.buttonTop + m.buttonHeight) + bottom
                let room = maxHeight - (y + m.textTop) - below
                cap = min(cap, max(input.transcriptLineHeight, floor(room)))
            }
            scrolls = textHeight > cap + 0.5
            y += m.textTop
            transcript = CGRect(x: left, y: y, width: m.contentWidth, height: ceil(scrolls ? cap : textHeight))
            y += transcript?.height ?? 0
        }
        if !input.buttonLabelWidths.isEmpty { y += m.buttonTop }

        var buttons: [CGRect] = []
        var x = left
        for label in input.buttonLabelWidths {
            let w = m.buttonWidth(label: label)
            buttons.append(CGRect(x: x, y: y, width: w, height: m.buttonHeight))
            x += w + m.buttonGap
        }
        if !buttons.isEmpty { y += m.buttonHeight }

        y += bottom
        func on(_ rect: CGRect) -> CGRect { ClassicPillLayout.aligned(rect, scale: backing) }
        return Frames(
            size: CGSize(width: m.width, height: (y * backing).rounded(.up) / backing), header: on(header), detail: detail.map(on),
            dismiss: on(dismiss), transcript: transcript.map(on), transcriptScrolls: scrolls, buttons: buttons.map(on),
            ring: input.hasCountdown ? on(dismiss.insetBy(dx: -m.ringOutset, dy: -m.ringOutset)) : nil
        )
    }
    /// The seconds shown on the Undo button: whole seconds left, rounded up, never below 0.
    static func countdownLabel(remaining: TimeInterval) -> String {
        "\(max(0, Int(ceil(max(0, remaining)))))s"
    }

    /// How much of the countdown is left, 1 at the start down to 0.
    static func countdownFraction(remaining: TimeInterval, total: TimeInterval) -> CGFloat {
        guard total > 0 else { return 0 }
        return CGFloat(min(1, max(0, remaining / total)))
    }

    /// Which side of the pill the card's face sits on: above a bottom pill, below a top one.
    enum Edge: Equatable, Sendable { case above, below }

    /// Where the card's panel sits: centred over `pillMidX`, its face `pillGap` above `pillTop` (or, for `.below`, under
    /// `pillBottom`), nudged to stay on `visible`. The panel carries `shadowMargin` around the face.
    static func panelFrame(
        face: CGSize, pillMidX: CGFloat, pillTop: CGFloat, visible: CGRect, scale k: CGFloat = 1, edge: Edge = .above,
        pillBottom: CGFloat = 0
    ) -> CGRect {
        let shadowMargin = Self.shadowMargin * k, pillGap = Self.pillGap * k
        let size = CGSize(width: face.width + 2 * shadowMargin, height: face.height + 2 * shadowMargin)
        var x = pillMidX - size.width / 2
        x = min(max(x, visible.minX), max(visible.minX, visible.maxX - size.width))
        var y: CGFloat
        switch edge {
        case .above:
            y = pillTop + pillGap - shadowMargin
            y = min(y, visible.maxY - size.height)
        case .below:
            y = pillBottom - pillGap - size.height + shadowMargin
            y = max(y, visible.minY)
        }
        return CGRect(x: x.rounded(.down), y: y.rounded(.down), width: size.width, height: size.height)
    }
}
