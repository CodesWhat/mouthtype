import AppKit

@MainActor
/// The dictation shortcut recorder, shown as a sheet on the Mouthtype window. Capture is live only while the sheet is up.
final class ShortcutRecorderSheet: NSObject, NSWindowDelegate {
    let recorder: ShortcutRecorder
    private let recordButton = SheetButton(.keyBox)
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let saveButton = SheetButton(.primary, title: "Save")
    private let apply: (DictationShortcut?) -> String?
    private let onClose: () -> Void
    let window: NSWindow
    private weak var parent: NSWindow?
    private var finished = false

    init(saved: DictationShortcut?, copyOnly: Bool = false, apply: @escaping (DictationShortcut?) -> String?, onClose: @escaping () -> Void) {
        recorder = ShortcutRecorder(saved: saved, copyOnly: copyOnly)
        self.apply = apply
        self.onClose = onClose
        let window = CaptureWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 330),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Dictation Shortcut"
        window.isReleasedWhenClosed = false
        self.window = window
        super.init()
        window.delegate = self
        window.capture = { [weak self] event in self?.capture(event) ?? false }
        let heading = NSTextField(labelWithString: "Dictation shortcut")
        heading.font = SheetType.title
        heading.textColor = DesignPalette.NS.ink
        let intro = NSTextField(wrappingLabelWithString: "Choose a key, a modifier key, or a key combination.")
        intro.font = SheetType.sans(14.5)
        intro.textColor = DesignPalette.NS.ink
        recordButton.target = self
        recordButton.action = #selector(beginRecording)
        recordButton.setAccessibilityLabel("Dictation shortcut. Click to record a new key or combination.")
        hint.font = SheetType.sans(13)
        hint.heightAnchor.constraint(greaterThanOrEqualToConstant: 52).isActive = true
        let paused = NSTextField(labelWithString: "Dictation is paused while this is open.")
        paused.font = SheetType.sans(13)
        paused.textColor = DesignPalette.NS.ink2
        let reset = SheetButton(.secondary, title: "Use Fn / Globe")
        reset.target = self
        reset.action = #selector(useDefault)
        let cancelButton = SheetButton(.quiet, title: "Cancel")
        cancelButton.target = self
        cancelButton.action = #selector(cancel)
        cancelButton.keyEquivalent = "\u{1b}"
        let closeButton = SheetButton(.close)
        closeButton.target = self
        closeButton.action = #selector(cancel)
        closeButton.setAccessibilityLabel("Close without saving")
        // Tab keeps its old stops. Escape and Cancel do the same from the keyboard.
        closeButton.refusesFirstResponder = true
        saveButton.target = self
        saveButton.action = #selector(save)
        saveButton.keyEquivalent = "\r"
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [reset, spacer, cancelButton, saveButton])
        buttons.orientation = .horizontal
        let stack = NSStackView(views: [heading, intro, recordButton, hint, paused, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = SheetSurface(frame: NSRect(x: 0, y: 0, width: 520, height: 330))
        window.contentView = content
        content.addSubview(stack)
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(closeButton)
        NSLayoutConstraint.activate([
            closeButton.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            closeButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -20),
            recordButton.widthAnchor.constraint(equalTo: stack.widthAnchor),
            hint.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        recorder.onChange = { [weak self] in self?.refresh() }
        refresh()
    }

    required init?(coder: NSCoder) { nil }

    func present(over parent: NSWindow) {
        self.parent = parent
        parent.beginSheet(window) { [weak self] _ in self?.finish() }
    }

    /// Ends the sheet. Safe to call twice; the capture and the hotkey hand-back run once.
    func close() {
        guard let parent, window.sheetParent === parent else { finish(); return }
        parent.endSheet(window)
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        recorder.cancelRecording()
        window.orderOut(nil)
        onClose()
    }

    private func refresh() {
        recordButton.title = recorder.isRecording ? "Press a key or combination…" : recorder.draft?.displayName ?? "Fn / Globe"
        hint.stringValue = recorder.hint
        hint.textColor = recorder.error == nil ? DesignPalette.NS.ink2 : DesignPalette.NS.danger
        saveButton.isEnabled = recorder.canSave
    }

    func capture(_ event: NSEvent) -> Bool {
        guard recorder.isRecording else { return false }
        let kind: TapSample.Kind
        switch event.type {
        case .keyDown: kind = .keyDown
        case .keyUp: kind = .keyUp
        case .flagsChanged: kind = .flagsChanged
        default: return false
        }
        recorder.receive(
            TapSample(
                kind: kind, keyCode: event.keyCode, flags: UInt64(event.modifierFlags.rawValue), timestamp: 0,
                isAutorepeat: kind == .keyDown && event.isARepeat), keyName: kind == .keyDown ? event.charactersIgnoringModifiers : nil)
        return true
    }

    @objc private func beginRecording() { recorder.begin() }
    @objc private func useDefault() { recorder.useDefault() }
    @objc private func cancel() { close() }
    @objc private func save() { if recorder.save(apply) { close() } }
    func windowDidResignKey(_ notification: Notification) { recorder.cancelRecording() }
}

@MainActor private final class CaptureWindow: NSWindow {
    var capture: ((NSEvent) -> Bool)?
    override func sendEvent(_ event: NSEvent) {
        if capture?(event) == true { return }
        super.sendEvent(event)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        capture?(event) == true || super.performKeyEquivalent(with: event)
    }
}

/// The app's sheet fonts for AppKit, with the system's when a bundled family didn't register.
@MainActor private enum SheetType {
    static var title: NSFont {
        FontRegistry.registerBundledFonts()
        return NSFont(name: FontRegistry.serifName, size: DesignFont.headline) ?? .systemFont(ofSize: DesignFont.headline)
    }

    static func sans(_ size: CGFloat, medium: Bool = false) -> NSFont {
        FontRegistry.registerBundledFonts()
        return NSFont(name: FontRegistry.sansNames[medium ? 1 : 0], size: size) ?? .systemFont(ofSize: size, weight: medium ? .medium : .regular)
    }
}

/// The sheet's ground, the same surface the app's other sheets sit on.
private final class SheetSurface: NSView {
    override func draw(_ dirtyRect: NSRect) {
        DesignPalette.NS.surface.setFill()
        dirtyRect.fill()
    }
}

/// The app's buttons (`DesignButtonStyle`, `HomeQuietButtonStyle`, `DesignCloseButton`) drawn on an `NSButton`, so key
/// equivalents, focus and accessibility stay AppKit's own.
private final class SheetButton: NSButton {
    enum Kind { case primary, secondary, quiet, close, keyBox }
    private var kind = Kind.secondary

    convenience init(_ kind: Kind, title: String = "") {
        self.init(frame: .zero)
        self.kind = kind
        self.title = title
        isBordered = false
    }

    private var radius: CGFloat {
        switch kind {
        case .keyBox: 10
        case .close: 14
        case .primary, .secondary, .quiet: 8
        }
    }

    private var label: NSAttributedString {
        let ink: NSColor =
            switch kind {
            case .primary: DesignPalette.NS.onAccent
            case .quiet: DesignPalette.NS.sideGlyph
            case .secondary, .close, .keyBox: DesignPalette.NS.ink
            }
        let font = SheetType.sans(kind == .keyBox ? 22 : 13.5, medium: true)
        return NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: ink])
    }

    override var intrinsicContentSize: NSSize {
        switch kind {
        case .close: NSSize(width: 28, height: 28)
        case .keyBox: NSSize(width: NSView.noIntrinsicMetric, height: 58)
        case .quiet: NSSize(width: ceil(label.size().width) + 18, height: 30)
        case .primary, .secondary: NSSize(width: ceil(label.size().width) + 26, height: 32)
        }
    }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.setAlpha(isEnabled ? 1 : 0.45)
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        let fill: NSColor? =
            switch kind {
            case .primary: DesignPalette.NS.accent
            case .secondary, .keyBox: DesignPalette.NS.surface
            case .close: DesignPalette.NS.sel
            case .quiet: isHighlighted ? DesignPalette.NS.sel : nil
            }
        if let fill {
            fill.setFill()
            shape.fill()
        }
        if kind == .primary || kind == .secondary || kind == .keyBox {
            (kind == .primary ? DesignPalette.NS.accentMark : DesignPalette.NS.hair).setStroke()
            shape.stroke()
        }
        if isHighlighted, kind != .quiet {
            NSColor.black.withAlphaComponent(0.1).setFill()
            shape.fill()
        }
        if kind == .close {
            let symbol = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [DesignPalette.NS.ink2]))
            guard let cross = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?.withSymbolConfiguration(symbol) else { return }
            let place = NSRect(
                x: bounds.midX - cross.size.width / 2, y: bounds.midY - cross.size.height / 2, width: cross.size.width,
                height: cross.size.height)
            cross.draw(in: place, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        } else {
            let text = label
            let size = text.size()
            text.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
        }
    }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill() }
}
