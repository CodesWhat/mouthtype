import AppKit
import SwiftUI

/// The main window's size on a given screen: the drawn size and minimum, each cut down to a screen that is smaller.
struct SettingsWindowFit: Equatable {
    var content: NSSize
    var minimum: NSSize

    init(visible: NSSize?) {
        func cut(_ size: NSSize) -> NSSize {
            guard let visible else { return size }
            return NSSize(width: min(size.width, visible.width), height: min(size.height, visible.height))
        }
        content = cut(SettingsTheme.windowSize)
        minimum = cut(SettingsTheme.minimumSize)
    }

    /// `frame` shrunk and moved until it lies inside `visible`.
    static func frame(_ frame: NSRect, within visible: NSRect) -> NSRect {
        let width = min(frame.width, visible.width), height = min(frame.height, visible.height)
        return NSRect(
            x: min(max(frame.minX, visible.minX), visible.maxX - width),
            y: min(max(frame.minY, visible.minY), visible.maxY - height), width: width, height: height)
    }
}

/// The button beside the traffic lights. An AppKit button, so it takes focus with Keyboard navigation off too and clicks in the
/// titlebar area reach it.
struct SidebarToggle: NSViewRepresentable {
    static let size = CGSize(width: 28, height: 24)
    /// Top left in the header strip, centring the icon where it is drawn.
    static let origin = CGPoint(x: 91, y: 11)

    var hidden: Bool

    static func label(hidden: Bool) -> String { hidden ? "Show sidebar" : "Hide sidebar" }

    func makeNSView(context: Context) -> SidebarToggleButton { SidebarToggleButton() }

    func updateNSView(_ button: SidebarToggleButton, context: Context) {
        let label = Self.label(hidden: hidden)
        button.setAccessibilityLabel(label)
        button.toolTip = label
    }
}

final class SidebarToggleButton: NSButton {
    init() {
        super.init(frame: NSRect(origin: .zero, size: SidebarToggle.size))
        image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
        imagePosition = .imageOnly
        isBordered = false
        setButtonType(.momentaryChange)
        contentTintColor = DesignPalette.NS.sideGlyph
        identifier = NSUserInterfaceItemIdentifier("sidebar-toggle")
        action = #selector(SettingsNSWindow.toggleMouthtypeSidebar(_:))
    }

    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { false }
    /// The same ring the other controls get, round the button. The default follows the icon's shape and paints it blue.
    private var ringShape: NSBezierPath { NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6) }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { ringShape.fill() }
    /// The frame is the drawn hit area, with no AppKit bezel margin around it.
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }
    override var intrinsicContentSize: NSSize { SidebarToggle.size }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        target = window as? SettingsNSWindow
    }
}

/// The empty part of the header strip: drags the window, and a double click does what a titlebar double click is set to do.
struct WindowDragStrip: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowDragView { WindowDragView() }
    func updateNSView(_ view: WindowDragView, context: Context) {}
}

final class WindowDragView: NSView {
    /// The System Settings choice for double-clicking a titlebar. Injectable so tests don't read the real preference.
    var doubleClickAction: () -> String? = { UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") }

    override var mouseDownCanMoveWindow: Bool { false }
    /// The header drags the window even while another window is key, as a titlebar does.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard event.clickCount == 2 else {
            window?.performDrag(with: event)
            return
        }
        switch doubleClickAction() {
        case "Minimize": window?.performMiniaturize(nil)
        case "None": break
        default: window?.performZoom(nil)
        }
    }
}
