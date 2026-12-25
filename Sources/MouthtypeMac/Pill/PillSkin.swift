import AppKit

/// Actions available on the pill while recording or processing.
enum PillControl: Hashable, Sendable {
    case cancel, stop, pause
    /// The whole pill, clickable only while a take is processing.
    case pill
}

enum PillSkinKind: String, CaseIterable, Sendable {
    case classic, glass, matrix, minimal, hifi, notch

    static let `default` = PillSkinKind.classic

    var title: String {
        switch self {
        case .classic: "Classic"
        case .glass: "Glass"
        case .matrix: "Matrix"
        case .minimal: "Minimal"
        case .hifi: "Hi-Fi"
        case .notch: "Notch"
        }
    }

    /// The pill's height at Small (1x) size, for placing a card above it.
    @MainActor var pillHeight: CGFloat {
        switch self {
        case .classic, .glass: ClassicPillLayout.height
        case .matrix, .minimal: MatrixPillLayout.height
        case .hifi: HiFiPillView.artSize.height
        case .notch: NotchPillLayout.restingHeight(NotchGeometry.virtual)
        }
    }

    /// What the size setting resolves to for this skin. The notch pill matches the hardware, so it is always the 1x Small.
    func scale(for size: PillSize, visibleWidth: CGFloat) -> PillScale {
        self == .notch ? .small : size.resolved(visibleWidth: visibleWidth)
    }

    /// The multiple this skin's pill is really drawn at on a display of `backing` pixels per point: Hi-Fi is pixel art, so
    /// it only takes a scale that gives every art pixel a whole number of device pixels.
    func drawFactor(_ scale: PillScale, backing: CGFloat) -> CGFloat {
        self == .hifi ? scale.artFactor(backing: backing) : scale.factor
    }
}

/// Builds the skin for a kind, shared by the live pill, the Settings preview and the tests.
@MainActor
enum PillSkinFactory {
    static func make(
        _ kind: PillSkinKind, frame: NSRect, scale: PillScale, readout: PillReadoutColour = .default,
        glassEnvironment: GlassPillEnvironment = .system, backing: CGFloat? = nil
    ) throws -> any PillSkinView {
        switch kind {
        case .classic: return ClassicPillView(frame: frame, size: scale)
        case .glass: return GlassPillView(frame: frame, size: scale, environment: glassEnvironment)
        case .matrix: return MatrixPillView(frame: frame, size: scale)
        case .minimal: return MinimalPillView(frame: frame, size: scale)
        case .hifi:
            return HiFiPillView(
                frame: frame, assets: try PillAssets.loadHiFi(), size: scale, readout: readout,
                backing: backing ?? NSScreen.main?.backingScaleFactor ?? 2)
        case .notch: return NotchPillView(frame: frame, size: scale)
        }
    }
}

enum PillSkinPreference {
    static let key = "pillSkin"

    static func current(_ defaults: UserDefaults = .standard) -> PillSkinKind {
        defaults.string(forKey: key).flatMap(PillSkinKind.init(rawValue:)) ?? .default
    }

    static func set(_ kind: PillSkinKind, in defaults: UserDefaults = .standard) {
        defaults.set(kind.rawValue, forKey: key)
    }
}

/// The Hi-Fi pill's readout colour: the meter segments, the timer and the message text. Amber is the art as drawn;
/// the others retint those layers from the board's palette. The REC lamp and caps keep their own colours, and error text keeps its red except on Red, where it takes the cool-white ink.
enum PillReadoutColour: String, CaseIterable, Sendable {
    case amber, coolWhite, red

    static let `default` = PillReadoutColour.amber

    var title: String {
        switch self {
        case .amber: "Amber"
        case .coolWhite: "Cool white"
        case .red: "Red"
        }
    }

    /// The dot beside the name in Settings.
    var swatchHex: String {
        switch self {
        case .amber: "#ffb02e"
        case .coolWhite: "#e8f1ff"
        case .red: "#ff3d32"
        }
    }

    struct Palette: Equatable, Sendable {
        var normal: String, hot: String, peak: String, text: String
        /// The error message colour. Red readouts would hide it, so they take the cool-white ink instead.
        var error: String

        func tier(_ name: String) -> CGColor {
            switch name {
            case "hot": PillLayout.color(hex: hot)
            case "peak": PillLayout.color(hex: peak)
            default: PillLayout.color(hex: normal)
            }
        }
    }

    /// `base` is the layout's own (amber) colours.
    func palette(base: PillLayout.Colors) -> Palette {
        switch self {
        case .amber: Palette(normal: base.segmentNormal, hot: base.segmentHot, peak: base.segmentPeak, text: base.text, error: base.error)
        case .coolWhite: Palette(normal: "#e8f1ff", hot: "#9cc0ff", peak: "#ffffff", text: "#e8f1ff", error: base.error)
        case .red: Palette(normal: "#ff3d32", hot: "#ff8a7d", peak: "#ffd9d4", text: "#ff3d32", error: "#e8f1ff")
        }
    }
}

enum PillReadoutPreference {
    static let key = "pillReadoutColour"

    static func current(_ defaults: UserDefaults = .standard) -> PillReadoutColour {
        defaults.string(forKey: key).flatMap(PillReadoutColour.init(rawValue:)) ?? .default
    }

    static func set(_ colour: PillReadoutColour, in defaults: UserDefaults = .standard) {
        defaults.set(colour.rawValue, forKey: key)
    }
}

/// The size setting. Automatic is decided each time the pill shows, from the screen it lands on.
enum PillSize: String, CaseIterable, Sendable {
    case automatic, small, standard, large

    static let `default` = PillSize.automatic
    /// A visible frame at least this wide (in points) gets the large pill under Automatic.
    static let largeScreenWidth: CGFloat = 2000

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .small: "Small"
        case .standard: "Standard"
        case .large: "Large"
        }
    }

    func resolved(visibleWidth: CGFloat) -> PillScale {
        switch self {
        case .small: .small
        case .standard: .standard
        case .large: .large
        case .automatic: visibleWidth >= Self.largeScreenWidth ? .large : .standard
        }
    }
}

/// What a size setting resolves to: the multiple every length in the pill is drawn at.
enum PillScale: Sendable {
    case small, standard, large

    var factor: CGFloat {
        switch self {
        case .small: 1
        case .standard: 1.5
        case .large: 2
        }
    }

    /// The multiple pixel art is magnified by on a display of `backing` pixels per point: the factor when that makes every
    /// art pixel a whole number of device pixels, else the whole number below it.
    func artFactor(backing: CGFloat) -> CGFloat {
        let pixels = factor * backing
        return pixels == pixels.rounded() ? factor : factor.rounded(.down)
    }

    /// The setting that picks this scale outright.
    var size: PillSize {
        switch self {
        case .small: .small
        case .standard: .standard
        case .large: .large
        }
    }
}

enum PillSizePreference {
    static let key = "pillSize"
    /// The Hi-Fi only setting this replaced: 1 standard, 2 large.
    static let legacyKey = "hiFiPillSize"

    static func current(_ defaults: UserDefaults = .standard) -> PillSize {
        migrateLegacy(defaults)
        return defaults.string(forKey: key).flatMap(PillSize.init(rawValue:)) ?? .default
    }

    static func set(_ size: PillSize, in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: legacyKey)
        defaults.set(size.rawValue, forKey: key)
    }

    /// A saved Hi-Fi size of 1 stays Standard and 2 becomes the large pill; anything else becomes Automatic. The old
    /// key goes either way, and a choice already made under the new key is left alone.
    static func migrateLegacy(_ defaults: UserDefaults) {
        guard defaults.object(forKey: legacyKey) != nil else { return }
        if defaults.object(forKey: key) == nil {
            let migrated: PillSize
            switch defaults.integer(forKey: legacyKey) {
            case 1: migrated = .standard
            case 2: migrated = .large
            default: migrated = .automatic
            }
            defaults.set(migrated.rawValue, forKey: key)
        }
        defaults.removeObject(forKey: legacyKey)
    }
}

/// Which edge of the screen the pill sits at, top centre or bottom centre. Bottom is how it has always sat.
enum PillPosition: String, CaseIterable, Sendable {
    case bottom, top

    static let `default` = PillPosition.bottom

    var title: String {
        switch self {
        case .bottom: "Bottom"
        case .top: "Top"
        }
    }

    var anchor: PillAnchor {
        switch self {
        case .bottom: .bottom
        case .top: .top
        }
    }
}

/// The edge of its panel a skin hangs its capsule from. Messages grow away from it: upward from the bottom edge,
/// downward from the top one.
enum PillAnchor: Sendable {
    case bottom, top

    /// +1 when the pill's appear travel starts below its resting place and -1 when it starts above, so it moves in from
    /// the edge it sits on.
    var travelSign: CGFloat { self == .bottom ? 1 : -1 }

    /// The y of a capsule `height` tall inside a view `viewHeight` tall, `margin` in from this anchor's edge.
    func capsuleY(height: CGFloat, viewHeight: CGFloat, margin: CGFloat) -> CGFloat {
        switch self {
        case .bottom: margin
        case .top: viewHeight - margin - height
        }
    }
}

enum PillPositionPreference {
    static let key = "pillPosition"

    static func current(_ defaults: UserDefaults = .standard) -> PillPosition {
        defaults.string(forKey: key).flatMap(PillPosition.init(rawValue:)) ?? .default
    }

    static func set(_ position: PillPosition, in defaults: UserDefaults = .standard) {
        defaults.set(position.rawValue, forKey: key)
    }
}

/// Where the pill sits in its panel. Both skins draw inside the same fixed panel, anchored on its bottom margin, so
/// switching skins never moves or resizes the window.
enum PillGeometry {
    static let horizontalMargin: CGFloat = 24
    static let verticalMargin: CGFloat = 20
    /// Tall enough for a message wrapped onto many lines; the panel is click-through, so spare room costs nothing.
    static let maxPillSize = CGSize(width: ClassicPillLayout.messageCap, height: 160)
    /// The panel at the 1x Small size.
    static let panelSize = panelSize(for: .small)

    /// The panel for a skin: the notch pill's is fixed, the others grow with the pill.
    static func panelSize(for kind: PillSkinKind, scale: PillScale) -> CGSize {
        kind == .notch ? NotchPillLayout.panelSize : panelSize(for: scale)
    }

    /// The panel grows with the pill, so a large message has the same room a small one does.
    static func panelSize(for scale: PillScale) -> CGSize {
        CGSize(
            width: maxPillSize.width * scale.factor + 2 * horizontalMargin,
            height: maxPillSize.height * scale.factor + 2 * verticalMargin
        )
    }
}

/// Hit-testing for the two controls, pure so both skins share it.
enum PillHit {
    /// The smallest click target, whatever the drawn control measures.
    static let minTarget: CGFloat = 24

    /// `drawn` grown about its centre to at least `minTarget` square.
    static func target(for drawn: CGRect) -> CGRect {
        let width = max(drawn.width, minTarget)
        let height = max(drawn.height, minTarget)
        return CGRect(x: drawn.midX - width / 2, y: drawn.midY - height / 2, width: width, height: height)
    }

    /// The control under `point`. Padded targets can overlap (the hi-fi caps are 3 pt apart), so the nearer centre wins.
    static func control(at point: CGPoint, frames: [PillControl: CGRect]) -> PillControl? {
        frames
            .filter { target(for: $0.value).contains(point) }
            .min { distance(point, $0.value) < distance(point, $1.value) }?
            .key
    }

    private static func distance(_ point: CGPoint, _ frame: CGRect) -> CGFloat {
        hypot(point.x - frame.midX, point.y - frame.midY)
    }
}

/// What a look has to do to be the pill. The controller owns state, timing and placement; a skin only draws.
@MainActor
protocol PillSkinView: NSView {
    /// The edge the capsule hangs from. Set before the pill shows; the skin lays itself out again at once.
    var anchor: PillAnchor { get set }
    var isLocked: Bool { get }
    /// How far the current message has to scroll, 0 when it sits still.
    var messageScrollDistance: Int { get }
    /// Drawn frames of the controls in this view's coordinates; empty unless a locked recording is showing.
    var controlFrames: [PillControl: CGRect] { get }
    /// The pill's own capsule in this view's coordinates, which a click cancels while a take is processing.
    var bodyFrame: CGRect { get }
    /// The capsule the current message is laid out in, zero for a skin whose pill doesn't change size with its text.
    var messageSize: CGSize { get }

    func showRecording(locked: Bool)
    /// Takes the recording marks down (lamp, REC, a running clock) while a take is paused. It only holds for the recording
    /// on screen: processing, a message and the next take clear it.
    func setPaused(_ paused: Bool)
    func beginProcessing()
    /// `overRecording` keeps the recording's lock look underneath, for a notice that gives way to it again.
    func showMessage(_ message: PillMessage, overRecording: Bool)
    /// The text font setting changed. Skins that draw bitmap text ignore it.
    func applyTypography(_ typography: Typography)
    /// Each frame while recording: the smoothed 0...1 level of every bar.
    func showFractions(_ fractions: [Float])
    /// Each frame while processing.
    func updateProcessing(time: TimeInterval)
    /// Seconds into the recording, nil outside one.
    func setElapsed(_ seconds: TimeInterval?)
    /// Where the clock is drawn, in this view's coordinates, and how wide its text is. Nil while no clock shows.
    var clockFit: (frame: CGRect, textWidth: CGFloat)? { get }
    func setMessageOffset(_ offset: Int)
    func setHovered(_ control: PillControl?)
    func setPressed(_ control: PillControl?)
    func appear(reduceMotion: Bool)
    func disappear(reduceMotion: Bool, completion: @escaping @MainActor () -> Void)
    /// Draws the pill into `context` in this view's coordinates without a window, for the Settings preview and tests.
    func renderOffscreen(in context: CGContext)

    /// True for a skin whose pill grows upward into the delivery card (Matrix and Minimal), so there is no second panel.
    var growsIntoCard: Bool { get }
    /// The grown capsule in this view's coordinates, nil while it is a plain pill.
    var grownFrame: CGRect? { get }
    /// Where the card's content sits while grown, in this view's coordinates.
    var cardFrame: CGRect? { get }
    /// Grows to hold a card `width` by `height` above the pill's row. `showReadout` puts the card's readout in the row.
    func growCard(width: CGFloat, height: CGFloat, readout: CardReadout, showReadout: Bool)
    func updateCardReadout(_ readout: CardReadout)
    func showCardReadout(_ readout: CardReadout)
    func shrinkCard()
}

extension PillSkinView {
    var messageSize: CGSize { .zero }
    /// Classic and Glass draw no recording mark, so a pause has nothing to change.
    func setPaused(_ paused: Bool) {}
    var clockFit: (frame: CGRect, textWidth: CGFloat)? { nil }

    func renderOffscreen(in context: CGContext) { layer?.render(in: context) }

    var growsIntoCard: Bool { false }
    var grownFrame: CGRect? { nil }
    var cardFrame: CGRect? { nil }
    func growCard(width: CGFloat, height: CGFloat, readout: CardReadout, showReadout: Bool) {}
    func updateCardReadout(_ readout: CardReadout) {}
    func showCardReadout(_ readout: CardReadout) {}
    func shrinkCard() {}
}

/// The panel's content view: holds the skin and takes the click on a control. It only answers hit tests over a
/// control, and the controller only lets the panel see the mouse while the pointer is over one.
@MainActor
final class PillHostView: NSView {
    let pauseButton = PillPauseButton(frame: .zero)
    var controlAt: (CGPoint) -> PillControl? = { _ in nil }
    /// The delivery card folded into the pill, which takes clicks over its own frame.
    weak var cardView: NSView?
    var onPress: (PillControl?) -> Void = { _ in }
    var onActivate: (PillControl) -> Void = { _ in }
    private var pressed: PillControl?

    override var acceptsFirstResponder: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        if !pauseButton.isHidden, pauseButton.frame.contains(local) { return pauseButton }
        if let cardView, !cardView.isHidden, cardView.frame.contains(local) { return super.hitTest(point) }
        return controlAt(local) == nil ? nil : self
    }

    override func mouseDown(with event: NSEvent) {
        pressed = controlAt(convert(event.locationInWindow, from: nil))
        onPress(pressed)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pressed else { return }
        let over = controlAt(convert(event.locationInWindow, from: nil)) == pressed
        onPress(over ? pressed : nil)
    }

    override func mouseUp(with event: NSEvent) {
        guard let pressed else { return }
        self.pressed = nil
        let over = controlAt(convert(event.locationInWindow, from: nil)) == pressed
        onPress(nil)
        if over { onActivate(pressed) }
    }

    func skinReplaced() { pressed = nil }
}
