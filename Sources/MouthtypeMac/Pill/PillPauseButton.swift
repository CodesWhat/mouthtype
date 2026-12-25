import AppKit

@MainActor
final class PillPauseButton: NSButton {
    /// The drawn diameter and the gap after the pill's body, both at Small.
    private static let side: CGFloat = 28
    private static let gap: CGFloat = 8

    /// Where the button sits beside a pill whose body is `body`.
    static func frame(beside body: CGRect, scale: CGFloat) -> CGRect {
        CGRect(x: body.maxX + gap * scale, y: body.midY - side * scale / 2, width: side * scale, height: side * scale)
    }

    /// What the button and its gap add to the width of the pill.
    static func extraWidth(scale: CGFloat) -> CGFloat { (side + gap) * scale }

    var onToggle: (() -> Void)?
    private(set) var paused = false

    func configure(paused: Bool) {
        self.paused = paused
        isBordered = false
        target = self
        action = #selector(toggle)
        let label = paused ? "Resume recording" : "Pause recording"
        setAccessibilityLabel(label)
        toolTip = label
        needsDisplay = true
    }

    @objc private func toggle() {
        guard !isHidden else { return }
        onToggle?()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.setAlpha(isHighlighted ? 0.75 : 1)
        context.setFillColor(NSColor(hex: paused ? 0xD4FF62 : 0x1E2023).cgColor)
        context.fillEllipse(in: bounds)
        context.setFillColor((paused ? NSColor.black : NSColor.white).cgColor)
        context.translateBy(x: bounds.midX, y: bounds.midY)
        context.scaleBy(x: bounds.width / 28, y: bounds.height / 28)
        if paused {
            context.move(to: CGPoint(x: -4, y: -6))
            context.addLine(to: CGPoint(x: 6, y: 0))
            context.addLine(to: CGPoint(x: -4, y: 6))
            context.fillPath()
        } else {
            for x in [-5, 2] { context.fill(CGRect(x: x, y: -5, width: 3, height: 10)) }
        }
    }
}
