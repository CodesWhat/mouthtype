import CoreGraphics
import Foundation

/// The classic pill's measurements and the maths behind them, with no layers in it. Widths and bar sizes are
/// snapped to whole device pixels (and bar sizes to an even count of them) so the centre-anchored bars land on the
/// pixel grid at 1x and 2x and don't shimmer as they grow.
enum ClassicPillLayout {
    static let height: CGFloat = 28
    /// Side padding of 9 pt either way around the bar group.
    static let barSidePadding: CGFloat = 9
    static let barWidth: CGFloat = 3
    static let barPitch: CGFloat = 4
    static let maxBarHeight: CGFloat = 15
    static let controlDiameter: CGFloat = 18
    static let controlInset: CGFloat = 5
    static let controlGap: CGFloat = 9
    static let messagePadding: CGFloat = 14
    static let messageVerticalPadding: CGFloat = 7
    static let messageMinWidth: CGFloat = 64
    static let messageCap: CGFloat = 320
    /// Gap between the headline and the detail under it.
    static let detailGap: CGFloat = 1
    /// A taller pill keeps the corner of the 28 pt one, so the capsule becomes a rounded rectangle.
    static let cornerRadius: CGFloat = height / 2

    /// The measurements at a pill size. Each size has its own whole-point values (Standard is not exactly 1.5x
    /// Small), so bars and controls land on the pixel grid.
    struct Metrics: Equatable, Sendable {
        let factor: CGFloat
        var height = ClassicPillLayout.height
        var barSidePadding = ClassicPillLayout.barSidePadding
        var barWidth = ClassicPillLayout.barWidth
        var barPitch = ClassicPillLayout.barPitch
        var maxBarHeight = ClassicPillLayout.maxBarHeight
        var controlDiameter = ClassicPillLayout.controlDiameter
        var controlInset = ClassicPillLayout.controlInset
        var controlGap = ClassicPillLayout.controlGap
        var messagePadding = ClassicPillLayout.messagePadding
        var messageVerticalPadding = ClassicPillLayout.messageVerticalPadding
        var messageMinWidth = ClassicPillLayout.messageMinWidth
        var messageCap = ClassicPillLayout.messageCap
        var detailGap = ClassicPillLayout.detailGap
        /// The cancel cross's half length and stroke, and the stop square's side and corner.
        var crossHalf: CGFloat = 3.2
        var crossWidth: CGFloat = 1.8
        var stopSide: CGFloat = 7
        var stopRadius: CGFloat = 1.5
        var headlineSize: CGFloat = 13
        var detailSize: CGFloat = 11.5
        var pausedSize: CGFloat = 12
        /// An error's warning sign, and the width it takes from the message.
        var markSize: CGFloat = 12
        var markRoom: CGFloat = 19
        /// The three processing dots.
        var dotRadius: CGFloat = 3.3
        var dotSpacing: CGFloat = 12
        var shadow: CGFloat = 1

        init(_ scale: PillScale) {
            factor = scale.factor
            switch scale {
            case .small: break
            case .standard:
                (height, barSidePadding, barWidth, barPitch, maxBarHeight) = (42, 14, 4, 6, 22)
                (controlDiameter, controlInset, controlGap) = (28, 7, 14)
                (messagePadding, messageVerticalPadding, messageMinWidth, messageCap, detailGap) = (20, 11, 96, 480, 2)
                (crossHalf, crossWidth, stopSide, stopRadius) = (5, 2.5, 10, 2)
                (headlineSize, detailSize, pausedSize, markSize, markRoom) = (18, 14, 16, 18, 28)
                (dotRadius, dotSpacing, shadow) = (5, 18, 1.35)
            case .large:
                (height, barSidePadding, barWidth, barPitch, maxBarHeight) = (56, 19, 5, 8, 29)
                (controlDiameter, controlInset, controlGap) = (38, 9, 19)
                (messagePadding, messageVerticalPadding, messageMinWidth, messageCap, detailGap) = (27, 15, 128, 640, 2)
                (crossHalf, crossWidth, stopSide, stopRadius) = (6.5, 3.2, 14, 3)
                (headlineSize, detailSize, pausedSize, markSize, markRoom) = (24, 18, 21, 24, 37)
                (dotRadius, dotSpacing, shadow) = (6.7, 24, 1.6)
            }
        }

        static let small = Metrics(.small)
        static let standard = Metrics(.standard)
        static let large = Metrics(.large)

        var dotWidth: CGFloat { height }
        var cornerRadius: CGFloat { height / 2 }
    }

    enum Mode: Equatable {
        case hold, locked, processing
        case message(width: CGFloat, height: CGFloat)
    }

    /// Rounds to a whole number of device pixels, returned in points.
    static func snap(_ value: CGFloat, scale: CGFloat) -> CGFloat {
        (value * scale).rounded() / scale
    }

    /// Rounds to an even number of device pixels, so a size centred on the pixel grid has both edges on it.
    static func snapEven(_ value: CGFloat, scale: CGFloat) -> CGFloat {
        2 * (value * scale / 2).rounded() / scale
    }

    static func evenCeil(_ value: CGFloat, scale: CGFloat) -> CGFloat {
        2 * (value * scale / 2).rounded(.up) / scale
    }

    /// Rounds down to a whole number of device pixels. A 1.5x bar rounded to the nearest one closes up the gaps at 1x.
    static func floorToPixel(_ value: CGFloat, scale: CGFloat) -> CGFloat {
        (value * scale).rounded(.down) / scale
    }

    /// `rect` with its origin and size on whole device pixels.
    static func aligned(_ rect: CGRect, scale: CGFloat) -> CGRect {
        CGRect(
            x: snap(rect.minX, scale: scale), y: snap(rect.minY, scale: scale), width: snap(rect.width, scale: scale),
            height: snap(rect.height, scale: scale))
    }

    /// Bar width and pitch on the pixel grid.
    static func barMetrics(scale: CGFloat, metrics m: Metrics = .small) -> (width: CGFloat, pitch: CGFloat) {
        (floorToPixel(m.barWidth, scale: scale), floorToPixel(m.barPitch, scale: scale))
    }

    /// Dot height for silence and the tallest bar, both on the grid.
    static func barHeightRange(scale: CGFloat, metrics m: Metrics = .small) -> ClosedRange<CGFloat> {
        let width = barMetrics(scale: scale, metrics: m).width
        return width...max(width, floorToPixel(m.maxBarHeight, scale: scale))
    }

    /// A smoothed 0...1 fraction as a bar height. The dB mapping and its knee are already in the fraction, so this is
    /// linear: 0 is the resting dot, 1 the tallest bar.
    static func barHeight(fraction: Float, scale: CGFloat, metrics m: Metrics = .small) -> CGFloat {
        let f = fraction.isFinite ? min(1, max(0, fraction)) : 0
        let range = barHeightRange(scale: scale, metrics: m)
        return snapEven(range.lowerBound + (range.upperBound - range.lowerBound) * CGFloat(f), scale: scale)
            .clamped(to: range)
    }

    /// Width of the bars alone, first edge to last.
    static func barsSpan(scale: CGFloat, metrics: Metrics = .small) -> CGFloat {
        let m = barMetrics(scale: scale, metrics: metrics)
        return 9 * m.pitch + m.width
    }

    /// The hold capsule: the bars with the same padding either side.
    static func holdWidth(scale: CGFloat, metrics m: Metrics = .small) -> CGFloat {
        evenCeil(barsSpan(scale: scale, metrics: m) + 2 * m.barSidePadding, scale: scale)
    }

    static func lockedWidth(scale: CGFloat, metrics m: Metrics = .small) -> CGFloat {
        evenCeil(2 * (m.controlInset + m.controlDiameter + m.controlGap) + barsSpan(scale: scale, metrics: m), scale: scale)
    }

    /// One line of a laid-out message and where it sits, as the offset of its middle from the block's middle
    /// (positive is down).
    struct MessageLine: Equatable {
        var text: String
        var isDetail: Bool
        var centerOffset: CGFloat
        var height: CGFloat
    }

    struct MessageBlock: Equatable {
        var width: CGFloat
        var height: CGFloat
        var lines: [MessageLine]
        /// How far the lines run past the room the capsule has for them, 0 when they all fit. A pill with room to grow
        /// never has any; a capped one scrolls its text by this much.
        var overflow: CGFloat = 0
    }

    /// Breaks a message at its logical point: the headline on its own line or lines, the detail under it. A part wraps
    /// onto further lines only where it is wider than the cap, at a word boundary, and a single word wider than the
    /// cap breaks between characters. Nothing is cut off. `measure` gives a string's width in the part's real font. The
    /// capsule grows taller for wrapped lines up to `maxHeight`; past that it stays that tall and `overflow` says how far
    /// the text has to scroll.
    static func messageBlock(
        headline: String, detail: String?, headlineLineHeight: CGFloat, detailLineHeight: CGFloat,
        scale: CGFloat, metrics m: Metrics = .small, maxHeight: CGFloat = .greatestFiniteMagnitude,
        iconRoom: CGFloat = 0, measure: (String, _ isDetail: Bool) -> CGFloat
    ) -> MessageBlock {
        let available = m.messageCap - 2 * m.messagePadding - iconRoom
        let head = wrap(headline, width: available) { measure($0, false) }
        let tail = (detail?.isEmpty == false) ? wrap(detail ?? "", width: available) { measure($0, true) } : []
        let widest = (head.map { measure($0, false) } + tail.map { measure($0, true) }).max() ?? 0
        let width = evenCeil(min(m.messageCap, max(m.messageMinWidth, ceil(widest) + 2 * m.messagePadding + iconRoom)), scale: scale)

        let stack = head.count * Int(headlineLineHeight.rounded()) + tail.count * Int(detailLineHeight.rounded())
        let gap = tail.isEmpty ? 0 : m.detailGap
        let block = CGFloat(stack) + gap
        let wanted =
            head.count + tail.count == 1
            ? m.height
            : max(m.height, evenCeil(block + 2 * m.messageVerticalPadding, scale: scale))
        let cap =
            maxHeight.isFinite && maxHeight < .greatestFiniteMagnitude
            ? max(m.height, 2 * (maxHeight * scale / 2).rounded(.down) / scale)
            : wanted
        let height = min(wanted, cap)
        let overflow = wanted > height ? max(0, block - (height - 2 * m.messageVerticalPadding)) : 0
        var lines: [MessageLine] = []
        var y = -block / 2
        for text in head {
            lines.append(MessageLine(text: text, isDetail: false, centerOffset: y + headlineLineHeight / 2, height: headlineLineHeight))
            y += headlineLineHeight
        }
        y += gap
        for text in tail {
            lines.append(MessageLine(text: text, isDetail: true, centerOffset: y + detailLineHeight / 2, height: detailLineHeight))
            y += detailLineHeight
        }
        return MessageBlock(width: width, height: height, lines: lines, overflow: overflow)
    }

    /// Greedy word wrap to `width`; an over-wide word is split between characters.
    static func wrap(_ text: String, width: CGFloat, measure: (String) -> CGFloat) -> [String] {
        var lines: [String] = []
        var current = ""
        func flush() {
            if !current.isEmpty { lines.append(current) }
            current = ""
        }
        for word in text.split(separator: " ", omittingEmptySubsequences: true).map(String.init) {
            let joined = current.isEmpty ? word : current + " " + word
            if measure(joined) <= width {
                current = joined
                continue
            }
            flush()
            if measure(word) <= width {
                current = word
                continue
            }
            for character in word {
                let next = current + String(character)
                if measure(next) > width, !current.isEmpty {
                    flush()
                    current = String(character)
                } else {
                    current = next
                }
            }
        }
        flush()
        return lines.isEmpty ? [""] : lines
    }

    static func capsuleWidth(_ mode: Mode, scale: CGFloat, metrics m: Metrics = .small) -> CGFloat {
        switch mode {
        case .hold, .processing: holdWidth(scale: scale, metrics: m)
        case .locked: lockedWidth(scale: scale, metrics: m)
        case .message(let width, _): width
        }
    }

    static func capsuleHeight(_ mode: Mode, metrics m: Metrics = .small) -> CGFloat {
        if case .message(_, let height) = mode { return height }
        return m.height
    }

    /// The capsule inside a view of `bounds`: centred across, `bottomMargin` in from the bottom edge, or from the top edge
    /// for a `.top` anchor, so a taller capsule grows downward from it.
    static func capsuleFrame(
        width: CGFloat, height: CGFloat = ClassicPillLayout.height, bounds: CGSize, bottomMargin: CGFloat, scale: CGFloat,
        anchor: PillAnchor = .bottom
    ) -> CGRect {
        CGRect(
            x: snap((bounds.width - width) / 2, scale: scale),
            y: anchor.capsuleY(height: height, viewHeight: bounds.height, margin: bottomMargin), width: width, height: height
        )
    }

    /// One frame per bar, centred on the capsule's middle.
    static func barFrames(capsule: CGRect, heights: [CGFloat], scale: CGFloat, metrics: Metrics = .small) -> [CGRect] {
        let m = barMetrics(scale: scale, metrics: metrics)
        let range = barHeightRange(scale: scale, metrics: metrics)
        return heights.enumerated().map { i, raw in
            let h = raw.clamped(to: range)
            let centre = capsule.midX + (CGFloat(i) - CGFloat(heights.count - 1) / 2) * m.pitch
            return CGRect(x: snap(centre - m.width / 2, scale: scale), y: snap(capsule.midY - h / 2, scale: scale), width: m.width, height: h)
        }
    }

    /// The cancel disc at the left end and the stop disc at the right.
    static func controlFrames(capsule: CGRect, metrics m: Metrics = .small, scale: CGFloat = 2) -> [PillControl: CGRect] {
        let d = m.controlDiameter
        let y = capsule.midY - d / 2
        return [
            .cancel: aligned(CGRect(x: capsule.minX + m.controlInset, y: y, width: d, height: d), scale: scale),
            .stop: aligned(CGRect(x: capsule.maxX - m.controlInset - d, y: y, width: d, height: d), scale: scale),
        ]
    }
}

extension CGFloat {
    func clamped(to range: ClosedRange<CGFloat>) -> CGFloat { Swift.min(range.upperBound, Swift.max(range.lowerBound, self)) }
}
