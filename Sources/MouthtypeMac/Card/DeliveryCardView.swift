import AppKit
import QuartzCore

/// A control the card draws itself and tracks the mouse for, so it works in a panel that never becomes key: it
/// accepts the first click, reports hover through an always-active tracking area, and fires on mouse-up inside.
@MainActor
class CardControlView: NSView {
    var onClick: (@MainActor () -> Void)?
    private(set) var isHovered = false
    private(set) var isPressed = false
    var isActive = true { didSet { needsDisplay = true } }
    var palette = CardPalette.classic { didSet { needsDisplay = true } }
    /// The pill size's measurements, for the drawn glyph and corners.
    var metrics = CardLayout.Metrics(.small) { didSet { needsDisplay = true } }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func isAccessibilityEnabled() -> Bool { isActive }
    override func accessibilityPerformPress() -> Bool {
        guard isActive, let onClick else { return false }
        onClick()
        return true
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil
            ))
    }

    override func mouseEntered(with event: NSEvent) { set(hovered: true, pressed: isPressed) }
    override func mouseExited(with event: NSEvent) { set(hovered: false, pressed: isPressed) }

    override func mouseDown(with event: NSEvent) {
        guard isActive else { return }
        set(hovered: isHovered, pressed: true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isPressed else { return }
        set(hovered: isHovered, pressed: bounds.contains(convert(event.locationInWindow, from: nil)))
    }

    override func mouseUp(with event: NSEvent) {
        guard isPressed else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        set(hovered: isHovered, pressed: false)
        if inside { onClick?() }
    }

    private func set(hovered: Bool, pressed: Bool) {
        isHovered = hovered
        isPressed = pressed
        needsDisplay = true
    }

    /// Fills the control's shape: the capsule or disc of the round skins, a squircle of `radius` on the others.
    func fillShape(in rect: CGRect, radius: CGFloat, round: Bool, color: NSColor) {
        color.setFill()
        if palette.squircleControls {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            context.addPath(MatrixPillLayout.squirclePath(rect, reference: radius / MatrixPillLayout.cornerFactor))
            context.fillPath()
        } else if round {
            NSBezierPath(ovalIn: rect).fill()
        } else {
            NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
        }
    }
}

/// The dismiss control: a disc, or a squircle on the squircle cards.
@MainActor
final class CardDismissView: CardControlView {
    override func accessibilityLabel() -> String? { "Dismiss" }

    override func draw(_ dirtyRect: NSRect) {
        fillShape(in: bounds, radius: 9 * bounds.width / 24, round: true, color: palette.dismiss.fill(hovered: isHovered, pressed: isPressed))
        let c = CGPoint(x: bounds.midX, y: bounds.midY), h = metrics.crossHalf
        let cross = NSBezierPath()
        cross.move(to: CGPoint(x: c.x - h, y: c.y - h))
        cross.line(to: CGPoint(x: c.x + h, y: c.y + h))
        cross.move(to: CGPoint(x: c.x - h, y: c.y + h))
        cross.line(to: CGPoint(x: c.x + h, y: c.y - h))
        cross.lineWidth = metrics.crossWidth
        cross.lineCapStyle = .round
        palette.dismissGlyph.setStroke()
        cross.stroke()
    }
}

/// A text button: the first of a card's buttons is the filled primary, the rest the quiet kind.
@MainActor
final class CardButtonView: CardControlView {
    var label = NSAttributedString()
    override func accessibilityLabel() -> String? { label.string }
    var isPrimary = true

    override func draw(_ dirtyRect: NSRect) {
        let scale: CGFloat = isPressed ? 0.97 : 1
        let rect = bounds.insetBy(dx: bounds.width * (1 - scale) / 2, dy: bounds.height * (1 - scale) / 2)
        let fill: NSColor
        if isPrimary {
            fill = palette.primaryFill(hovered: isHovered, pressed: isPressed)
        } else {
            fill = palette.secondary.fill(hovered: isHovered, pressed: isPressed)
        }
        let radius = metrics.buttonRadius
        fillShape(in: rect, radius: radius, round: false, color: fill)
        if isPrimary, let edge = palette.primaryEdge, let context = NSGraphicsContext.current?.cgContext {
            // A 1px ring in the same squircle the fill uses.
            context.saveGState()
            context.addPath(MatrixPillLayout.squirclePath(rect, reference: radius / MatrixPillLayout.cornerFactor))
            context.addPath(MatrixPillLayout.squirclePath(rect.insetBy(dx: 1, dy: 1), reference: (radius - 1) / MatrixPillLayout.cornerFactor))
            context.setFillColor(edge.cgColor)
            context.fillPath(using: .evenOdd)
            context.restoreGState()
        }
        if !isPrimary, palette.chips, let context = NSGraphicsContext.current?.cgContext {
            // The glass chip's specular edge along its top.
            context.saveGState()
            context.addPath(CGPath(roundedRect: rect, cornerWidth: rect.height / 2, cornerHeight: rect.height / 2, transform: nil))
            context.clip()
            context.setFillColor(NSColor.white.withAlphaComponent(0.35).cgColor)
            context.fill(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 0.6))
            context.restoreGState()
        }
        let size = label.size()
        label.draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
    }
}

/// What the pill's readout row says while a card is folded into it: the short thing, not the header again.
struct CardReadout: Equatable, Sendable {
    enum Tone: Equatable, Sendable { case alert, quiet, question }

    /// "SAFE" over a transcript, nothing otherwise. A countdown is the ring round the dismiss control.
    var label: String
    var tone: Tone
}

/// The countdown around the dismiss control: a faint track and the time left, running clockwise from the top.
final class CardRingView: NSView {
    var fraction: CGFloat = 1 { didSet { needsDisplay = true } }
    var color = NSColor.white { didSet { needsDisplay = true } }
    var track = NSColor.white { didSet { needsDisplay = true } }
    var lineWidth: CGFloat = 2.5
    /// The ring's radius about the view's middle.
    var radius: CGFloat = 17

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let centre = CGPoint(x: bounds.midX, y: bounds.midY)
        let full = NSBezierPath(ovalIn: CGRect(x: centre.x - radius, y: centre.y - radius, width: 2 * radius, height: 2 * radius))
        full.lineWidth = lineWidth
        track.withAlphaComponent(0.18).setStroke()
        full.stroke()
        guard fraction > 0 else { return }
        let left = NSBezierPath()
        left.appendArc(withCenter: centre, radius: radius, startAngle: -90, endAngle: -90 + 360 * min(1, fraction), clockwise: false)
        left.lineWidth = lineWidth
        left.lineCapStyle = .round
        color.setStroke()
        left.stroke()
    }
}

/// The warning sign after a failure's title.
final class CardWarningView: NSView {
    var color = NSColor.red { didSet { needsDisplay = true } }
    var hole = NSColor.black { didSet { needsDisplay = true } }
    var size: CGFloat = 16 { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let paths = WarningMark.paths(centre: CGPoint(x: bounds.midX, y: bounds.midY), size: size, flipped: true)
        context.setLineWidth(WarningMark.stroke)
        context.setLineJoin(.round)
        context.setFillColor(color.cgColor)
        context.setStrokeColor(color.cgColor)
        context.addPath(paths.triangle)
        context.drawPath(using: .fillStroke)
        context.setFillColor(hole.cgColor)
        context.addPath(paths.mark)
        context.fillPath()
    }
}

/// The card: the surface, the title and detail, the transcript, the buttons and the dismiss control with its countdown,
/// laid out by `CardLayout` at the pill's size. It draws in the colours of the skin it is configured for. As a
/// standalone card the view fills its panel, with the face inset by the shadow margin. Folded into a pill
/// (`embedded`) it draws only the face's content, on the pill's own body, and is exactly the face's size.
@MainActor
final class DeliveryCardView: NSView {
    var onAction: (@MainActor (CardAction) -> Void)?
    var onDismiss: (@MainActor () -> Void)?

    private let environment: GlassPillEnvironment
    private let glass = NSGlassEffectView()
    private let shadows = CALayer()
    private let ambient = CALayer()
    private let contact = CALayer()
    private let body = CALayer()
    private let content = FlippedView()
    private let header = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let warning = CardWarningView()
    private let ring = CardRingView()
    private let dismiss = CardDismissView()
    private let scroll = NSScrollView()
    private let textView = NSTextView()
    private var buttons: [(action: CardAction, view: CardButtonView)] = []
    /// A text field draws its text this far inside its frame, so the field starts that far left of the shared edge.
    private static let fieldInset: CGFloat = 2

    private var state: CardViewState?
    private var typography = Typography.current()
    /// When the Undo clock started, shared with the card's other view so a skin change doesn't restart it.
    private(set) var countdownStart: CFTimeInterval?
    /// The tallest the face may be; a longer transcript scrolls to fit. Set for a card folded into a pill, or hung under a top pill, on a short screen.
    var maxFaceHeight: CGFloat?
    private var backdrop: GlassPillPolicy.Backdrop?
    private(set) var frames: CardLayout.Frames?
    private(set) var style = CardStyle.classic
    private(set) var pillScale = PillScale.small
    private(set) var embedded = false
    /// Device pixels per point on the screen the card is drawn for.
    private(set) var backing: CGFloat = 2
    /// The Hi-Fi readout colour the Hi-Fi card's text and bar wear.
    private(set) var hifiReadout = PillReadoutColour.default
    /// The Hi-Fi card's window, built when the skin first asks for it; nil without its art.
    private(set) var hifi: HiFiCardView?
    /// Where a size's art comes from. Tests make it fail.
    var hifiAssets: @MainActor (PillScale) -> HiFiCardAssets? = HiFiCardAssets.shared
    private(set) var palette = CardPalette.classic
    private(set) var glassDecision: GlassPillPolicy.Decision = .solid(.materialUnavailable)
    /// The face size, without the shadow margin.
    var faceSize: CGSize { showsHiFi ? hifi?.faceSize ?? .zero : frames?.size ?? .zero }
    /// True while the Hi-Fi window is the card's body.
    var showsHiFi: Bool { style == .hifi && hifi != nil && !embedded && hifiCanDraw }
    /// False when the current card has text the pixel face can't draw: that delivery wears the Classic card.
    private(set) var hifiCanDraw = true
    /// True while the system glass material is the card's body.
    var showsMaterial: Bool { !glass.isHidden }
    /// The countdown ring's fill, 1 down to 0; nil without a ring.
    var ringFraction: CGFloat? { ring.isHidden || ring.superview == nil ? nil : ring.fraction }
    var showsWarning: Bool { !warning.isHidden }
    var warningFrame: CGRect? { warning.isHidden ? nil : warning.frame }
    var titleText: String { header.isHidden ? "" : header.stringValue }
    var detailText: String? { detail.isHidden ? nil : detail.stringValue }
    var transcriptText: String? { scroll.isHidden ? nil : textView.string }
    var titleFont: NSFont? { header.attributedStringValue.length > 0 ? header.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont : nil }
    var titleAccessibilityLabel: String? { header.accessibilityLabel() }
    /// Where the title, detail, transcript and first button start, in the face's coordinates.
    var leftEdges: [CGFloat] {
        var edges: [CGFloat] = []
        if !header.isHidden { edges.append(header.frame.minX + Self.fieldInset) }
        if !detail.isHidden { edges.append(detail.frame.minX + Self.fieldInset) }
        if !scroll.isHidden { edges.append(scroll.frame.minX) }
        if let first = buttons.first { edges.append(first.view.frame.minX) }
        return edges
    }
    /// The drop shadow layers' paths, for tests.
    var shadowPaths: [CGPath?] { [ambient.shadowPath, contact.shadowPath] }

    private var k: CGFloat { pillScale.factor }
    private var isDark: Bool { effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }

    init(frame: NSRect, environment: GlassPillEnvironment = .system) {
        self.environment = environment
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = .clear
        glass.isHidden = true
        addSubview(glass)
        layer?.addSublayer(shadows)
        for (shadow, opacity) in [(ambient, Float(0.50)), (contact, 0.35)] {
            shadow.backgroundColor = ClassicPillView.fill.cgColor
            shadow.cornerCurve = .continuous
            shadow.shadowColor = NSColor.black.cgColor
            shadow.shadowOpacity = opacity
            shadows.addSublayer(shadow)
        }
        body.cornerCurve = .continuous
        layer?.addSublayer(body)

        addSubview(content)
        content.wantsLayer = true
        for field in [header, detail] {
            field.isSelectable = false
            field.maximumNumberOfLines = 0
            field.lineBreakMode = .byWordWrapping
            field.drawsBackground = false
            content.addSubview(field)
        }
        warning.isHidden = true
        ring.isHidden = true
        content.addSubview(warning)
        content.addSubview(ring)

        dismiss.onClick = { [weak self] in self?.onDismiss?() }
        content.addSubview(dismiss)

        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasHorizontalScroller = false
        scroll.scrollerStyle = .overlay
        scroll.scrollerKnobStyle = .light
        scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = .none
        textView.isEditable = false
        textView.isSelectable = false
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.textContainer?.widthTracksTextView = true
        scroll.documentView = textView
        content.addSubview(scroll)

        resolvePalette()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        restyle()
    }

    /// Picks the skin, size and whether the card is folded into a pill. Takes effect at the next `render`.
    func configure(
        style: CardStyle, scale: PillScale, embedded: Bool, readout: PillReadoutColour = .default, backing: CGFloat = 2
    ) {
        self.backing = backing
        self.style = style
        pillScale = scale
        self.embedded = embedded
        hifiReadout = readout
        // Each size has its own art, so a change of size takes a new window.
        if style == .hifi, hifi?.assets.size != scale {
            // With no art for this size the old window goes too, and the Classic card draws.
            hifi?.removeFromSuperview()
            hifi = nil
            if let assets = hifiAssets(scale) {
                let window = HiFiCardView(assets: assets)
                window.onAction = { [weak self] in self?.onAction?($0) }
                window.onDismiss = { [weak self] in self?.onDismiss?() }
                content.addSubview(window)
                hifi = window
            }
        }
        resolvePalette()
    }

    /// Samples the wallpaper under the card once and decides the Glass card's material again. Runs when the card shows.
    func refreshBackdrop() {
        guard style == .glass else { return }
        backdrop = environment.backdrop(self)
        restyle()
    }

    private func resolvePalette() {
        glassDecision =
            style == .glass && !embedded
            ? GlassPillPolicy.decide(
                materialAvailable: environment.materialAvailable(), reduceTransparency: environment.reduceTransparency(),
                backdrop: backdrop
            )
            : .solid(.materialUnavailable)
        palette = CardPalette.resolve(style: style, dark: isDark, glass: glassDecision)
    }

    private func restyle() {
        resolvePalette()
        if let state { render(state, typography: typography) }
    }

    /// Where a control's middle is, in this view's coordinates. For the click test.
    func center(of action: CardAction) -> CGPoint? {
        if showsHiFi, let view = hifi?.buttonViews[action] { return convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), from: view) }
        guard let view = buttons.first(where: { $0.action == action })?.view else { return nil }
        return convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), from: view)
    }

    var dismissCenter: CGPoint {
        if showsHiFi, let view = hifi?.closeView { return convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), from: view) }
        return convert(CGPoint(x: dismiss.bounds.midX, y: dismiss.bounds.midY), from: dismiss)
    }

    /// Every button's frame, in this view's coordinates, for hit tests.
    var buttonFrames: [CardAction: CGRect] {
        if showsHiFi, let hifi { return Dictionary(uniqueKeysWithValues: hifi.buttonViews.map { ($0.key, convert($0.value.bounds, from: $0.value)) }) }
        return Dictionary(uniqueKeysWithValues: buttons.map { ($0.action, convert($0.view.bounds, from: $0.view)) })
    }

    var dismissFrame: CGRect {
        if showsHiFi, let view = hifi?.closeView { return convert(view.bounds, from: view) }
        return convert(dismiss.bounds, from: dismiss)
    }

    /// Fills the card for `state` and returns the whole size the view needs: shadow margin included, unless embedded.
    @discardableResult
    func render(_ new: CardViewState, typography: Typography, countdownStart sharedStart: CFTimeInterval? = nil) -> CGSize {
        let isNewCard = state?.card != new.card || state?.presentation != new.presentation
        state = new
        self.typography = typography
        if isNewCard { countdownStart = new.card.countdown == nil ? nil : (sharedStart ?? CACurrentMediaTime()) }
        let card = new.card
        let k = self.k
        hifiCanDraw = hifi.map { HiFiCardView.canRender(new.card, assets: $0.assets) } ?? true
        for view in [header, detail] { view.isHidden = showsHiFi }
        dismiss.isHidden = showsHiFi
        hifi?.isHidden = !showsHiFi
        if showsHiFi { return renderHiFi(new) }

        let metrics = CardLayout.Metrics(pillScale)
        let headerFont = typography.font(.header, size: metrics.titleSize)
        let bodyFont = typography.font(.body, size: metrics.textSize)
        let buttonFont = typography.font(.button, size: metrics.buttonSize)
        let numericFont = typography.font(.numeric, size: metrics.buttonSize - 1)
        let isError = card.tone == .alert
        let lines = card.header.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        let title = lines.first ?? ""
        let second = lines.dropFirst().joined(separator: "\n")

        func paragraph(_ font: NSFont, line: CGFloat) -> NSParagraphStyle {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byWordWrapping
            style.lineSpacing = max(0, line - Typography.lineHeight(font))
            return style
        }
        func string(_ text: String, font: NSFont, color: NSColor, line: CGFloat) -> NSAttributedString {
            NSAttributedString(
                string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph(font, line: line)])
        }
        let titleString = string(title, font: headerFont, color: isError ? palette.warn : palette.ink, line: metrics.row)
        header.attributedStringValue = titleString
        header.setAccessibilityLabel(DeliveryCard.spoken(title))
        let titleWidth = metrics.titleWidth(isError: isError)
        let titleSize = Self.layout(titleString, width: titleWidth)
        let detailString = string(second, font: bodyFont, color: palette.detail, line: metrics.line)
        detail.attributedStringValue = detailString
        detail.setAccessibilityLabel(DeliveryCard.spoken(second))
        detail.isHidden = second.isEmpty
        let detailHeight = second.isEmpty ? nil : Self.layout(detailString, width: metrics.contentWidth).height

        var transcriptString: NSAttributedString?
        if let text = card.shownTranscript {
            transcriptString = string(text, font: bodyFont, color: palette.body, line: metrics.line)
        } else if let pair = card.pair {
            transcriptString = Self.pairString(pair, palette: palette, bodyFont: bodyFont, emphasis: buttonFont, style: paragraph(bodyFont, line: metrics.line))
        }
        let transcriptHeight = transcriptString.map { Self.layout($0, width: metrics.contentWidth).height }
        let lineHeight = max(metrics.line, Typography.lineHeight(bodyFont))

        // Every label a button can show, so its width holds still while the label changes.
        var labels: [CardAction: [NSAttributedString]] = [:]
        for action in card.actions {
            labels[action] = Self.labels(for: action, in: new, primary: card.actions.first == action, palette: palette, buttonFont: buttonFont, numericFont: numericFont, remaining: card.countdown)
        }
        let layout = CardLayout.make(
            .init(
                titleTextHeight: titleSize.height, detailTextHeight: detailHeight,
                transcriptTextHeight: transcriptHeight, transcriptLineHeight: lineHeight,
                buttonLabelWidths: card.actions.map { action in (labels[action] ?? []).map { $0.size().width }.max() ?? 0 },
                isError: isError, hasCountdown: card.countdown != nil, merged: embedded, maxHeight: maxFaceHeight
            ), scale: pillScale, backing: backing)
        frames = layout

        let margin = embedded ? 0 : CardLayout.shadowMargin * k
        let panelSize = CGSize(width: layout.size.width + 2 * margin, height: layout.size.height + 2 * margin)
        setFrameSize(panelSize)
        let face = CGRect(x: margin, y: margin, width: layout.size.width, height: layout.size.height)
        let radius = metrics.radius
        let material = glassDecision.usesMaterial
        let sh = metrics.shadow
        withoutActions {
            shadows.frame = CGRect(origin: .zero, size: panelSize)
            shadows.isHidden = embedded
            for (shadow, drop, blur) in [(ambient, 4 * sh, 6 * sh), (contact, 0.8 * sh, sh)] {
                shadow.frame = face
                shadow.cornerRadius = radius
                shadow.shadowRadius = blur
                shadow.shadowOffset = CGSize(width: 0, height: -drop)
                shadow.backgroundColor = material ? NSColor.clear.cgColor : palette.shadowFill.cgColor
                // An explicit path, so the glass card (clear background) still casts its shadow.
                shadow.shadowPath = CGPath(roundedRect: CGRect(origin: .zero, size: face.size), cornerWidth: radius, cornerHeight: radius, transform: nil)
            }
            if material {
                // Keep the shadow outside the card, so it doesn't darken the glass from behind.
                let mask = CAShapeLayer()
                mask.fillRule = .evenOdd
                let path = CGMutablePath()
                path.addRect(shadows.bounds)
                path.addRoundedRect(in: face, cornerWidth: radius, cornerHeight: radius)
                mask.path = path
                shadows.mask = mask
            } else {
                shadows.mask = nil
            }
            body.frame = face
            body.isHidden = embedded
            body.cornerRadius = radius
            body.backgroundColor = palette.bodyFill?.cgColor ?? NSColor.clear.cgColor
            body.borderWidth = palette.border == nil ? 0 : 1
            body.borderColor = palette.border?.cgColor
        }
        content.frame = face
        glass.isHidden = !material || embedded
        if material {
            glass.frame = face
            glass.cornerRadius = radius
            if case .glass(.clear) = glassDecision {
                glass.style = .clear
                glass.tintColor = NSColor.white.withAlphaComponent(0.12)
            } else {
                glass.style = .regular
                glass.tintColor = NSColor(srgbRed: 18 / 255, green: 18 / 255, blue: 22 / 255, alpha: 0.55)
            }
        }

        func field(_ rect: CGRect) -> CGRect { rect.insetBy(dx: -Self.fieldInset, dy: 0) }
        header.frame = field(layout.header)
        if let rect = layout.detail { detail.frame = field(rect) }
        warning.isHidden = !isError
        if isError {
            warning.color = palette.warn
            warning.hole = palette.markHole
            warning.size = metrics.markSize
            let side = metrics.markSize + 6
            // After the last line of the title, level with it.
            let x = layout.header.minX + titleSize.lastLine.width + metrics.markSize * 17 / 16
            let y = layout.header.minY + titleSize.lastLine.midY
            warning.frame = CGRect(x: x - side / 2, y: y - side / 2, width: side, height: side)
        }
        dismiss.frame = layout.dismiss
        dismiss.palette = palette
        dismiss.metrics = metrics
        ring.isHidden = layout.ring == nil
        if let rect = layout.ring {
            ring.frame = rect
            ring.radius = metrics.dismiss / 2 + 2
            ring.lineWidth = metrics.ringWidth
            ring.color = palette.accent(for: card.tone)
            ring.track = palette.ink
        }

        if let transcript = layout.transcript, let transcriptString {
            scroll.isHidden = false
            scroll.frame = transcript
            scroll.hasVerticalScroller = layout.transcriptScrolls
            textView.frame = CGRect(x: 0, y: 0, width: transcript.width, height: transcriptHeight ?? transcript.height)
            textView.textStorage?.setAttributedString(transcriptString)
            if isNewCard { scroll.contentView.scroll(to: .zero) }
        } else {
            scroll.isHidden = true
        }

        let previousButtons = isNewCard ? [] : buttons
        var nextButtons: [(action: CardAction, view: CardButtonView)] = []
        for (index, action) in card.actions.enumerated() where index < layout.buttons.count {
            let view = previousButtons.first(where: { $0.action == action })?.view ?? CardButtonView(frame: .zero)
            view.frame = layout.buttons[index]
            view.palette = palette
            view.metrics = metrics
            view.isPrimary = index == 0
            view.isActive = !new.copied
            view.label = Self.labels(for: action, in: new, primary: index == 0, palette: palette, buttonFont: buttonFont, numericFont: numericFont, remaining: remaining)[0]
            view.onClick = { [weak self] in self?.onAction?(action) }
            if view.superview !== content { content.addSubview(view) }
            nextButtons.append((action, view))
        }
        for entry in buttons where !nextButtons.contains(where: { $0.view === entry.view }) { entry.view.removeFromSuperview() }
        buttons = nextButtons

        tick()
        needsDisplay = true
        return panelSize
    }

    /// The Hi-Fi window as the card: the classic pieces step aside, the shadow and size stay the card's own.
    private func renderHiFi(_ new: CardViewState) -> CGSize {
        guard let hifi else { return .zero }
        let k = self.k
        let size = hifi.render(new, readout: hifiReadout, remaining: remaining, fraction: countdownFraction)
        frames = nil
        let margin = CardLayout.shadowMargin * k
        let panelSize = CGSize(width: size.width + 2 * margin, height: size.height + 2 * margin)
        setFrameSize(panelSize)
        let face = CGRect(x: margin, y: margin, width: size.width, height: size.height)
        withoutActions {
            shadows.frame = CGRect(origin: .zero, size: panelSize)
            shadows.isHidden = false
            shadows.mask = nil
            for (shadow, drop, blur) in [(ambient, 4 * k, 6 * k), (contact, 0.8 * k, 1 * k)] {
                shadow.frame = face
                shadow.cornerRadius = 3 * k
                shadow.shadowRadius = blur
                shadow.shadowOffset = CGSize(width: 0, height: -drop)
                shadow.backgroundColor = NSColor(hex: 0x050506).cgColor
            }
            body.isHidden = true
            scroll.isHidden = true
        }
        glass.isHidden = true
        warning.isHidden = true
        ring.isHidden = true
        content.frame = face
        hifi.frame = CGRect(origin: .zero, size: size)
        for entry in buttons { entry.view.removeFromSuperview() }
        buttons = []
        needsDisplay = true
        return panelSize
    }

    /// The countdown's fill now, nil without a countdown. Under Reduce Motion it steps once a second.
    private var countdownFraction: CGFloat? {
        guard let total = state?.card.countdown, let remaining else { return nil }
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        return CardLayout.countdownFraction(remaining: reduce ? ceil(remaining) : remaining, total: total)
    }

    private var remaining: TimeInterval? {
        guard let total = state?.card.countdown, let start = countdownStart else { return nil }
        return max(0, total - (CACurrentMediaTime() - start))
    }

    /// What the pill's readout row shows for the card now. Nil when no card is rendered.
    var readout: CardReadout? {
        guard let card = state?.card else { return nil }
        let label = card.countdown == nil && card.shownTranscript != nil ? "SAFE" : ""
        return CardReadout(label: label, tone: card.tone)
    }

    /// Re-draws the Undo countdown: the ring, and the seconds on the button.
    func tick() {
        if showsHiFi {
            hifi?.tick(remaining: remaining, fraction: countdownFraction)
            return
        }
        guard let state, frames != nil, let remaining else { return }
        if !state.copied {
            let metrics = CardLayout.Metrics(pillScale)
            for entry in buttons where entry.action == .undo {
                entry.view.label =
                    Self.labels(
                        for: .undo, in: state, primary: state.card.actions.first == .undo, palette: palette,
                        buttonFont: typography.font(.button, size: metrics.buttonSize),
                        numericFont: typography.font(.numeric, size: metrics.buttonSize - 1),
                        remaining: remaining
                    )[0]
                entry.view.needsDisplay = true
            }
        }
        ring.fraction = countdownFraction ?? 0
    }

    private func withoutActions(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    /// The label to show first, then every other the button might show (for sizing).
    private static func labels(
        for action: CardAction, in state: CardViewState, primary: Bool, palette: CardPalette, buttonFont: NSFont, numericFont: NSFont,
        remaining: TimeInterval?
    ) -> [NSAttributedString] {
        func text(_ string: String, color: NSColor) -> NSAttributedString {
            NSAttributedString(string: string, attributes: [.font: buttonFont, .foregroundColor: color])
        }
        let color = primary ? palette.primaryText : palette.secondaryText
        if state.copied && action == .copy { return [text("Copied", color: color)] }
        if state.copied && action == .save { return [text("Saved", color: color)] }
        if state.copied && action == .forget { return [text("Forgotten", color: color)] }
        switch action {
        case .undo:
            func undo(_ seconds: String) -> NSAttributedString {
                let label = NSMutableAttributedString(string: "Undo ", attributes: [.font: buttonFont, .foregroundColor: color])
                label.append(NSAttributedString(string: seconds, attributes: [.font: numericFont, .foregroundColor: color]))
                return label
            }
            let total = state.card.countdown ?? DeliveryCard.undoWindow
            return [undo(CardLayout.countdownLabel(remaining: remaining ?? total)), undo(CardLayout.countdownLabel(remaining: total))]
        case .copy:
            return [text("Copy", color: color), text("Copied", color: color)]
        case .insert:
            return [text("Insert", color: color)]
        case .save:
            return [text("Save", color: color), text("Saved", color: color)]
        case .forget:
            return [text("Forget", color: color), text("Forgotten", color: color)]
        case .notNow:
            return [text("Not now", color: color)]
        case .keep:
            return [text("Keep", color: color)]
        case .recover:
            return [text("Recover", color: color)]
        case .discard:
            return [text("Discard", color: color)]
        case .openSoundSettings:
            return [text("Sound settings", color: color)]
        }
    }

    /// `heard → corrected` in the body face, the corrected form in the button face's heavier weight.
    private static func pairString(_ pair: SpellingPair, palette: CardPalette, bodyFont: NSFont, emphasis: NSFont, style: NSParagraphStyle) -> NSAttributedString {
        let plain: [NSAttributedString.Key: Any] = [.font: bodyFont, .foregroundColor: palette.body, .paragraphStyle: style]
        let bold = NSFont(descriptor: emphasis.fontDescriptor, size: bodyFont.pointSize) ?? bodyFont
        let result = NSMutableAttributedString(string: "\(pair.heard) \u{2192} ", attributes: plain)
        result.append(
            NSAttributedString(
                string: pair.corrected,
                attributes: [
                    .font: bold, .foregroundColor: palette.emphasis, .paragraphStyle: style,
                ]))
        return result
    }

    /// The height `string` takes at `width`, and where its last line sits.
    private static func layout(_ string: NSAttributedString, width: CGFloat) -> (height: CGFloat, lastLine: CGRect) {
        let storage = NSTextStorage(attributedString: string)
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        let manager = NSLayoutManager()
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        let glyphs = manager.numberOfGlyphs
        let used = glyphs == 0 ? .zero : manager.lineFragmentUsedRect(forGlyphAt: glyphs - 1, effectiveRange: nil)
        let font = string.length == 0 ? nil : string.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let lastLine = CGRect(x: 0, y: used.minY, width: ceil(used.width), height: font.map { Typography.lineHeight($0) } ?? used.height)
        return (ceil(manager.usedRect(for: container).height), lastLine)
    }
}

/// A plain flipped container, so the card's content lays out from its top left.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
