import CoreGraphics
import Foundation

/// The Hi-Fi card's measurements, in art pixels (points) with the origin at the top left, and no views in it. Every
/// length comes from the size's exported spec, so the art and the layout can't drift apart.
enum HiFiCardLayout {
    typealias Rect = PillLayout.Rect

    struct Input {
        var titleWidth: Int
        /// The title face's cell height, which the warning sign is centred on.
        var titleHeight: Int
        /// How many lines the title takes. `titleWidth` is the last one's, which the warning sign follows.
        var titleLineCount = 1
        /// The warning sign after a failure's title, nil without one.
        var warning: (w: Int, h: Int)?
        /// How many lines the VFD holds, and its text's cell height.
        var lineCount: Int
        var lineHeight: Int
        var hasBar: Bool
        var buttonLabelWidths: [Int]
    }

    struct Frames: Equatable {
        var width: Int, height: Int
        var titleOrigin: CGPoint
        var warning: Rect?
        var close: Rect
        var closeHit: Rect
        var vfd: Rect?
        var textOrigin: CGPoint
        var visibleLines: Int
        var bar: Rect?
        var buttons: [Rect]
    }

    /// The close button's hit area: centred on the art, pulled in so it stays inside the card.
    static func closeHit(_ m: HiFiCardSpec.Metrics, closeSize: Int) -> Rect {
        let x = min(m.width - m.close.right - closeSize - (m.close.hitW - closeSize) / 2, m.width - m.close.hitW)
        return Rect(x: x, y: 0, w: m.close.hitW, h: m.close.hitH)
    }

    /// The left edge the title, the panel's text and the buttons share.
    static func textX(_ m: HiFiCardSpec.Metrics) -> Int { m.margin + m.vfd.ring + m.vfd.padX }

    /// The widest title that fits between the text edge and the close button, beside a warning sign `warningWidth` wide.
    static func titleMaxWidth(_ m: HiFiCardSpec.Metrics, closeSize: Int, warningWidth: Int = 0) -> Int {
        closeHit(m, closeSize: closeSize).x - 2 - m.plate.x - (warningWidth > 0 ? m.warnGap + warningWidth : 0)
    }

    /// The width a line of VFD text can use.
    static func textMaxWidth(_ m: HiFiCardSpec.Metrics) -> Int { m.width - 2 * textX(m) }

    static func buttonWidth(label: Int, _ m: HiFiCardSpec.Metrics) -> Int { max(m.button.minW, label + 2 * m.button.padX) }

    static func make(_ input: Input, _ m: HiFiCardSpec.Metrics, closeSize: Int) -> Frames {
        let titleExtra = (input.titleLineCount - 1) * (input.titleHeight + m.vfd.lineGap)
        let warning = input.warning.map { sign in
            Rect(x: m.plate.x + input.titleWidth + m.warnGap, y: m.plate.y + titleExtra + (input.titleHeight - sign.h) >> 1, w: sign.w, h: sign.h)
        }
        let close = Rect(x: m.width - m.close.right - closeSize, y: m.close.y, w: closeSize, h: closeSize)
        let closeHit = Self.closeHit(m, closeSize: closeSize)

        var y = m.titleBar + titleExtra + m.vfd.gapTop
        var vfd: Rect?
        var bar: Rect?
        let visible = min(input.lineCount, m.maxLines)
        let textHeight = visible > 0 ? visible * input.lineHeight + (visible - 1) * m.vfd.lineGap : 0
        let textX = Self.textX(m)
        var textY = y
        if visible > 0 || input.hasBar {
            let barBlock = input.hasBar ? (textHeight > 0 ? m.vfd.barGap : 0) + m.vfd.barH : 0
            let inner = 2 * m.vfd.padY + textHeight + barBlock
            let frame = Rect(x: m.margin, y: y, w: m.width - 2 * m.margin, h: inner + 2 * m.vfd.ring)
            vfd = frame
            textY = frame.y + m.vfd.ring + m.vfd.padY
            if input.hasBar {
                bar = Rect(x: textX, y: textY + textHeight + (textHeight > 0 ? m.vfd.barGap : 0), w: textMaxWidth(m), h: m.vfd.barH)
            }
            y = frame.y + frame.h
        }

        var buttons: [Rect] = []
        if !input.buttonLabelWidths.isEmpty {
            y += m.button.gapTop
            var x = textX
            for label in input.buttonLabelWidths {
                let w = buttonWidth(label: label, m)
                buttons.append(Rect(x: x, y: y, w: w, h: m.button.h))
                x += w + m.button.gap
            }
            y += m.button.h
        }
        return Frames(
            width: m.width, height: y + m.bottomPad, titleOrigin: CGPoint(x: m.plate.x, y: m.plate.y), warning: warning,
            close: close, closeHit: closeHit, vfd: vfd, textOrigin: CGPoint(x: textX, y: textY), visibleLines: visible,
            bar: bar, buttons: buttons
        )
    }

    /// Lit segments of the countdown bar: `fraction` of `count`, rounded up so a running bar never reads empty.
    static func litSegments(fraction: CGFloat, count: Int) -> Int {
        max(0, min(count, Int(ceil(min(1, max(0, fraction)) * CGFloat(count) - 1e-6))))
    }
}
