import CoreGraphics
import MouthtypeCore

/// The Hi-Fi trophy toast: the delivery card's brushed-metal window with its title and close button, and the trophy name
/// and line in the VFD in the pixel faces, with the same trophy icon beside them. Composed at one art pixel per pixel with
/// the card's own layout and art, and shown at one point per art pixel.
@MainActor
enum HiFiAchievementToast {
    struct Face {
        var image: CGImage
        var frames: HiFiCardLayout.Frames
    }

    /// What the backfill summary draws, having no trophy of its own.
    nonisolated static let summarySprite = "first_words"
    /// The icon's art is magnified by a whole number: it is one grid for every size.
    static func iconScale(_ size: PillScale) -> Int { size == .small ? 1 : 2 }
    /// Room for the icon beside the text: its width and a gap.
    static func iconColumn(_ size: PillScale) -> Int { TrophyArt.width * iconScale(size) + 4 }

    /// The window at 1x with the countdown bar at `fraction`, or nil when the pixel faces cannot draw the words as written or the
    /// words need more lines than the VFD holds. The caller then draws the Classic toast: text is never cut short.
    static func compose(
        toast: AchievementToast, assets: HiFiCardAssets, readout: PillReadoutColour, fraction: Double
    ) -> Face? {
        let m = assets.metrics, caps = assets.labelFont.metrics, body = assets.bodyFont.metrics
        let iconColumn = iconColumn(assets.size), iconScale = iconScale(assets.size), iconHeight = TrophyArt.height * iconScale
        guard HiFiCardText.canDraw(toast.kicker, metrics: caps), HiFiCardText.canDraw(toast.title, metrics: body),
            HiFiCardText.canDraw(toast.body, metrics: body)
        else { return nil }
        let title = HiFiCardText.display(toast.kicker, metrics: caps)
        guard caps.width(of: title) <= HiFiCardLayout.titleMaxWidth(m, closeSize: assets.closeUp.width) else { return nil }
        let lines = HiFiCardText.wrap(
            [
                (HiFiCardText.display(toast.title, metrics: body), .emphasis), ("\n", .normal),
                (HiFiCardText.display(toast.body, metrics: body), .normal),
            ], metrics: body, maxWidth: HiFiCardLayout.textMaxWidth(m) - iconColumn)
        guard lines.count <= m.maxLines else { return nil }
        // Enough lines that the VFD is at least as tall as the icon.
        var rows = lines.count
        while rows * body.cellHeight + (rows - 1) * m.vfd.lineGap < iconHeight, rows < m.maxLines { rows += 1 }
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
        if let icon = iconImage(toast) {
            canvas.draw(icon, x: textX, y: textY + max(0, (blockHeight - iconHeight) / 2), scale: iconScale)
        }
        for (row, line) in lines.enumerated() {
            var drawn = ""
            for run in line {
                let hex = run.style == .emphasis ? p.hot : p.text
                let x = textX + iconColumn + (drawn.isEmpty ? 0 : assets.bodyFont.width(of: drawn) + body.gap)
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

    /// The icon at its level, in its dark version: it sits on the dark VFD.
    private static func iconImage(_ toast: AchievementToast) -> CGImage? {
        TrophyArt.canvas(spriteID: toast.spriteID ?? summarySprite, face: .earned(toast.tier), dark: true).image
    }
}
