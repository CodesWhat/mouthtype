import AppKit
import QuartzCore

/// The pill, drawn from sprites: a static chassis with live layers over it (meter segments, timer, lamps, caps,
/// message text), all placed from the size's own layout. One art pixel is one point and nothing is scaled, so every art
/// pixel is a whole number of device pixels on a 1x and a 2x display. The view never takes events, the host view over it does.
@MainActor
final class HiFiPillView: NSView, PillSkinView {
    /// The Small art's size; Standard and Large are 1.5 and 2 times it, each drawn separately.
    static let smallSize = CGSize(width: 146, height: 32)
    var pillSize: CGSize { CGSize(width: layout.size.w, height: layout.size.h) }

    /// `.paused` and `.working` put a word in the window in place of the meter.
    private enum Mode { case meter, message, paused, working }

    static let fadeIn: TimeInterval = 0.12
    static let fadeOut: TimeInterval = 0.16
    /// The least room between the meter and the clock or padlock.
    private static let clearance: CGFloat = 3
    private var travel: CGFloat { 6 * pillSize.height / Self.smallSize.height }

    /// Holds the pill and is what the show and hide animations fade and move.
    let container = CALayer()
    private let assets: PillAssets
    private let layout: PillLayout
    private let pill = CALayer()
    private let cover = CALayer()
    private var segments: [[CALayer]] = []
    /// The window colour over the last meter column while it makes room; the column's unlit cells are painted into the chassis.
    private let meterCover = CALayer()
    private let timer = CALayer()
    private let padlock = CALayer()
    private let glow = CALayer()
    private let led = CALayer()
    private let talk = CALayer()
    private let cancel = CALayer()
    private let stop = CALayer()
    private let messageClip = CALayer()
    private let messageText = CALayer()
    private let warnSign = CALayer()
    private let word = CALayer()

    private var mode = Mode.meter
    private(set) var readout: PillReadoutColour
    private var messageString = ""
    private var messageIsError = false
    /// The colour the current message was drawn in.
    private(set) var messageColor: CGColor?
    private var litCache: [[CGColor?]] = []
    private var processingTime: TimeInterval = 0
    /// Tests set this; otherwise the system setting decides whether processing sweeps or says "WORKING".
    var reduceMotionOverride: Bool?
    private var reduceMotion: Bool { reduceMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private(set) var timerSeconds: Int?
    private var ledOn = false
    private var talkDown = false
    private var messageWidth = 0
    /// The warning sign and its gap, ahead of an error message.
    private var signWidth = 0
    private var pressedControl: PillControl?
    private(set) var isLocked = false
    private(set) var isPaused = false
    /// True from `showRecording` until processing or a message that isn't over the recording.
    private var recording = false
    private var processing = false
    var showsLED: Bool { ledOn }
    var isTalkDown: Bool { talkDown }
    /// The edge the pill hangs from; a change moves it to the other side of the panel.
    var anchor: PillAnchor = .bottom {
        didSet {
            guard anchor != oldValue else { return }
            withoutActions { pill.frame = pillFrame() }
        }
    }
    /// How far the current message has to scroll, 0 when it sits centred.
    private(set) var messageScrollDistance = 0
    /// Quicker than the other skins' because the faces are wider, and quickest at Large, whose face is wider still.
    var messageScrollSpeed: Double { layout.size.h >= 2 * Int(Self.smallSize.height) ? 65 : 46 }
    var messageScrollPage: Int { layout.text.message.maxWidth }

    init(frame: NSRect, assets: PillAssets, readout: PillReadoutColour = .default) {
        self.readout = readout
        self.assets = assets
        layout = assets.layout
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = .clear

        container.frame = bounds
        container.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        container.opacity = 0
        layer?.addSublayer(container)

        pill.frame = pillFrame()
        container.addSublayer(pill)
        add(pill, image: assets.chassis, rect: PillLayout.Rect(x: 0, y: 0, w: layout.size.w, h: layout.size.h))

        cover.backgroundColor = PillLayout.color(hex: layout.colors.windowBackground)
        cover.frame = layerFrame(of: layout.window)
        cover.isHidden = true
        pill.addSublayer(cover)

        segments = layout.meter.segments.map { column in
            column.enumerated().map { row, rect in
                let segment = CALayer()
                segment.frame = layerFrame(of: rect)
                segment.isHidden = true
                pill.addSublayer(segment)
                return segment
            }
        }

        meterCover.backgroundColor = PillLayout.color(hex: layout.colors.windowBackground)
        if let column = layout.meter.segments.last {
            meterCover.frame = column.map { layerFrame(of: $0) }.reduce(CGRect.null) { $0.union($1) }
        }
        meterCover.isHidden = true
        pill.addSublayer(meterCover)

        add(pill, sprite: "led_glow", into: glow)
        add(pill, sprite: "led_off", into: led)
        add(pill, sprite: "talk_up", into: talk)
        add(pill, sprite: "cancel", into: cancel)
        add(pill, sprite: "stop", into: stop)
        add(pill, sprite: "padlock", into: padlock)
        tintPadlock()
        glow.isHidden = true
        padlock.isHidden = true
        configure(timer)
        timer.isHidden = true
        pill.addSublayer(timer)

        let slot = layout.text.message
        let height = assets.fonts[slot.font]?.metrics.cellHeight ?? 7
        messageClip.frame = layerFrame(of: PillLayout.Rect(x: slot.x, y: slot.y, w: slot.maxWidth, h: height))
        messageClip.masksToBounds = true
        messageClip.isHidden = true
        pill.addSublayer(messageClip)
        configure(messageText)
        messageClip.addSublayer(messageText)
        configure(warnSign)
        warnSign.isHidden = true
        messageClip.addSublayer(warnSign)
        configure(word)
        word.isHidden = true
        pill.addSublayer(word)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var bodyFrame: CGRect { pill.frame }

    private func pillFrame() -> CGRect {
        CGRect(
            x: ((bounds.width - pillSize.width) / 2).rounded(.down),
            y: anchor.capsuleY(height: pillSize.height, viewHeight: bounds.height, margin: PillGeometry.verticalMargin),
            width: pillSize.width, height: pillSize.height
        )
    }

    /// The cap sprites' frames in this view, while locked and showing the meter.
    var controlFrames: [PillControl: CGRect] {
        guard isLocked, mode == .meter || mode == .paused else { return [:] }
        return [.cancel: capFrame("cancel"), .stop: capFrame("stop")].compactMapValues { $0 }
    }

    private func capFrame(_ name: String) -> CGRect? {
        guard let spec = layout.sprites[name] else { return nil }
        return layerFrame(of: spec.rect).offsetBy(dx: pill.frame.minX, dy: pill.frame.minY)
    }

    // MARK: Layout helpers

    /// A layout rect (top-left origin, art pixels) as a frame in the pill layer.
    private func layerFrame(of rect: PillLayout.Rect) -> CGRect {
        CGRect(x: rect.x, y: layout.size.h - rect.y - rect.h, width: rect.w, height: rect.h)
    }

    private func configure(_ layer: CALayer) {
        layer.magnificationFilter = .nearest
        layer.minificationFilter = .nearest
        layer.allowsEdgeAntialiasing = false
    }

    private func add(_ parent: CALayer, image: CGImage, rect: PillLayout.Rect, into layer: CALayer? = nil) {
        let target = layer ?? parent
        configure(target)
        target.contents = image
        if layer != nil {
            target.frame = layerFrame(of: rect)
            parent.addSublayer(target)
        }
    }

    private func add(_ parent: CALayer, sprite name: String, into layer: CALayer) {
        guard let image = assets.sprites[name], let spec = layout.sprites[name] else { return }
        add(parent, image: image, rect: spec.rect, into: layer)
    }

    private func setSprite(_ layer: CALayer, _ name: String) {
        layer.contents = assets.sprites[name]
    }

    private func withoutActions(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    // MARK: Readout colour

    /// Retints the meter segments, the timer, the padlock and the words in the window. The chassis, lamps and caps keep their art.
    func setReadout(_ new: PillReadoutColour) {
        guard new != readout else { return }
        readout = new
        withoutActions {
            let lit = litCache
            litCache = []
            showSegments(lit.enumerated().map { column, rows in rows.indices.map { rows[$0] == nil ? nil : tint(column: column, row: $0) } })
            tintPadlock()
        }
        renderTimer()
        switch mode {
        case .meter: break
        case .message: showMessage(messageString, isError: messageIsError)
        case .paused: showWord("PAUSED", at: layout.text.paused)
        case .working: showWord("WORKING", at: nil)
        }
        if processing && mode == .meter { updateProcessing(time: processingTime) }
    }

    private func tint(column: Int, row: Int) -> CGColor {
        readout.palette(base: layout.colors).tier(layout.meter.rowTiers[row])
    }

    private func tintPadlock() {
        guard let image = assets.sprites["padlock"] else { return }
        padlock.contents = HiFiCanvas.tinted(image, PillLayout.color(hex: readout.palette(base: layout.colors).hot))
    }

    /// The colour a meter row is drawn in, for tests.
    func segmentColor(column: Int, row: Int) -> CGColor? { segments[column][row].backgroundColor }
    /// Where the padlock sits, for tests.
    var padlockFrame: CGRect { padlock.frame }
    var showsPadlock: Bool { !padlock.isHidden }
    /// The meter columns still on show, in the pill layer.
    var meterFrame: CGRect {
        segments.dropLast(meterCover.isHidden ? 0 : 1).flatMap { $0 }.reduce(CGRect.null) { $0.union($1.frame) }
    }
    /// The window the message scrolls through, in the pill layer.
    var messageFrame: CGRect { messageClip.frame }
    /// The word in the window ("PAUSED" or "WORKING"), nil while there is none; its frame in the pill layer.
    var windowWord: String? { word.isHidden ? nil : mode == .paused ? "PAUSED" : "WORKING" }
    var windowWordFrame: CGRect { word.frame }
    /// The warning sign and the message text in the message window, nil while no sign shows.
    var warningFrames: (sign: CGRect, text: CGRect)? { warnSign.isHidden || mode != .message ? nil : (warnSign.frame, messageText.frame) }
    /// The padlock's tint, for tests.
    var padlockImage: CGImage? { padlock.contents.map { $0 as! CGImage } }

    var clockFit: (frame: CGRect, textWidth: CGFloat)? {
        guard !timer.isHidden, let layer, let parent = timer.superlayer else { return nil }
        let frame = layer.convert(timer.frame, from: parent)
        return (frame, CGFloat((timer.contents.map { ($0 as! CGImage).width }) ?? 0))
    }

    /// The colour the timer and message text are tinted, for tests.
    var textColor: CGColor { PillLayout.color(hex: readout.palette(base: layout.colors).text) }

    // MARK: Meter

    /// Meter mode with `counts[column]` segments lit from the baseline up. A paused take keeps its word instead.
    func showMeter(litCounts counts: [Int]) {
        guard !(isPaused && recording) else { return }
        processing = false
        setMode(.meter)
        showSegments(
            segments.enumerated().map { column, rows in
                let count = column < counts.count ? counts[column] : 0
                return rows.indices.map { $0 < count ? tint(column: column, row: $0) : nil }
            })
    }

    /// Processing: a bright column sweeping back and forth at full height, with a fading trail.
    private func showSweep(time: TimeInterval) {
        setMode(.meter)
        let palette = readout.palette(base: layout.colors)
        let window = layout.colors.windowBackground
        let fades = [
            HiFiCanvas.mix(palette.text, "#ffffff", 0.6), PillLayout.color(hex: palette.text),
            HiFiCanvas.mix(palette.text, window, 0.35), HiFiCanvas.mix(palette.text, window, 0.62),
        ]
        var columns: [Int: CGColor] = [:]
        // Dimmest first, so where the sweep turns round the brighter tint wins.
        for (age, color) in fades.enumerated().reversed() {
            let past = time - Double(age) / BarModel.processingStepsPerSecond
            guard past >= 0 else { continue }
            columns[BarModel.processingCentre(time: past, columns: segments.count)] = color
        }
        showSegments(segments.enumerated().map { column, rows in rows.map { _ in columns[column] } })
    }

    private func showSegments(_ colors: [[CGColor?]]) {
        guard colors != litCache else { return }
        litCache = colors
        withoutActions {
            for (column, rows) in segments.enumerated() {
                for (row, segment) in rows.enumerated() {
                    let color = column < colors.count && row < colors[column].count ? colors[column][row] : nil
                    segment.backgroundColor = color
                    segment.isHidden = color == nil
                }
            }
        }
    }

    private func setMode(_ new: Mode) {
        guard new != mode else { return }
        mode = new
        withoutActions {
            cover.isHidden = new == .meter
            messageClip.isHidden = new != .message
            word.isHidden = new != .paused && new != .working
            if new != .meter { showSegments(segments.map { $0.map { _ in nil } }) }
        }
        refreshMarks()
    }

    /// The padlock and the clock, which only some modes leave room for, and the meter column that makes way for them.
    private func refreshMarks() {
        withoutActions {
            let clockShows = (mode == .meter || (mode == .paused && layout.pausedTimer)) && timerSeconds != nil
            timer.isHidden = !clockShows
            // The padlock stays off a paused window.
            let lockShows = mode == .meter && isLocked && layout.sprites["padlock"] != nil
            padlock.isHidden = !lockShows
            let meterEnd = layout.meter.segments.last?.first.map { CGFloat($0.x + $0.w) } ?? 0
            let starts = [clockShows ? timer.frame.minX : nil, lockShows ? padlock.frame.minX : nil].compactMap { $0 }
            meterCover.isHidden = !(mode == .meter && starts.contains { $0 < meterEnd + Self.clearance })
        }
    }

    /// `text` in the window in the readout colour: from `slot`, or centred when there is none.
    private func showWord(_ text: String, at slot: PillLayout.TextSlot?) {
        let message = layout.text.message
        guard let face = assets.fonts[message.font] else { return }
        var metrics = face.metrics
        metrics.gap = slot?.gap ?? metrics.gap
        guard let image = BitmapFont(metrics: metrics, atlas: face.atlas).image(for: text, color: textColor) else { return }
        let x = slot.flatMap { layout.pausedTimer ? $0.x : nil } ?? layout.window.x + (layout.window.w - image.width) / 2
        withoutActions {
            word.contents = image
            word.frame = layerFrame(of: PillLayout.Rect(x: x, y: message.y, w: image.width, h: image.height))
        }
    }

    // MARK: Chrome

    /// The timer readout beside the meter, nil to blank it.
    func setTimer(seconds: Int?) {
        guard seconds != timerSeconds else { return }
        timerSeconds = seconds
        renderTimer()
    }

    private func renderTimer() {
        withoutActions {
            guard let seconds = timerSeconds else { timer.isHidden = true; return }
            let slot = isLocked ? layout.text.timerLocked : layout.text.timer
            guard let font = assets.fonts[slot.font],
                let image = font.image(for: PillTimeline.timerText(seconds: seconds), color: textColor)
            else { return }
            timer.contents = image
            let x = layout.timerX(locked: isLocked, width: image.width)
            timer.frame = layerFrame(of: PillLayout.Rect(x: x, y: slot.y, w: image.width, h: image.height))
            // The padlock keeps its distance from a locked timer that had to move left.
            if var lock = layout.sprites["padlock"]?.rect {
                if isLocked { lock.x += x - slot.x }
                padlock.frame = layerFrame(of: lock)
            }
        }
        refreshMarks()
    }

    func setLED(_ on: Bool) {
        guard on != ledOn else { return }
        ledOn = on
        withoutActions {
            setSprite(led, on ? "led_on" : "led_off")
            glow.isHidden = !on
        }
    }

    /// The push button stays down while a hold recording runs.
    func setTalkDown(_ down: Bool) {
        guard down != talkDown else { return }
        talkDown = down
        withoutActions { setSprite(talk, down ? "talk_down" : "talk_up") }
    }

    /// Hands-free look: padlock beside the timer (where the size has one), cancel and stop caps lit.
    func setLocked(_ locked: Bool) {
        guard locked != isLocked else { return }
        isLocked = locked
        refreshCaps()
        renderTimer()
    }

    /// Lit caps while locked; a pressed cap drops to its unlit sprite and sits one art pixel lower.
    private func refreshCaps() {
        withoutActions {
            for (control, layer, name) in [(PillControl.cancel, cancel, "cancel"), (.stop, stop, "stop")] {
                let down = pressedControl == control
                setSprite(layer, isLocked && !down ? name + "_lit" : name)
                guard let spec = layout.sprites[name] else { continue }
                var frame = layerFrame(of: spec.rect)
                if down { frame.origin.y -= 1 }
                layer.frame = frame
            }
        }
    }

    func setHovered(_ control: PillControl?) {}

    func setPressed(_ control: PillControl?) {
        guard control != pressedControl else { return }
        pressedControl = control
        refreshCaps()
    }

    // MARK: Protocol entry points

    func showRecording(locked: Bool) {
        recording = true
        processing = false
        setLocked(locked)
        applyRecordingMarks()
    }

    func setPaused(_ paused: Bool) {
        guard paused != isPaused else { return }
        isPaused = paused
        if recording { applyRecordingMarks() }
    }

    /// Paused puts TALK up, the REC lamp out and "PAUSED" where the meter was. The next `setElapsed` lights the lamp again.
    private func applyRecordingMarks() {
        setTalkDown(!isLocked && !isPaused)
        if isPaused {
            setLED(false)
            showWord("PAUSED", at: layout.text.paused)
            setMode(.paused)
        } else if mode == .paused || mode == .working {
            // A new take on the same pill also leaves Reduce Motion's "WORKING". A message over a recording stays.
            setMode(.meter)
        }
        renderTimer()
    }

    func beginProcessing() {
        recording = false
        isPaused = false
        setLocked(false)
        setTalkDown(false)
        setLED(false)
        setTimer(seconds: nil)
        processing = true
        updateProcessing(time: 0)
    }

    func showMessage(_ message: PillMessage, overRecording: Bool) {
        if !overRecording {
            isPaused = false
            recording = false
            setLocked(false)
            setTalkDown(false)
            setLED(false)
            setTimer(seconds: nil)
        }
        showMessage(message.singleLine, isError: message.isError)
    }

    func applyTypography(_ typography: Typography) {}

    func showFractions(_ fractions: [Float]) {
        showMeter(litCounts: BarModel.litSegments(fractions, segments: BarModel.segmentRows))
    }

    func updateProcessing(time: TimeInterval) {
        processingTime = time
        if reduceMotion {
            showWord("WORKING", at: nil)
            setMode(.working)
        } else {
            showSweep(time: time)
        }
    }

    func setElapsed(_ seconds: TimeInterval?) {
        guard let seconds else { return }
        setTimer(seconds: Int(max(0, seconds)))
        setLED(!isPaused && PillTimeline.ledOn(elapsed: seconds, locked: isLocked))
    }

    /// A short fade with a few points of upward travel; fade only under Reduce Motion.
    func appear(reduceMotion: Bool) {
        isPaused = false
        withoutActions {
            container.opacity = 0
            container.transform = reduceMotion ? CATransform3DIdentity : CATransform3DMakeTranslation(0, -travel * anchor.travelSign, 0)
        }
        CATransaction.begin()
        CATransaction.setAnimationDuration(Self.fadeIn)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        container.opacity = 1
        container.transform = CATransform3DIdentity
        CATransaction.commit()
    }

    func disappear(reduceMotion: Bool, completion: @escaping @MainActor () -> Void) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(Self.fadeOut)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeIn))
        CATransaction.setCompletionBlock { MainActor.assumeIsolated { completion() } }
        container.opacity = 0
        if !reduceMotion { container.transform = CATransform3DMakeTranslation(0, travel / 2 * anchor.travelSign, 0) }
        CATransaction.commit()
    }

    // MARK: Message

    /// Replaces the meter and timer with `text` in the 11 row face, uppercased by the font's lookup. An error is red
    /// with the warning sign before it. Centred when it fits the window, otherwise left for the controller to scroll
    /// with `setMessageOffset`.
    func showMessage(_ text: String, isError: Bool = false) {
        let slot = layout.text.message
        guard let font = assets.fonts[slot.font] else { return }
        processing = false
        messageString = text
        messageIsError = isError
        let palette = readout.palette(base: layout.colors)
        let color = PillLayout.color(hex: isError ? palette.error : palette.text)
        messageColor = color
        var image = font.image(for: text, color: color)
        // A word too wide for the pill's face but not for the medium one ("Cancelled" at Small) is drawn whole in that.
        var drop = 0
        if !isError, let wide = image?.width, wide > slot.maxWidth,
            let medium = assets.fonts["fm"]?.image(for: text, color: color), medium.width <= slot.maxWidth
        {
            image = medium
            // The medium face sits a point high in its own cell.
            drop = 1
        }
        messageWidth = image?.width ?? 0
        let sign = isError ? assets.sprites["warn"].flatMap { HiFiCanvas.tinted($0, color) } : nil
        signWidth = sign.map { $0.width + layout.warnGap } ?? 0
        let rows = font.metrics.cellHeight
        let height = image?.height ?? rows
        withoutActions {
            messageClip.frame = layerFrame(
                of: PillLayout.Rect(x: slot.x, y: slot.y - (height - rows) / 2 + drop, w: slot.maxWidth, h: height))
            messageText.contents = image
            warnSign.contents = sign
            warnSign.isHidden = sign == nil
            warnSign.frame.size = CGSize(width: sign?.width ?? 0, height: sign?.height ?? 0)
            setMode(.message)
            switch Marquee.layout(textWidth: signWidth + messageWidth, windowWidth: slot.maxWidth) {
            case .centered(let offset):
                messageScrollDistance = 0
                placeMessage(at: offset)
            case .scrolling(let distance):
                messageScrollDistance = distance
                placeMessage(at: 0)
            }
        }
    }

    func setMessageOffset(_ offset: Int) {
        withoutActions { placeMessage(at: offset) }
    }

    /// The sign and the text scroll as one line.
    private func placeMessage(at offset: Int) {
        let height = messageClip.bounds.height
        warnSign.frame.origin = CGPoint(x: CGFloat(offset), y: ((height - warnSign.frame.height) / 2).rounded(.down))
        messageText.frame = CGRect(x: CGFloat(offset + signWidth), y: 0, width: CGFloat(messageWidth), height: height)
    }
}
