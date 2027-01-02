// Panel set-up adapted from Parrot (https://github.com/humanitas-labs/parrot, 0eb4708), MIT License, Copyright (c) 2026 Humanitas Labs.
import AppKit
import QuartzCore

/// A borderless panel that never takes focus, so showing it cannot pull the app forward or move the caret.
final class PillPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// True while the notch pill is up: its panel sits flush with the top of the screen, in the menu bar band, and AppKit
    /// must not push it below the menu bar.
    var allowsTopFlush = false

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        allowsTopFlush ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }
}

/// The floating pill, in whichever skin is selected: a level meter while recording (with the cancel and stop
/// controls once hands-free locks), a travelling wave while processing, and one line of text for a message. The
/// panel is built once at init and only ordered in and out; the display link runs only while something on screen
/// moves, so nothing runs while idle. The panel is click-through except while locked and the pointer is over a
/// control.
@MainActor
final class PillController {
    enum State: Equatable {
        case hidden, recording, handsFree, processing, message(PillMessage)
    }

    static let pillPadding = PillGeometry.verticalMargin
    /// The Small-size panel; a bigger pill sits in a larger one, see `panelSize`.
    static let panelSize = PillGeometry.panelSize

    private(set) var state: State = .hidden
    let panel: PillPanel
    let previewView: PillPreviewView
    let host: PillHostView
    private(set) var skinKind: PillSkinKind
    private(set) var skin: any PillSkinView
    /// Where the pill sits on its screen, as of the last time it was down. A change waits for the next show, like size.
    private(set) var position: PillPosition
    /// What the size setting resolved to for the pill on screen or about to be.
    private(set) var pillScale: PillScale
    var panelSize: CGSize { PillGeometry.panelSize(for: skinKind, scale: pillScale) }
    /// Where the pill really sits: the notch pill is always at the top, whatever the position setting says.
    var effectivePosition: PillPosition { Self.effectivePosition(skinKind, position) }

    static func effectivePosition(_ kind: PillSkinKind, _ position: PillPosition) -> PillPosition {
        kind == .notch ? .top : position
    }

    /// Read once per frame while recording. `PillDemo` swaps it for a synthetic curve.
    var levelSource: @MainActor () -> LevelReading
    /// The loudest smoothed column, 0...1, once per frame while recording. The menu bar glyph follows it.
    var onLevel: (@MainActor (Float) -> Void)?
    /// A click on the cancel or stop control of a locked pill.
    var onControl: (@MainActor (PillControl) -> Void)?

    /// The screens and the pointer the pill is placed by. Tests replace them.
    var screensSource: @MainActor () -> [PillPlacement.Screen] = {
        NSScreen.screens.map { PillPlacement.Screen($0) }
    }
    var pointerSource: @MainActor () -> CGPoint = { NSEvent.mouseLocation }
    /// The display the pill on screen was placed on, so a pointer that wanders off doesn't take the card elsewhere.
    private var placedScreenID: UInt32?
    /// The system menu bar's height, for a notchless screen whose visible frame doesn't show it.
    var statusBarThickness: @MainActor () -> CGFloat = { NSStatusBar.system.thickness }

    private let defaults: UserDefaults
    private var pillSize: PillSize
    private var readout: PillReadoutColour
    private var pendingSkin: PillSkinKind?
    private var bars = BarModel()
    private var link: CADisplayLink?
    private var lastTimestamp: CFTimeInterval?
    private var processingStart: CFTimeInterval = 0
    private var processingCancellable = false
    /// The message on screen takes a click that cancels the take (the model-loading line).
    private var messageCancellable = false
    /// What a click on the notice on screen does.
    private var messageAction: (@MainActor () -> Void)?
    private var messageClickable: Bool { messageCancellable || messageAction != nil }
    /// When the current recording began; nil outside a recording and its notices.
    private var recordingStart: CFTimeInterval?
    private var pauseAvailable = false
    private var pausedAt: CFTimeInterval?

    func setRecordingPaused(_ paused: Bool?) {
        pauseAvailable = paused != nil
        if let paused { host.pauseButton.configure(paused: paused) }
        let now = CACurrentMediaTime()
        if paused == true, pausedAt == nil {
            pausedAt = now
            announcer.announce("Recording paused")
        } else if paused == false, let start = pausedAt {
            if let recordingStart {
                self.recordingStart = recordingStart + now - start
                announcer.announce("Recording resumed")
            }
            pausedAt = nil
        }
        applyPausedLook()
        layoutPauseButton()
    }

    /// `pausedAt` outlives the pause button: a take ending paused looks paused until the pill shows something else.
    private func applyPausedLook() { skin.setPaused(pausedAt != nil) }

    private func layoutPauseButton() {
        let button = host.pauseButton
        button.isHidden = !pauseAvailable || (state != .recording && state != .handsFree)
        guard !button.isHidden else { return }
        let frame = PillPauseButton.frame(beside: skin.bodyFrame, scale: pillScale.factor)
        if button.frame != frame { button.frame = frame }
    }

    private var messageStart: CFTimeInterval = 0
    /// Bumped by every state change, so a message timer or a hide completion only acts on its own state.
    private var generation = 0
    private var pressedControl: PillControl?
    /// Whether the primary mouse button is down. Tests replace it so a real held button can't change the result.
    var primaryButtonDown: () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }
    /// Where error messages are spoken for VoiceOver. A card's line never shows here; the card announces it with its header.
    var announcer: any Announcer = SystemAnnouncer()
    /// The delivery card folded into the pill (Matrix and Minimal), nil while the pill is a plain pill.
    private(set) var cardView: DeliveryCardView?
    private var cardReadout: CardReadout?
    /// Bumped by every grow and shrink, so a late fade or panel restore only acts on its own.
    private var growEpoch = 0
    /// How long the panel keeps its grown size after the card leaves, so the pill can animate back inside it.
    var cardSettle: TimeInterval = 0.4
    var isGrown: Bool { cardView != nil }

    init(level: @escaping @MainActor () -> LevelReading, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        levelSource = level
        skinKind = PillSkinPreference.current(defaults)
        pillSize = PillSizePreference.current(defaults)
        position = PillPositionPreference.current(defaults)
        readout = PillReadoutPreference.current(defaults)
        let screen = Self.pointerScreen()
        let scale = skinKind.scale(for: pillSize, visibleWidth: screen?.visibleFrame.width ?? 0)
        pillScale = scale
        skin = Self.makeSkin(skinKind, scale: scale, readout: readout)
        let panelSize = PillGeometry.panelSize(for: skinKind, scale: scale)
        host = PillHostView(frame: NSRect(origin: .zero, size: panelSize))
        previewView = PillPreviewView(
            frame: Self.previewFrame(panelSize: panelSize, scale: scale, position: Self.effectivePosition(skinKind, position)))
        panel = PillPanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.contentView = host
        host.wantsLayer = true
        host.controlAt = { [weak self] point in self?.control(at: point) }
        host.onPress = { [weak self] control in self?.press(control) }
        host.onActivate = { [weak self] control in self?.activate(control) }
        install(skin)
        GlassBackdropCache.shared.startObserving(defaults: defaults)
        host.addSubview(previewView)
        host.pauseButton.isHidden = true
        host.pauseButton.onToggle = { [weak self] in self?.onControl?(.pause) }
        host.addSubview(host.pauseButton)
        _ = NotificationCenter.default.addObserver(
            forName: Typography.didChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.skin.applyTypography(Typography.current())
                self?.previewView.applyTypography(Typography.current())
            }
        }
        // A display change (a monitor plugged in, a resolution or arrangement change, wake) can move the notch under a pill
        // that is up, so it is placed again.
        _ = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        }
    }

    /// Places a pill that is up again for the screens as they are now. A pill that is down is placed when it next shows.
    func screensChanged() {
        guard isShown else { return }
        guard isGrown else { return place(keepingScreen: true) }
        // A folded card stays put unless the display it was on has gone.
        guard let cardView, !screensSource().contains(where: { $0.id == placedScreenID }) else { return }
        place()
        growPanel(forFace: cardView.frame.size)
        placeCardView()
    }

    /// The live preview readout sits centred over the pill, higher by as much as the pill is taller than the Small one. A pill at the top of
    /// the screen has it the same distance under instead.
    static func previewFrame(panelSize: CGSize, scale: PillScale, position: PillPosition = .bottom) -> NSRect {
        let width = ClassicPillLayout.messageCap * scale.factor
        let height: CGFloat = 100
        let rise = 94 + ClassicPillLayout.height * (scale.factor - 1)
        return NSRect(
            x: ((panelSize.width - width) / 2).rounded(.down), y: position == .bottom ? rise : panelSize.height - rise - height,
            width: width, height: height
        )
    }

    private static func pointerScreen() -> PillPlacement.Screen? {
        let screens = NSScreen.screens.map { PillPlacement.Screen($0) }
        return PillPlacement.screen(pointer: NSEvent.mouseLocation, screens: screens)
    }

    /// A skin whose assets can't load (a Hi-Fi bundle missing its art) falls back to Classic rather than crashing the
    /// app on a hotkey press.
    static func makeSkin(
        _ kind: PillSkinKind, scale: PillScale, readout: PillReadoutColour = .default,
        factory: ((PillSkinKind, NSRect, PillScale, PillReadoutColour) throws -> any PillSkinView)? = nil
    ) -> any PillSkinView {
        let frame = NSRect(origin: .zero, size: PillGeometry.panelSize(for: kind, scale: scale))
        do {
            if let factory { return try factory(kind, frame, scale, readout) }
            return try PillSkinFactory.make(kind, frame: frame, scale: scale, readout: readout)
        } catch {
            Log.app.error("pill skin \(kind.rawValue, privacy: .public) unavailable, using Classic: \(String(describing: error), privacy: .public)")
            return ClassicPillView(frame: frame, size: scale)
        }
    }

    /// Slows every animation on the pill by `factor`, so a transition can be caught mid-way. Demo only.
    func slowAnimations(by factor: Float) {
        host.layer?.speed = 1 / max(1, factor)
    }

    private func install(_ new: any PillSkinView) {
        skin.removeFromSuperview()
        skin = new
        new.anchor = effectivePosition.anchor
        new.frame = host.bounds
        new.autoresizingMask = [.width, .height]
        new.applyTypography(Typography.current())
        host.addSubview(new, positioned: .below, relativeTo: previewView.superview == host ? previewView : nil)
        host.skinReplaced()
    }

    /// Switches skins at once when the pill is down, else at the next time it shows, so a recording is never
    /// redrawn under the user. A changed size setting is picked up the same way.
    func setSkin(_ kind: PillSkinKind) {
        pendingSkin = kind
        if !isShown { applyPendingSkin() }
    }

    /// Settles the skin and size for the screen the pill is about to appear on, rebuilding only when something
    /// differs from what is installed. Runs while the pill is hidden, never under a recording.
    private func applyPendingSkin() {
        let kind = pendingSkin ?? skinKind
        pendingSkin = nil
        pillSize = PillSizePreference.current(defaults)
        let screen = PillPlacement.screen(pointer: pointerSource(), screens: screensSource())
        let scale = kind.scale(for: pillSize, visibleWidth: screen?.visibleFrame.width ?? 0)
        let colour = PillReadoutPreference.current(defaults)
        let nextPosition = PillPositionPreference.current(defaults)
        let moved = nextPosition != position
        position = nextPosition
        guard kind != skinKind || scale != pillScale || (kind == .hifi && colour != readout) else {
            if moved {
                skin.anchor = effectivePosition.anchor
                previewView.frame = Self.previewFrame(panelSize: panelSize, scale: pillScale, position: effectivePosition)
            }
            return
        }
        readout = colour
        skinKind = kind
        pillScale = scale
        panel.setContentSize(panelSize)
        previewView.frame = Self.previewFrame(panelSize: panelSize, scale: scale, position: effectivePosition)
        install(Self.makeSkin(kind, scale: scale, readout: colour))
    }

    func showRecording() {
        enter(.recording)
        recordingStart = CACurrentMediaTime()
        pausedAt = nil
        skin.showRecording(locked: false)
        applyPausedLook()
        beginMeter()
    }

    /// The same meter with the lock look and, once clicked, the cancel and stop controls.
    func showHandsFree() {
        enter(.handsFree)
        if recordingStart == nil {
            recordingStart = CACurrentMediaTime()
            pausedAt = nil
        }
        skin.showRecording(locked: true)
        applyPausedLook()
        beginMeter()
    }

    /// One line over a hands-free recording, then back to the hands-free pill unless something else took over.
    func showHandsFreeNotice(_ text: String, duration: TimeInterval = 4) {
        guard state == .handsFree else { return }
        let message = PillMessage(text)
        enter(.message(message))
        presentMessage(message, overRecording: true, duration: duration) { [weak self] in self?.showHandsFree() }
    }

    func showPreview(_ text: String) {
        guard state == .recording || state == .handsFree else { return }
        previewView.update(text)
    }

    static let processingHelp = "Click to cancel this take"

    /// Only a cancellable take (one the dictation controller can actually stop) gets the click target and tooltip.
    func showProcessing(cancellable: Bool = false) {
        enter(.processing)
        processingCancellable = cancellable
        recordingStart = nil
        pausedAt = nil
        skin.beginProcessing()
        processingStart = CACurrentMediaTime()
        host.toolTip = cancellable ? Self.processingHelp : nil
        startLink()
        updateInteractivity(pointer: NSEvent.mouseLocation)
    }

    func showMessage(_ message: PillMessage, duration: TimeInterval = 2.5) {
        if message.isError { announcer.announce(message.spokenText) }
        enter(.message(message))
        recordingStart = nil
        pausedAt = nil
        presentMessage(message, overRecording: false, duration: duration) { [weak self] in self?.hide() }
    }

    /// A message over a take that is still processing: the same click-to-cancel target and tooltip as the processing pill.
    func showCancellableMessage(_ message: PillMessage, duration: TimeInterval) {
        showMessage(message, duration: duration)
        messageCancellable = true
        host.toolTip = Self.processingHelp
        startLink()
        updateInteractivity(pointer: NSEvent.mouseLocation)
    }

    /// A notice with the same click target as the model-loading line. The click runs `onClick` and puts the pill down.
    func showClickableMessage(_ message: PillMessage, duration: TimeInterval, onClick: @escaping @MainActor () -> Void) {
        showMessage(message, duration: duration)
        messageAction = onClick
        startLink()
        updateInteractivity(pointer: NSEvent.mouseLocation)
    }

    func showMessage(_ text: String, isError: Bool = false, duration: TimeInterval = 2.5) {
        showMessage(PillMessage(text, isError: isError), duration: duration)
    }

    func hide() {
        host.pauseButton.isHidden = true
        pausedAt = nil
        previewView.update("")
        if isGrown, let cardReadout {
            // The card outlives whatever the pill was doing: the pill goes back to being its readout row.
            generation += 1
            messageCancellable = false
            messageAction = nil
            state = .hidden
            recordingStart = nil
            skin.showCardReadout(cardReadout)
            placeCardView()
            startLink()
            refreshInteractivity()
            return
        }
        guard state != .hidden else { return }
        generation += 1
        messageCancellable = false
        messageAction = nil
        state = .hidden
        recordingStart = nil
        stopLink()
        endInteraction()
        let shown = generation
        skin.disappear(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) { [weak self] in
            guard let self, self.generation == shown else { return }
            self.panel.orderOut(nil)
        }
    }

    private var isShown: Bool { state != .hidden || isGrown }

    private func beginMeter() {
        layoutPauseButton()
        bars.reset()
        lastTimestamp = nil
        skin.showFractions(bars.step(reading: .silence, dt: 0))
        onLevel?(0)
        updateChrome(now: CACurrentMediaTime())
        startLink()
    }

    /// Timer and REC lamp, from the recording's own clock.
    func updateChrome(now: CFTimeInterval) {
        guard let start = recordingStart else { return }
        skin.setElapsed(max(0, (pausedAt ?? now) - start))
    }

    /// How long a message stays up: `duration`, or longer when scrolling through it takes longer.
    static func shownFor(_ duration: TimeInterval, distance: Int, window: Int, speed: Double, reduceMotion: Bool) -> TimeInterval {
        distance > 0 ? max(duration, Marquee.duration(distance: distance, window: window, speed: speed, reduceMotion: reduceMotion) + 0.3) : duration
    }

    /// Shows `message`, and runs `after` once it has been up for `duration`, or for as long as it takes to scroll through.
    private func presentMessage(
        _ message: PillMessage, overRecording: Bool, duration: TimeInterval?,
        then after: @escaping @MainActor () -> Void
    ) {
        skin.showMessage(message, overRecording: overRecording)
        placeCardView()
        messageStart = CACurrentMediaTime()
        let distance = skin.messageScrollDistance
        if distance > 0 || recordingStart != nil || isGrown { startLink() } else { stopLink() }
        guard let duration else { return }
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let shownFor = Self.shownFor(
            duration, distance: distance, window: skin.messageScrollPage, speed: skin.messageScrollSpeed, reduceMotion: reduce)
        let shown = generation
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(shownFor))
            guard let self, self.generation == shown else { return }
            after()
        }
    }

    /// Moves to `next`, placing and showing the panel unless it is already up.
    private func enter(_ next: State) {
        generation += 1
        messageCancellable = false
        messageAction = nil
        let wasShown = isShown
        state = next
        layoutPauseButton()
        if next != .recording && next != .handsFree { previewView.update("") }
        if next != .handsFree { endInteraction() }
        guard !wasShown else { return }
        applyPendingSkin()
        place()
        panel.orderFrontRegardless()
        skin.appear(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    /// `keepingScreen` places the pill on the display it began on, if that display is still there; a fresh show follows the
    /// pointer.
    private func place(keepingScreen: Bool = false) {
        let screens = screensSource()
        let preferred = keepingScreen ? placedScreenID : nil
        placedScreenID = PillPlacement.screen(pointer: pointerSource(), screens: screens, preferring: preferred)?.id
        panel.allowsTopFlush = skinKind == .notch
        if skinKind == .notch {
            // The notch pill hangs from the very top of the screen, and grows out of the notch of the screen it lands on.
            guard
                let placed = PillPlacement.notchOrigin(
                    pointer: pointerSource(), screens: screens, panelSize: panelSize, statusBarThickness: statusBarThickness(),
                    preferring: preferred)
            else { return }
            (skin as? NotchPillView)?.notch = placed.notch
            panel.setFrame(
                NSRect(origin: CGPoint(x: placed.origin.x.rounded(.down), y: placed.origin.y.rounded(.down)), size: panelSize),
                display: false)
            return
        }
        guard
            let origin = PillPlacement.origin(
                pointer: pointerSource(), screens: screens, panelSize: panelSize, pillPadding: Self.pillPadding, position: position,
                preferring: preferred
            )
        else { return }
        panel.setFrame(
            NSRect(origin: CGPoint(x: origin.x.rounded(.down), y: origin.y.rounded(.down)), size: panelSize), display: false
        )
    }

    /// A message that leaves by itself is on the pill. A click-to-cancel line is a take's status, not one of these.
    var hasTimedMessage: Bool {
        if case .message = state { return !messageCancellable }
        return false
    }

    /// Where the pill sits, or would if it showed now, for the card that goes above it. A card already up passes the
    /// display it is on as `keeping`, and stays there while that display is connected.
    func cardAnchor(keeping: UInt32? = nil) -> DeliveryCardController.Anchor? {
        // A pill that is down takes its pending skin and size first, so the card is drawn for the skin that will show.
        if !isShown { applyPendingSkin() }
        let pointer = pointerSource()
        let placements = screensSource()
        // A pill that is up stays on the display it began on, whatever the pointer does.
        let preferred = keeping ?? (isShown ? placedScreenID : nil)
        guard let screen = PillPlacement.screen(pointer: pointer, screens: placements, preferring: preferred) else { return nil }
        // A pill that is up, or holds a card, keeps the scale its skin was built at, on its own display. Anywhere else it
        // would show at the size that screen resolves to, which is what the card has to clear.
        let scale =
            isShown && screen.id == placedScreenID
            ? pillScale : skinKind.scale(for: PillSizePreference.current(defaults), visibleWidth: screen.visibleFrame.width)
        let size = PillGeometry.panelSize(for: skinKind, scale: scale)
        let origin: CGPoint
        let topPadding: CGFloat
        // A message with a detail line (or wrapped onto more) makes the capsule taller than its resting height, and the
        // card has to clear that.
        var pillHeight: CGFloat
        if skinKind == .notch {
            // The tab is flush with the top of its panel and as tall as the notch it hangs from.
            guard
                let placed = PillPlacement.notchOrigin(
                    pointer: pointer, screens: placements, panelSize: size, statusBarThickness: statusBarThickness(),
                    preferring: preferred)
            else { return nil }
            origin = placed.origin
            topPadding = 0
            pillHeight = NotchPillLayout.restingHeight(placed.notch)
        } else {
            guard
                let placed = PillPlacement.origin(
                    pointer: pointer, screens: placements, panelSize: size, pillPadding: Self.pillPadding, position: position,
                    preferring: preferred
                )
            else { return nil }
            origin = placed
            topPadding = Self.pillPadding
            pillHeight = skinKind.pillHeight * scale.factor
        }
        if isShown, !isGrown, case .message = state { pillHeight = max(pillHeight, skin.messageSize.height) }
        let originY = origin.y.rounded(.down)
        let maxFace =
            screen.visibleFrame.maxY - originY - Self.pillPadding - Self.cardRowHeight * scale.factor
            - CardLayout.shadowMargin * scale.factor
        // Under a top pill the card goes below it in a panel of its own: nothing folds into a pill that hangs from an edge
        // it can't grow away from, so there is no merger.
        let atBottom = effectivePosition == .bottom
        let midX: CGFloat = origin.x.rounded(.down) + size.width / 2
        let top: CGFloat = originY + Self.pillPadding + pillHeight
        let bottom: CGFloat = originY + size.height - topPadding - pillHeight
        // Under a top pill the card has the room between the pill's bottom and the screen's, and shrinks into it.
        let maxFaceBelow = bottom - (CardLayout.pillGap + CardLayout.shadowMargin) * scale.factor - screen.visibleFrame.minY
        return .init(
            // The notch pill has one size, but the card under it is a card like the others, drawn at Standard.
            midX: midX, top: top, visible: screen.visibleFrame, style: skinKind.cardStyle, scale: skinKind == .notch ? .standard : scale,
            maxFaceHeight: atBottom ? maxFace : maxFaceBelow, position: effectivePosition, bottom: bottom, readout: readout,
            backing: screen.backing, screenID: screen.id, merger: atBottom ? self : nil
        )
    }

    // MARK: Card

    /// Whether the panel holds the card's readout alone: nothing the pill is doing sits in the row.
    private var rowIsCards: Bool { state == .hidden }

    /// Room under the pill for a message wrapped onto a few lines while a card is up.
    private static let cardRowRoom: CGFloat = 3 * MatrixPillLayout.height
    /// The pill's own row under a card.
    private static let cardRowHeight: CGFloat = MatrixPillLayout.height

    /// The panel's size with a card of `face` folded in: the usual panel, or taller and wider to hold the card, with its
    /// bottom edge and middle where they were.
    private func growPanel(forFace face: CGSize) {
        let k = pillScale.factor
        let old = panel.frame
        let visible = PillPlacement.screen(
            pointer: CGPoint(x: old.midX, y: old.minY + Self.pillPadding), screens: screensSource()
        )?.visibleFrame
        panel.setFrame(
            Self.grownFrame(
                old: old, face: face, plainSize: panelSize, scale: k, visible: visible
            ), display: false)
    }

    /// The panel's frame once it holds a card of `face`: wider and taller, with its bottom edge and middle where they
    /// were, then held inside `visible`. Taller is capped at the room above the pill, but never below what the capsule
    /// itself needs, so its top is not clipped (the card's transcript scrolls to fit, see `Anchor.maxFaceHeight`).
    static func grownFrame(old: CGRect, face: CGSize, plainSize: CGSize, scale k: CGFloat, visible: CGRect?) -> CGRect {
        let margin = CardLayout.shadowMargin * k
        var width = max(plainSize.width, face.width + 2 * margin)
        var height = max(plainSize.height, pillPadding + face.height + cardRowRoom * k + margin)
        let needed = pillPadding + face.height + cardRowHeight * k + margin
        var x = (old.midX - width / 2).rounded(.down)
        var y = old.minY
        if let visible {
            width = min(width, visible.width)
            x = min(max((old.midX - width / 2).rounded(.down), visible.minX), max(visible.minX, visible.maxX - width))
            height = max(needed, min(height, visible.maxY - old.minY))
            // Only when the capsule itself would not fit does the panel move down.
            if y + height > visible.maxY { y = max(visible.minY - pillPadding, visible.maxY - height) }
        }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private func restorePanelSize() {
        let old = panel.frame
        let origin = CGPoint(x: (old.midX - panelSize.width / 2).rounded(.down), y: old.minY)
        panel.setFrame(NSRect(origin: origin, size: panelSize), display: false)
    }

    private func placeCardView() {
        guard let cardView, let frame = skin.cardFrame else { return }
        cardView.setFrameOrigin(frame.origin)
    }

    /// Grows the pill into `view`'s card, `face` big. The pill panel grows to hold it and the pill's row keeps saying
    /// `readout`. False when this skin has no card form, and the card needs a panel of its own.
    @discardableResult
    func growCard(view: DeliveryCardView, face: CGSize, readout: CardReadout) -> Bool {
        if !isShown { applyPendingSkin() }
        guard skin.growsIntoCard else { return false }
        growEpoch += 1
        let wasShown = isShown
        cardReadout = readout
        if cardView !== view {
            cardView?.removeFromSuperview()
            cardView = view
            view.removeFromSuperview()
            host.addSubview(view)
            host.cardView = view
        }
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !wasShown {
            generation += 1
            place()
            growPanel(forFace: face)
            panel.orderFrontRegardless()
            skin.appear(reduceMotion: reduce)
        } else {
            growPanel(forFace: face)
        }
        skin.growCard(width: face.width, height: face.height, readout: readout, showReadout: rowIsCards)
        view.setFrameSize(face)
        placeCardView()
        if view.alphaValue < 1 || !wasShown {
            view.alphaValue = 0
            let appearing = !wasShown
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.cardFadeDuration(appearing: appearing, reduceMotion: reduce)
                context.timingFunction = appearing ? PillMotion.easeOutCubic : CAMediaTimingFunction(name: .easeOut)
                view.animator().alphaValue = 1
            }
        }
        startLink()
        refreshInteractivity()
        return true
    }

    /// How long the card's content takes to fade in. When the pill appears with the card it is the body's own appear
    /// time on the same curve, so the text is never ahead of the body.
    static func cardFadeDuration(appearing: Bool, reduceMotion: Bool) -> TimeInterval {
        appearing ? SquirclePillView.appearDuration(reduceMotion: reduceMotion) : (reduceMotion ? 0.15 : 0.12)
    }

    /// The card is gone: the capsule shrinks back to a pill inside the grown panel, which goes back to its size once
    /// the motion is done. A pill that only existed for the card goes with it.
    func shrinkCard() {
        guard let view = cardView else { return }
        growEpoch += 1
        let epoch = growEpoch
        cardView = nil
        cardReadout = nil
        host.cardView = nil
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup(
            { context in
                context.duration = reduce ? 0.12 : 0.08
                view.animator().alphaValue = 0
            },
            completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.growEpoch == epoch, view.superview === self.host else { return }
                    view.removeFromSuperview()
                }
            })
        skin.shrinkCard()
        endInteraction()
        if state == .hidden {
            generation += 1
            stopLink()
            let shown = generation
            skin.disappear(reduceMotion: reduce) { [weak self] in
                guard let self, self.generation == shown else { return }
                self.panel.orderOut(nil)
                self.restorePanelSize()
            }
            return
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(self?.cardSettle ?? 0))
            guard let self, self.growEpoch == epoch, !self.isGrown else { return }
            self.restorePanelSize()
        }
    }

    // MARK: Clicks

    /// Keeps the panel click-through except while a locked pill has the pointer over a control (or a press is in
    /// flight), so the rest of the panel never swallows a click meant for the window underneath. While a card is
    /// folded in, the card's own frame takes clicks too, and only that frame. `pointer` is in screen coordinates.
    func updateInteractivity(pointer: CGPoint) {
        let local = host.convert(panel.convertPoint(fromScreen: pointer), from: nil)
        if !host.pauseButton.isHidden, host.pauseButton.frame.contains(local), pressedControl == nil {
            panel.ignoresMouseEvents = false
            skin.setHovered(nil)
            return
        }
        if let card = skin.grownFrame, isGrown {
            let control = state == .handsFree ? PillHit.control(at: local, frames: skin.controlFrames) : nil
            // A press that started on the card keeps the panel live until the button comes up.
            let dragging = !panel.ignoresMouseEvents && primaryButtonDown()
            panel.ignoresMouseEvents = !card.contains(local) && pressedControl == nil && !dragging
            skin.setHovered(pressedControl == nil ? control : nil)
            return
        }
        if state == .processing || messageClickable {
            panel.ignoresMouseEvents = control(at: local) == nil && pressedControl == nil
            return
        }
        guard state == .handsFree else {
            endInteraction()
            return
        }
        let frames = skin.controlFrames
        let control = PillHit.control(at: local, frames: frames)
        panel.ignoresMouseEvents = control == nil && pressedControl == nil
        skin.setHovered(pressedControl == nil ? control : nil)
    }

    /// The control under `point`: cancel or stop on a locked pill, the whole pill while a take is processing.
    private func control(at point: CGPoint) -> PillControl? {
        if state == .processing || messageClickable {
            guard processingCancellable || messageClickable else { return nil }
            return PillHit.target(for: skin.bodyFrame).contains(point) ? .pill : nil
        }
        return PillHit.control(at: point, frames: skin.controlFrames)
    }

    private func activate(_ control: PillControl) {
        guard control == .pill, let action = messageAction else {
            onControl?(control)
            return
        }
        hide()
        action()
    }

    private func refreshInteractivity() {
        if isGrown { updateInteractivity(pointer: NSEvent.mouseLocation) } else { endInteraction() }
    }

    private func press(_ control: PillControl?) {
        pressedControl = control
        // The processing pill has no pressed look; only the locked controls draw one.
        guard control != .pill else { return }
        skin.setPressed(control)
        if control != nil { skin.setHovered(nil) }
    }

    private func endInteraction() {
        pressedControl = nil
        host.toolTip = nil
        skin.setPressed(nil)
        skin.setHovered(nil)
        if isGrown {
            updateInteractivity(pointer: NSEvent.mouseLocation)
        } else {
            panel.ignoresMouseEvents = true
        }
    }

    private func startLink() {
        guard link == nil else { return }
        let link = host.displayLink(target: LinkTarget(owner: self), selector: #selector(LinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    fileprivate func tick(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        switch state {
        case .recording, .handsFree:
            let dt = lastTimestamp.map { min(0.1, max(0.001, now - $0)) } ?? 1.0 / 60
            lastTimestamp = now
            let fractions = bars.step(reading: pausedAt == nil ? levelSource() : .silence, dt: dt)
            skin.showFractions(fractions)
            onLevel?(fractions.max() ?? 0)
            updateChrome(now: now)
            layoutPauseButton()
            if pauseAvailable || state == .handsFree || isGrown { updateInteractivity(pointer: NSEvent.mouseLocation) }
        case .processing:
            skin.updateProcessing(time: now - processingStart)
            updateInteractivity(pointer: NSEvent.mouseLocation)
        case .message:
            let distance = skin.messageScrollDistance
            let elapsed = now - messageStart
            let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let speed = skin.messageScrollSpeed
            let window = skin.messageScrollPage
            if distance > 0 {
                skin.setMessageOffset(Marquee.offset(distance: distance, window: window, at: elapsed, speed: speed, reduceMotion: reduce))
            }
            updateChrome(now: now)
            if isGrown || messageClickable { updateInteractivity(pointer: NSEvent.mouseLocation) }
            if recordingStart == nil, !isGrown, !messageClickable,
                distance == 0 || elapsed > Marquee.duration(distance: distance, window: window, speed: speed, reduceMotion: reduce)
            {
                stopLink()
            }
        case .hidden:
            if isGrown { updateInteractivity(pointer: NSEvent.mouseLocation) } else { stopLink() }
        }
    }
}

/// `CADisplayLink` retains its target, so this holds the controller weakly; the link itself is dropped on hide.
private final class LinkTarget: NSObject {
    weak var owner: PillController?

    init(owner: PillController) {
        self.owner = owner
    }

    @MainActor @objc func tick(_ link: CADisplayLink) {
        owner?.tick(link)
    }
}

extension PillPlacement.Screen {
    /// A screen as the placement maths sees it, with the notch numbers the system reports for it.
    @MainActor
    init(_ screen: NSScreen) {
        self.init(
            frame: screen.frame, visibleFrame: screen.visibleFrame, safeAreaTop: screen.safeAreaInsets.top,
            auxLeftWidth: screen.auxiliaryTopLeftArea?.width, auxRightWidth: screen.auxiliaryTopRightArea?.width,
            id: (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
            backing: screen.backingScaleFactor)
    }
}
