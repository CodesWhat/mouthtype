import CoreGraphics
import MouthtypeCore

/// The Hi-Fi trophy toast: the delivery card's brushed-metal window with its title and close button, and the trophy name
/// and line in the VFD in the pixel faces, with the same trophy cup beside them. Composed at one art pixel per pixel with
/// the card's own layout and art, and shown at one point per art pixel.
@MainActor
enum HiFiAchievementToast {
    struct Face {
        var image: CGImage
        var frames: HiFiCardLayout.Frames
    }

    /// The cup's art is magnified by a whole number: it is one grid for every size.
    static func cupScale(_ size: PillScale) -> Int { size == .small ? 1 : 2 }
    /// Room for the cup beside the text: its width and a gap.
    static func cupColumn(_ size: PillScale) -> Int { TrophyArt.width * cupScale(size) + 4 }

    /// The window at 1x with the countdown bar at `fraction`, or nil when the pixel faces cannot draw the words as written or the
    /// words need more lines than the VFD holds. The caller then draws the Classic toast: text is never cut short.
    static func compose(
        toast: AchievementToast, assets: HiFiCardAssets, readout: PillReadoutColour, fraction: Double
    ) -> Face? {
        let m = assets.metrics, caps = assets.labelFont.metrics, body = assets.bodyFont.metrics
        let cupColumn = cupColumn(assets.size), cupScale = cupScale(assets.size), cupHeight = TrophyArt.height * cupScale
        guard HiFiCardText.canDraw(toast.kicker, metrics: caps), HiFiCardText.canDraw(toast.title, metrics: body),
            HiFiCardText.canDraw(toast.body, metrics: body)
        else { return nil }
        let title = HiFiCardText.display(toast.kicker, metrics: caps)
        guard caps.width(of: title) <= HiFiCardLayout.titleMaxWidth(m, closeSize: assets.closeUp.width) else { return nil }
        let lines = HiFiCardText.wrap(
            [
                (HiFiCardText.display(toast.title, metrics: body), .emphasis), ("\n", .normal),
                (HiFiCardText.display(toast.body, metrics: body), .normal),
            ], metrics: body, maxWidth: HiFiCardLayout.textMaxWidth(m) - cupColumn)
        guard lines.count <= m.maxLines else { return nil }
        // Enough lines that the VFD is at least as tall as the cup.
        var rows = lines.count
        while rows * body.cellHeight + (rows - 1) * m.vfd.lineGap < cupHeight, rows < m.maxLines { rows += 1 }
        let frames = HiFiCardLayout.make(
            .init(
                titleWidth: caps.width(of: title), titleHeight: caps.cellHeight, warning: nil, lineCount: rows, lineHeight: body.cellHeight,
                hasBar: true, buttonLabelWidths: []), m, closeSize: assets.closeUp.width)
        guard let canvas = HiFiCanvas(width: frames.width, height: frames.height), let frameSlices = assets.slices(of: "frame"),
            let vfd = frames.vfd, let vfdSlices = assets.slices(of: "vfd")
        else { return nil }
        let c = assets.spec.colors
        let p = readout.palette(base: assets.pill.layout.colors)
        canvas.nineSlice(assets.frame, slices: frameSlices, in: .init(x: 0, y: 0, w: frames.width, h: frames.height))
        if let text = assets.labelFont.image(for: title, color: PillLayout.color(hex: c.engraveHi)) {
            canvas.draw(text, x: Int(frames.titleOrigin.x), y: Int(frames.titleOrigin.y))
        }
        canvas.draw(assets.closeUp, x: frames.close.x, y: frames.close.y)
        canvas.nineSlice(assets.vfd, slices: vfdSlices, in: vfd)

        let step = body.cellHeight + m.vfd.lineGap
        let textX = Int(frames.textOrigin.x), textY = Int(frames.textOrigin.y)
        let blockHeight = rows * body.cellHeight + (rows - 1) * m.vfd.lineGap
        if let cup = cupImage(toast) {
            canvas.draw(cup, x: textX, y: textY + max(0, (blockHeight - cupHeight) / 2), scale: cupScale)
        }
        for (row, line) in lines.enumerated() {
            var drawn = ""
            for run in line {
                let hex = run.style == .emphasis ? p.hot : p.text
                let x = textX + cupColumn + (drawn.isEmpty ? 0 : assets.bodyFont.width(of: drawn) + body.gap)
                if let image = assets.bodyFont.image(for: run.text, color: PillLayout.color(hex: hex)) {
                    canvas.draw(image, x: x, y: textY + row * step)
                }
                drawn += run.text
            }
        }
        if let bar = frames.bar {
            let count = (bar.w + m.vfd.barSegGap) / (m.vfd.barSegW + m.vfd.barSegGap)
            let lit = HiFiCardLayout.litSegments(fraction: CGFloat(fraction), count: count)
            let on = PillLayout.color(hex: p.normal), off = HiFiCanvas.mix(p.normal, c.vfdBg, 0.85)
            for index in 0..<count {
                canvas.fill(bar.x + index * (m.vfd.barSegW + m.vfd.barSegGap), bar.y, m.vfd.barSegW, bar.h, index < lit ? on : off)
            }
        }
        guard let image = canvas.makeImage() else { return nil }
        return Face(image: image, frames: frames)
    }

    /// The cup in its tier colour, on the dark VFD's palette.
    private static func cupImage(_ toast: AchievementToast) -> CGImage? {
        TrophyArt.canvas(spriteID: toast.spriteID ?? "", face: .earned(toast.tier), dark: true).image
    }
}
