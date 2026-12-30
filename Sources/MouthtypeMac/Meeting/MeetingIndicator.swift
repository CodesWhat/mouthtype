import AppKit
import SwiftUI

/// The panel that stays up for exactly as long as a meeting records. It has no close control, and it never takes focus.
@MainActor final class MeetingIndicator {
    struct Reading: Equatable {
        var elapsed: TimeInterval = 0
        var isNearingLimit = false
        var isComputerSilent = false
    }

    static let margin: CGFloat = 16

    /// Nil while the panel is down.
    private(set) var reading: Reading?
    var isShown: Bool { reading != nil }
    let panel: PillPanel
    var onStop: @MainActor () -> Void = {}
    /// Tests replace these three, so nothing comes up on a real screen. The first screen is the one it starts on.
    var orderIn: (NSPanel) -> Void = { $0.orderFrontRegardless() }
    var orderOut: (NSPanel) -> Void = { $0.orderOut(nil) }
    var screensSource: () -> [NSRect] = {
        ([NSScreen.main].compactMap { $0 } + NSScreen.screens).map(\.visibleFrame)
    }
    private let host: MeetingIndicatorHost
    /// Where its top right corner was left, so a dragged panel comes back to the same place.
    private var corner: NSPoint?

    init() {
        host = MeetingIndicatorHost(rootView: MeetingIndicatorView(reading: Reading(), stop: {}))
        host.sizingOptions = [.intrinsicContentSize]
        panel = PillPanel(
            contentRect: NSRect(x: 0, y: 0, width: MeetingIndicatorView.width, height: 1),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Meeting recording"
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        // Hiding the app leaves it up.
        panel.canHide = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.contentView = host
    }

    func show(_ reading: Reading) {
        guard reading != self.reading else { return }
        let wasUp = self.reading != nil
        self.reading = reading
        host.rootView = MeetingIndicatorView(reading: reading, stop: { [weak self] in self?.onStop() })
        place(wasUp: wasUp)
        if !wasUp { orderIn(panel) }
    }

    func hide() {
        guard reading != nil else { return }
        reading = nil
        corner = NSPoint(x: panel.frame.maxX, y: panel.frame.maxY)
        orderOut(panel)
    }

    /// Sizes the panel to its words, keeping the top right corner where it is.
    private func place(wasUp: Bool) {
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let screens = screensSource()
        var top = wasUp ? NSPoint(x: panel.frame.maxX, y: panel.frame.maxY) : corner
        // A corner on a display that has gone would leave the panel nowhere to be seen.
        if let point = top, !screens.contains(where: { $0.insetBy(dx: -1, dy: -1).contains(NSPoint(x: point.x - 1, y: point.y - 1)) }) {
            top = nil
        }
        let start = top ?? screens.first.map { NSPoint(x: $0.maxX - Self.margin, y: $0.maxY - Self.margin) } ?? .zero
        panel.setFrame(NSRect(x: start.x - size.width, y: start.y - size.height, width: size.width, height: size.height), display: true)
    }
}

/// Stop works on the first click, though the panel is never key.
private final class MeetingIndicatorHost: NSHostingView<MeetingIndicatorView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Nothing in it moves, so there is nothing for Reduce Motion to turn off. The palette steps up for Increase Contrast.
struct MeetingIndicatorView: View {
    static let width: CGFloat = 300
    static let silentLine =
        "No sound from this Mac yet. If someone is talking, allow Mouthtype under System Settings > Privacy & Security > Screen & System Audio Recording."
    static var limitLine: String { "Stops by itself at \(MeetingController.limitText)." }

    let reading: MeetingIndicator.Reading
    var stop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle().fill(DesignPalette.danger).frame(width: 9, height: 9).accessibilityHidden(true)
                HStack(spacing: 8) {
                    Text("Recording meeting").font(DesignFont.sans(DesignFont.body, .medium)).foregroundStyle(DesignPalette.ink)
                    Text(Self.clock(reading.elapsed)).font(DesignFont.mono(DesignFont.detail)).monospacedDigit()
                        .foregroundStyle(DesignPalette.ink2)
                }
                .fixedSize().accessibilityElement(children: .combine)
                Spacer(minLength: 0)
                Button("Stop", action: stop).buttonStyle(.designSecondary).fixedSize().accessibilityLabel("Stop meeting recording")
            }
            if reading.isNearingLimit { line(Self.limitLine, color: DesignPalette.ink2) }
            if reading.isComputerSilent { line(Self.silentLine, color: DesignPalette.warningText) }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(width: Self.width, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(DesignPalette.surface))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DesignPalette.hair, lineWidth: 1))
        .gesture(WindowDragGesture())
        .allowsWindowActivationEvents(true)
    }

    private func line(_ text: String, color: Color) -> some View {
        Text(text).font(DesignFont.sans(DesignFont.caption)).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }

    /// 4:05, then 1:02:03 from an hour on.
    static func clock(_ elapsed: TimeInterval) -> String {
        let whole = max(0, Int(elapsed))
        let (hours, minutes, seconds) = (whole / 3600, whole / 60 % 60, whole % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, seconds) : String(format: "%d:%02d", minutes, seconds)
    }
}
