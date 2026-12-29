import AppKit
import QuartzCore

/// The notch pill: a black tab that hangs from the top edge of the screen and grows out of the notch into two wings.
/// The left wing holds the REC lamp and the timer, the right one the level meter, and a locked recording adds the cancel
/// and stop discs at the outer ends. A message drops below the notch row. The body is black in both appearances because
/// it has to read as part of the hardware. It always hangs from the top, whatever `anchor` says, and its size doesn't
/// follow the Size setting: it matches the notch. Under Reduce Motion it cross-fades and never resizes.
@MainActor
final class NotchPillView: NSView, PillSkinView {
    static let fill = NSColor.black
    static let ink = NSColor(hex: 0xF5F5F0)
    static let errorInk = NSColor(hex: 0xFF6B5E)
    static let lampColor = NSColor(hex: 0xFF3B30)
    static let detailAlpha: CGFloat = 0.8
    private static let dotStep: TimeInterval = 0.25
    /// How long the tab takes to grow out of the notch, and how long after it starts the wings fade in.
    static let growDuration: TimeInterval = 0.26
    static let wingDelay: TimeInterval = 0.09
    static let leaveDuration: TimeInterval = 0.16

    private struct Disc {
        let group = CALayer()
        let disc = CAShapeLayer()
        let glyph = CAShapeLayer()
    }

    private let container = CALayer()
    private let body = CAShapeLayer()
    private let cluster = CALayer()
    private let lamp = CAShapeLayer()
    private let timer = CATextLayer()
    private let barsLayer = CALayer()
    private let bars = (0..<BarModel.barCount).map { _ in CAShapeLayer() }
    private let textClip = CALayer()
    private let textGroup = CALayer()
    private var lineLayers: [CATextLayer] = []
    private let pauseGlyph = CAShapeLayer()
    private let pausedLabel = CATextLayer()
    private let dotsLayer = CALayer()
    private let dots = (0..<3).map { _ in CAShapeLayer() }
    private let warning = WarningMarkLayer()
    private let discs: [PillControl: Disc] = [.cancel: Disc(), .stop: Disc()]

    /// Kept for the protocol; this skin always hangs from the top.
    var anchor: PillAnchor = .top
    /// The notch it grows out of. The controller sets it from the screen the pill lands on; a change lays out again.
    var notch = NotchGeometry.virtual {
        didSet { if notch != oldValue { relayout() } }
    }

    private var scale: CGFloat = 2
    private var mode = NotchPillLayout.Mode.hold
    private var presented = false
    /// True from `appear` until the first mode change, which grows the tab out of the notch on the slower curve.
    private var growing = false
    private(set) var typography = Typography.current()
    private var message: PillMessage?
    private var messageOverRecording = false
    private var block = ClassicPillLayout.MessageBlock(width: 0, height: 0, lines: [])
    private var messageScroll: CGFloat = 0
    private var heights: [CGFloat]
    private var hovered: PillControl?
    private var pressed: PillControl?
    private(set) var isLocked = false
    private(set) var isPaused = false
    private(set) var clockText = "0:00"
    var lampFill: CGColor? { lamp.fillColor }
    var lampOpacity: Float { lamp.opacity }
    var clockColour: NSColor? { (timer.string as? NSAttributedString)?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor }
    /// The tab's width as last placed, before any animation has run. For tests.
    var bodyWidth: CGFloat { bodyRect.width }
    var messageLines: [ClassicPillLayout.MessageLine] { block.lines }
    var showsWarning: Bool { warning.layer.opacity > 0.5 }
    var showsPauseGlyph: Bool { !pauseGlyph.isHidden }
    var showsBars: Bool { barsLayer.opacity > 0.5 }
    var showsDots: Bool { dotsLayer.opacity > 0.5 }
    var pausedFrame: CGRect { pausedLabel.frame }
    var pausedTextWidth: CGFloat { (pausedLabel.string as? NSAttributedString)?.size().width ?? 0 }
    var pausedText: String? { pausedLabel.opacity > 0.5 ? (pausedLabel.string as? NSAttributedString)?.string : nil }

    var messageScrollDistance: Int { Int(block.overflow.rounded(.up)) }
    var messageScrollPage: Int { Int(block.height - 2 * NotchPillLayout.messageMetrics.messageVerticalPadding) }
    var bodyFrame: CGRect { bodyRect }
    var messageSize: CGSize { bodyRect.size }
    var controlFrames: [PillControl: CGRect] {
        guard isLocked, mode == .locked else { return [:] }
        return NotchPillLayout.controlFrames(wings: wings)
    }

    init(frame: NSRect, size: PillScale = .small) {
        heights = [CGFloat](repeating: NotchPillLayout.barWidth, count: BarModel.barCount)
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = .clear

        container.frame = bounds
        container.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        container.opacity = 0
        layer?.addSublayer(container)

        body.fillColor = Self.fill.cgColor
        container.addSublayer(body)

        cluster.bounds = CGRect(
            x: 0, y: 0, width: NotchPillLayout.lampDiameter + NotchPillLayout.lampGap + NotchPillLayout.timerWidth,
            height: NotchPillLayout.timerHeight)
        cluster.opacity = 0
        lamp.fillColor = Self.lampColor.cgColor
        lamp.path = CGPath(ellipseIn: CGRect(origin: .zero, size: CGSize(width: NotchPillLayout.lampDiameter, height: NotchPillLayout.lampDiameter)), transform: nil)
        lamp.frame = NotchPillLayout.lampFrame(cluster: cluster.bounds)
        timer.frame = NotchPillLayout.timerFrame(cluster: cluster.bounds)
        timer.alignmentMode = .left
        timer.truncationMode = .none
        timer.isWrapped = false
        timer.string = Self.timerString("0:00", color: Self.ink)
        cluster.addSublayer(lamp)
        let marks = CGMutablePath()
        let middle = NotchPillLayout.lampFrame(cluster: cluster.bounds)
        for x in [-1.5 - 3, 1.5] as [CGFloat] {
            marks.addRoundedRect(in: CGRect(x: middle.midX + x, y: middle.midY - 6.5, width: 3, height: 13), cornerWidth: 1, cornerHeight: 1)
        }
        pauseGlyph.path = marks
        pauseGlyph.fillColor = Self.ink.cgColor
        pauseGlyph.isHidden = true
        cluster.addSublayer(pauseGlyph)
        cluster.addSublayer(timer)
        container.addSublayer(cluster)

        barsLayer.bounds = CGRect(x: 0, y: 0, width: NotchPillLayout.barsSpan, height: NotchPillLayout.maxBarHeight)
        barsLayer.opacity = 0
        for bar in bars {
            bar.fillColor = Self.ink.cgColor
            barsLayer.addSublayer(bar)
        }
        container.addSublayer(barsLayer)

        pausedLabel.alignmentMode = .center
        pausedLabel.opacity = 0
        container.addSublayer(pausedLabel)
        let r = NotchPillLayout.dotRadius
        for (i, dot) in dots.enumerated() {
            dot.path = CGPath(ellipseIn: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r), transform: nil)
            dot.fillColor = Self.ink.cgColor
            dot.opacity = ClassicPillView.dotAlphas[i]
            dot.position = CGPoint(x: CGFloat(i - 1) * NotchPillLayout.dotSpacing, y: 0)
            dotsLayer.addSublayer(dot)
        }
        dotsLayer.opacity = 0
        container.addSublayer(dotsLayer)

        textGroup.opacity = 0
        textClip.anchorPoint = .zero
        textClip.masksToBounds = true
        textClip.addSublayer(textGroup)
        warning.layer.opacity = 0
        warning.set(size: NotchPillLayout.markSize, color: Self.errorInk, behind: Self.fill)
        textGroup.addSublayer(warning.layer)
        container.addSublayer(textClip)

        for (control, disc) in discs {
            let isStop = control == .stop
            disc.group.bounds = CGRect(origin: .zero, size: CGSize(width: NotchPillLayout.controlDiameter, height: NotchPillLayout.controlDiameter))
            disc.group.opacity = 0
            disc.disc.path = CGPath(ellipseIn: disc.group.bounds, transform: nil)
            disc.glyph.path = Self.glyphPath(stop: isStop, in: disc.group.bounds)
            disc.glyph.fillColor = isStop ? Self.fill.cgColor : nil
            disc.glyph.strokeColor = isStop ? nil : NSColor(hex: 0xFCFCFB).cgColor
            disc.glyph.lineWidth = 2
            disc.glyph.lineCap = .round
            disc.group.addSublayer(disc.disc)
            disc.group.addSublayer(disc.glyph)
            container.addSublayer(disc.group)
            disc.disc.fillColor = Self.discColor(control, hovered: false, pressed: false)
        }
        applyScale()
        relayout()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyScale()
        relayout()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyScale()
        relayout()
    }

    override func layout() {
        super.layout()
        relayout()
    }

    // MARK: Geometry

    private func applyScale() {
        scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        for layer in allLayers { layer.contentsScale = scale }
    }

    private var allLayers: [CALayer] {
        [body, cluster, lamp, timer, barsLayer, textClip, textGroup, pausedLabel, pauseGlyph] + dots + warning.all + lineLayers + bars + discs.values.flatMap { [$0.group, $0.disc, $0.glyph] }
    }

    private func rect(for mode: NotchPillLayout.Mode) -> CGRect {
        NotchPillLayout.bodyRect(mode, notch: notch, bounds: bounds.size, scale: scale)
    }

    private var bodyRect: CGRect { rect(for: mode) }
    private var collapsedRect: CGRect { NotchPillLayout.collapsedRect(notch: notch, bounds: bounds.size, scale: scale) }
    private var wings: (left: CGRect, right: CGRect) { NotchPillLayout.wingRects(body: bodyRect, notch: notch, scale: scale) }

    private func relayout() {
        place(timing: .none)
        layoutBars()
        layoutText()
    }

    /// Puts the body and what rides on it where the current mode says. `timing` moves the body and the wing content
    /// together; the content's own fades are set by the mode change.
    private func place(timing: PillMotion.Timing, bodyAt override: CGRect? = nil) {
        let rect = override ?? bodyRect
        PillMotion.set(body, "path", NotchPillLayout.bodyPath(rect: rect), timing)
        let wings = self.wings
        let locked = mode == .locked
        let clusterFrame = NotchPillLayout.clusterFrame(leftWing: wings.left, locked: locked)
        PillMotion.set(cluster, "position", point(centre: clusterFrame), timing)
        let region = NotchPillLayout.barsRegion(rightWing: wings.right, locked: locked)
        PillMotion.set(barsLayer, "position", point(centre: CGRect(origin: .zero, size: barsLayer.bounds.size).centred(in: region)), timing)
        PillMotion.set(
            dotsLayer, "position", NSValue(point: CGPoint(x: ClassicPillLayout.snap(wings.right.midX, scale: scale), y: wings.right.midY)), timing)
        layoutPaused(wings: wings, locked: locked, timing: timing)
        let frames = NotchPillLayout.controlFrames(wings: wings)
        for (control, disc) in discs {
            guard let frame = frames[control] else { continue }
            PillMotion.set(disc.group, "position", point(centre: frame), timing)
        }
        PillMotion.withoutActions {
            textClip.frame = messageRegion(in: rect)
        }
    }

    private func layoutPaused(wings: (left: CGRect, right: CGRect), locked: Bool, timing: PillMotion.Timing) {
        let font = typography.font(.pillMessage, size: NotchPillLayout.headlineSize)
        let height = Typography.lineHeight(font)
        let centre = wings.right.midX - (locked ? NotchPillLayout.pausedShift : 0)
        PillMotion.withoutActions {
            pausedLabel.string = NSAttributedString(string: "Paused", attributes: [.font: font, .foregroundColor: Self.ink])
            pausedLabel.bounds = CGRect(x: 0, y: 0, width: wings.right.width, height: height)
        }
        let baseline = wings.right.midY - font.capHeight / 2
        let y = ClassicPillLayout.snap(baseline + font.descender, scale: scale) + height / 2
        PillMotion.set(pausedLabel, "position", NSValue(point: CGPoint(x: ClassicPillLayout.snap(centre, scale: scale), y: y)), timing)
    }

    private func point(centre frame: CGRect) -> NSValue {
        NSValue(point: CGPoint(x: ClassicPillLayout.snap(frame.minX, scale: scale) + frame.width / 2, y: frame.midY))
    }

    /// What is left of the tab under the notch row, where a message sits.
    private func messageRegion(in rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: max(0, rect.height - NotchPillLayout.restingHeight(notch)))
    }

    private func layoutBars() {
        let local = CGRect(origin: .zero, size: barsLayer.bounds.size)
        let frames = NotchPillLayout.barFrames(region: local, heights: heights, scale: scale)
        PillMotion.withoutActions {
            for (bar, frame) in zip(bars, frames) {
                bar.frame = frame
                bar.path = CGPath(
                    roundedRect: CGRect(origin: .zero, size: frame.size),
                    cornerWidth: min(frame.width, frame.height) / 2, cornerHeight: min(frame.width, frame.height) / 2, transform: nil
                )
            }
        }
    }

    private func layoutText() {
        let region = messageRegion(in: bodyRect)
        while lineLayers.count < block.lines.count {
            let layer = CATextLayer()
            layer.alignmentMode = .center
            layer.truncationMode = .none
            layer.isWrapped = false
            layer.contentsScale = scale
            textGroup.addSublayer(layer)
            lineLayers.append(layer)
        }
        let isError = message?.isError == true
        PillMotion.withoutActions {
            // A capped message starts with its first line at the top of the room and scrolls up from there.
            let metrics = NotchPillLayout.messageMetrics
            let pad = block.overflow > 0 ? metrics.messageVerticalPadding : 0
            let viewport = CGRect(x: region.minX, y: region.minY + pad, width: region.width, height: max(0, region.height - 2 * pad))
            textClip.frame = viewport
            textGroup.frame = CGRect(origin: .zero, size: viewport.size)
            textGroup.position = CGPoint(x: viewport.width / 2, y: viewport.height / 2 + messageScroll - block.overflow / 2)
            for (index, layer) in lineLayers.enumerated() {
                guard index < block.lines.count else {
                    layer.isHidden = true
                    continue
                }
                let line = block.lines[index]
                let font = font(detail: line.isDetail)
                let color = line.isDetail ? Self.ink.withAlphaComponent(Self.detailAlpha) : (isError ? Self.errorInk : Self.ink)
                // Cap-height centred on the line's middle, which reads as centred for sentence-case text.
                let middle = viewport.height / 2 - line.centerOffset
                let baseline = middle - font.capHeight / 2
                layer.isHidden = false
                layer.string = NSAttributedString(string: line.text, attributes: [.font: font, .foregroundColor: color])
                // The warning sign and the headline sit centred as one.
                let room = isError && index == 0 ? NotchPillLayout.markRoom : 0
                layer.frame = CGRect(
                    x: metrics.messagePadding + room,
                    y: ClassicPillLayout.snap(baseline + font.descender, scale: scale),
                    width: viewport.width - 2 * metrics.messagePadding - room, height: Typography.lineHeight(font)
                )
                if isError, index == 0 {
                    let textWidth = (layer.string as? NSAttributedString)?.size().width ?? 0
                    // 5 pt between the sign's foot and the headline.
                    let centre = layer.frame.midX - textWidth / 2 - 5 - (NotchPillLayout.markSize / 2 + 1)
                    warning.layer.position = CGPoint(x: ClassicPillLayout.snap(centre, scale: scale), y: middle)
                }
            }
        }
    }

    private func font(detail: Bool) -> NSFont {
        typography.font(detail ? .pillDetail : .pillMessage, size: detail ? NotchPillLayout.detailSize : NotchPillLayout.headlineSize)
    }

    // MARK: Drawing helpers

    private static func timerString(_ text: String, color: NSColor) -> NSAttributedString {
        NSAttributedString(
            string: text,
            attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold), .foregroundColor: color])
    }

    private static func glyphPath(stop: Bool, in bounds: CGRect) -> CGPath {
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        if stop {
            let side: CGFloat = 8
            return CGPath(
                roundedRect: CGRect(x: c.x - side / 2, y: c.y - side / 2, width: side, height: side),
                cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)
        }
        let h: CGFloat = 3.5
        let path = CGMutablePath()
        path.move(to: CGPoint(x: c.x - h, y: c.y - h))
        path.addLine(to: CGPoint(x: c.x + h, y: c.y + h))
        path.move(to: CGPoint(x: c.x - h, y: c.y + h))
        path.addLine(to: CGPoint(x: c.x + h, y: c.y - h))
        return path
    }

    private static func discColor(_ control: PillControl, hovered: Bool, pressed: Bool) -> CGColor {
        switch (control, pressed, hovered) {
        case (.cancel, true, _): NSColor(hex: 0x5C5C5A).cgColor
        case (.cancel, _, true): NSColor(hex: 0x858582).cgColor
        case (.cancel, _, _): NSColor(hex: 0x71716E).cgColor
        case (_, true, _): NSColor(hex: 0xD2D2CF).cgColor
        case (_, _, true): NSColor(hex: 0xEDEDEB).cgColor
        case (_, _, _): NSColor(hex: 0xFCFCFB).cgColor
        }
    }

    // MARK: Modes

    private var reduceMotion: Bool { reduceMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    /// Replaces the system Reduce Motion setting; tests set it.
    var reduceMotionOverride: Bool?

    private func apply(_ new: NotchPillLayout.Mode) {
        let old = mode
        mode = new
        let reduce = reduceMotion
        let growingNow = growing
        growing = false
        // The first change after the tab appears grows it out of the notch; later ones spring from where it is.
        let bodyTiming: PillMotion.Timing = !presented || reduce ? .none : (growingNow ? .springSettling(Self.growDuration) : .spring)
        let delay = reduce ? 0 : (growingNow ? Self.wingDelay : 0.07)
        let fadeIn: PillMotion.Timing = presented ? .ease(reduce ? 0.15 : 0.12, delay: delay) : .none
        let fadeOut: PillMotion.Timing = presented ? .ease(reduce ? 0.15 : 0.05) : .none

        place(timing: bodyTiming)
        var isText = false
        if case .message = new { isText = true }
        let isRecording = new == .hold || new == .locked
        func fade(_ layer: CALayer, _ visible: Bool) {
            PillMotion.set(layer, "opacity", Float(visible ? 1 : 0), visible ? fadeIn : fadeOut)
        }
        fade(cluster, isRecording)
        fade(barsLayer, isRecording && !isPaused)
        fade(pausedLabel, isRecording && isPaused)
        fade(dotsLayer, new == .processing)
        let controlsIn = new == .locked
        for disc in discs.values {
            PillMotion.set(disc.group, "opacity", controlsIn ? Float(1) : 0, controlsIn ? (old != .locked ? fadeIn : .none) : fadeOut)
        }
        fade(textGroup, isText)
        layoutBars()
        layoutText()
        PillMotion.withoutActions { warning.layer.opacity = isText && message?.isError == true ? 1 : 0 }
    }

    func showRecording(locked: Bool) {
        isLocked = locked
        apply(locked ? .locked : .hold)
        applyRecordingMarks()
    }

    func setPaused(_ paused: Bool) {
        guard paused != isPaused else { return }
        isPaused = paused
        applyRecordingMarks()
        guard mode == .hold || mode == .locked else { return }
        let timing: PillMotion.Timing = presented ? .ease(reduceMotion ? 0.15 : 0.12) : .none
        PillMotion.set(barsLayer, "opacity", Float(paused ? 0 : 1), timing)
        PillMotion.set(pausedLabel, "opacity", Float(paused ? 1 : 0), timing)
    }

    /// The clock, and the pause bars in the dot's place while paused.
    private func applyRecordingMarks() {
        PillMotion.withoutActions {
            lamp.isHidden = isPaused
            pauseGlyph.isHidden = !isPaused
            timer.string = Self.timerString(clockText, color: Self.ink)
        }
    }

    func beginProcessing() {
        isPaused = false
        isLocked = false
        apply(.processing)
    }

    func showMessage(_ message: PillMessage, overRecording: Bool) {
        if !overRecording {
            isPaused = false
            isLocked = false
        }
        self.message = message
        messageOverRecording = overRecording
        messageScroll = 0
        block = ClassicPillLayout.messageBlock(
            headline: message.headline, detail: message.detail,
            headlineLineHeight: Typography.lineHeight(font(detail: false)),
            detailLineHeight: Typography.lineHeight(font(detail: true)), scale: scale, metrics: NotchPillLayout.messageMetrics,
            maxHeight: NotchPillLayout.messageRoom(notch), iconRoom: message.isError ? NotchPillLayout.markRoom : 0
        ) { text, isDetail in
            NSAttributedString(string: text, attributes: [.font: self.font(detail: isDetail)]).size().width
        }
        apply(.message(width: block.width, height: block.height))
    }

    /// The font setting changed: a message on screen is measured and laid out again with the new faces.
    func applyTypography(_ new: Typography) {
        typography = new
        guard case .message = mode, let message else { return }
        showMessage(message, overRecording: messageOverRecording)
    }

    func showFractions(_ fractions: [Float]) {
        guard mode == .hold || mode == .locked else { return }
        let next = (0..<BarModel.barCount).map {
            NotchPillLayout.barHeight(fraction: $0 < fractions.count ? fractions[$0] : 0, scale: scale)
        }
        guard next != heights else { return }
        heights = next
        layoutBars()
    }

    /// Three dots in the right wing, the bright one moving along them. Under Reduce Motion they stay as first drawn.
    func updateProcessing(time: TimeInterval) {
        guard mode == .processing else { return }
        let step = reduceMotion || !time.isFinite ? 0 : Int(max(0, time) / Self.dotStep)
        PillMotion.withoutActions {
            for (i, dot) in dots.enumerated() { dot.opacity = ClassicPillView.dotAlphas[(i - step % 3 + 3) % 3] }
        }
    }

    /// The timer, and the lamp: steady while holding, blinking while locked.
    func setElapsed(_ seconds: TimeInterval?) {
        guard let seconds else { return }
        let text = PillTimeline.timerText(seconds: Int(seconds))
        if text != clockText {
            clockText = text
            applyRecordingMarks()
        }
        PillMotion.withoutActions { lamp.opacity = isPaused || PillTimeline.ledOn(elapsed: seconds, locked: isLocked) ? 1 : 0.2 }
    }

    var clockFit: (frame: CGRect, textWidth: CGFloat)? {
        guard cluster.opacity > 0, let layer, let parent = timer.superlayer, let text = timer.string as? NSAttributedString else { return nil }
        return (layer.convert(timer.frame, from: parent), text.size().width)
    }

    /// `offset` runs from 0 to `-messageScrollDistance`, as for the marquee, and here moves the text up.
    func setMessageOffset(_ offset: Int) {
        let next = min(block.overflow, max(0, CGFloat(-offset)))
        guard next != messageScroll else { return }
        messageScroll = next
        layoutText()
    }

    // MARK: Controls

    func setHovered(_ control: PillControl?) {
        guard control != hovered else { return }
        hovered = control
        refreshControls()
    }

    func setPressed(_ control: PillControl?) {
        guard control != pressed else { return }
        pressed = control
        refreshControls()
    }

    private func refreshControls() {
        for (control, disc) in discs {
            let down = pressed == control
            PillMotion.set(disc.disc, "fillColor", Self.discColor(control, hovered: hovered == control, pressed: down), .ease(0.1))
            PillMotion.set(disc.group, "transform", CATransform3DMakeScale(down ? 0.92 : 1, down ? 0.92 : 1, 1), .ease(0.1))
        }
    }

    // MARK: Show and hide

    /// The tab starts as the notch, so it grows out of the hardware; the first mode change opens it. Under Reduce Motion it
    /// is already its full size and only fades in.
    func appear(reduceMotion reduce: Bool) {
        presented = true
        growing = !reduce
        isPaused = false
        applyRecordingMarks()
        PillMotion.withoutActions {
            container.opacity = reduce ? 0 : 1
            cluster.opacity = 0
            barsLayer.opacity = 0
            pausedLabel.opacity = 0
            dotsLayer.opacity = 0
            textGroup.opacity = 0
            discs.values.forEach { $0.group.opacity = 0 }
        }
        place(timing: .none, bodyAt: reduce ? nil : collapsedRect)
        if reduce { PillMotion.set(container, "opacity", Float(1), .ease(0.15)) }
    }

    /// 160 ms ease-in back into the notch, with the wings gone first. Fade only under Reduce Motion.
    func disappear(reduceMotion reduce: Bool, completion: @escaping @MainActor () -> Void) {
        presented = false
        growing = false
        CATransaction.begin()
        CATransaction.setCompletionBlock { MainActor.assumeIsolated { completion() } }
        if reduce {
            PillMotion.set(container, "opacity", Float(0), .easeIn(0.12))
        } else {
            let duration = Self.leaveDuration
            PillMotion.set(body, "path", NotchPillLayout.bodyPath(rect: collapsedRect), .easeIn(duration))
            for layer in [cluster, barsLayer, pausedLabel, dotsLayer, textGroup] + discs.values.map(\.group) {
                PillMotion.set(layer, "opacity", Float(0), .easeIn(duration * 0.6))
            }
            PillMotion.set(container, "opacity", Float(0), .easeIn(duration))
        }
        CATransaction.commit()
    }
}

extension CGRect {
    /// This rect's size centred in `outer`.
    fileprivate func centred(in outer: CGRect) -> CGRect {
        CGRect(x: outer.midX - width / 2, y: outer.midY - height / 2, width: width, height: height)
    }
}
