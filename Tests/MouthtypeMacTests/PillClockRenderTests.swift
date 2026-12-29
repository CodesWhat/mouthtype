import AppKit
import MouthtypeTestSupport
import QuartzCore
import Testing
@testable import MouthtypeMac

/// Offscreen renders of every skin's recording clock, held, locked and paused, and of the pause and resume button beside
/// each, written only when `MOUTHTYPE_CLOCK_RENDERS` names a directory. `MOUTHTYPE_CLOCK_SECONDS` picks the readings,
/// comma separated.
@MainActor
@Suite(.serialized) struct PillClockRenderTests {
    private static let pixelsPerPoint: CGFloat = 2

    @Test func optionalClockRenders() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let directory = environment["MOUTHTYPE_CLOCK_RENDERS"] else { return }
        _ = NSApplication.shared
        let seconds = (environment["MOUTHTYPE_CLOCK_SECONDS"] ?? "599,600,3599").split(separator: ",").compactMap { Int($0) }
        let root = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        for dark in [false, true] {
            let appearance = dark ? "dark" : "light"
            var rows: [(name: String, images: [CGImage])] = []
            for kind in PillSkinKind.allCases {
                for size in [PillSize.small, .standard, .large] {
                    if kind == .notch, size == .large { continue }
                    for (state, locked, paused) in [
                        ("held", false, false), ("locked", true, false), ("paused", false, true), ("pausedLocked", true, true),
                    ] {
                        let name = "\(kind.rawValue)-\(size.rawValue)-\(state)"
                        var images: [CGImage] = []
                        for second in seconds {
                            let image = try render(kind, size: size, locked: locked, paused: paused, dark: dark, seconds: second)
                            try write(image, to: root.appendingPathComponent("\(name)-\(appearance)-\(second).png"))
                            images.append(image)
                        }
                        rows.append((name, images))
                    }
                }
            }
            try write(try sheet(rows, seconds: seconds, dark: dark), to: root.appendingPathComponent("contact-\(appearance).png"))
        }
    }

    @Test func optionalPauseButtonRenders() throws {
        guard let directory = ProcessInfo.processInfo.environment["MOUTHTYPE_CLOCK_RENDERS"] else { return }
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for dark in [false, true] {
            for kind in PillSkinKind.allCases {
                for size in [PillSize.small, .standard, .large] {
                    if kind == .notch, size == .large { continue }
                    let defaults = try #require(TestDefaults.suite(TestDefaults.name("pause-renders")))
                    PillSkinPreference.set(kind, in: defaults)
                    PillSizePreference.set(size, in: defaults)
                    let pill = PillController(level: { .silence }, defaults: defaults)
                    defer { pill.hide(); pill.panel.orderOut(nil) }
                    pill.skin.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    pill.skin.viewDidChangeEffectiveAppearance()
                    if let squircle = pill.skin as? SquirclePillView { squircle.reduceMotionOverride = true }
                    pill.showRecording()
                    for paused in [false, true] {
                        pill.setRecordingPaused(paused)
                        pill.skin.showFractions([0.1, 0.25, 0.45, 0.7, 0.95, 0.6, 0.85, 0.5, 0.3, 0.05])
                        let image = try render(beside: pill, dark: dark)
                        let name = "pause-button-\(kind.rawValue)-\(size.rawValue)-\(paused ? "resume" : "pause")"
                        try write(image, to: root.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
                    }
                }
            }
        }
    }

    /// The pill with the round button beside it, which the pill's own host view draws.
    private func render(beside pill: PillController, dark: Bool) throws -> CGImage {
        let button = pill.host.pauseButton
        let margin = 8 * pill.pillScale.factor
        let crop = pill.skin.bodyFrame.union(button.frame).insetBy(dx: -margin, dy: -margin).integral
        let context = try bitmap(width: crop.width * Self.pixelsPerPoint, height: crop.height * Self.pixelsPerPoint)
        context.setFillColor(backdrop(dark: dark))
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        context.scaleBy(x: Self.pixelsPerPoint, y: Self.pixelsPerPoint)
        context.translateBy(x: -crop.minX, y: -crop.minY)
        pill.skin.renderOffscreen(in: context)
        let drawn = try #require(button.bitmapImageRepForCachingDisplay(in: button.bounds))
        button.cacheDisplay(in: button.bounds, to: drawn)
        context.draw(try #require(drawn.cgImage), in: button.frame)
        return try #require(context.makeImage())
    }

    private func render(_ kind: PillSkinKind, size: PillSize, locked: Bool, paused: Bool, dark: Bool, seconds: Int) throws -> CGImage {
        let scale = kind.scale(for: size, visibleWidth: 0)
        let frame = NSRect(origin: .zero, size: PillGeometry.panelSize(for: kind, scale: scale))
        let view = try PillSkinFactory.make(kind, frame: frame, scale: scale)
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        if let squircle = view as? SquirclePillView { squircle.reduceMotionOverride = true }
        view.appear(reduceMotion: true)
        view.showRecording(locked: locked)
        view.showFractions([0.1, 0.25, 0.45, 0.7, 0.95, 0.6, 0.85, 0.5, 0.3, 0.05])
        view.setElapsed(TimeInterval(seconds))
        view.setPaused(paused)
        view.layoutSubtreeIfNeeded()

        let margin = 8 * scale.factor
        let crop = view.bodyFrame.insetBy(dx: -margin, dy: -margin).integral
        let context = try bitmap(width: crop.width * Self.pixelsPerPoint, height: crop.height * Self.pixelsPerPoint)
        context.setFillColor(backdrop(dark: dark))
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        context.scaleBy(x: Self.pixelsPerPoint, y: Self.pixelsPerPoint)
        context.translateBy(x: -crop.minX, y: -crop.minY)
        view.renderOffscreen(in: context)
        return try #require(context.makeImage())
    }

    private func backdrop(dark: Bool) -> CGColor {
        CGColor(srgbRed: dark ? 0.16 : 0.82, green: dark ? 0.17 : 0.83, blue: dark ? 0.2 : 0.86, alpha: 1)
    }

    private func bitmap(width: CGFloat, height: CGFloat) throws -> CGContext {
        try #require(
            CGContext(
                data: nil, width: Int(width), height: Int(height), bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    }

    /// One row per skin, size and lock state, one column per reading, at the renders' own pixel size.
    private func sheet(_ rows: [(name: String, images: [CGImage])], seconds: [Int], dark: Bool) throws -> CGImage {
        let label = 210, gap = 12, header = 24
        let column = rows.flatMap { $0.images.map(\.width) }.max() ?? 0
        let width = label + seconds.count * (column + gap)
        let height = header + rows.reduce(0) { $0 + ($1.images.map(\.height).max() ?? 0) + gap }
        let context = try bitmap(width: CGFloat(width), height: CGFloat(height))
        context.setFillColor(backdrop(dark: dark))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: dark ? NSColor.white : NSColor.black,
        ]
        for (index, second) in seconds.enumerated() {
            NSAttributedString(string: "\(second) s", attributes: attributes)
                .draw(at: CGPoint(x: label + index * (column + gap), y: height - header + 4))
        }
        var top = height - header
        for row in rows {
            let rowHeight = row.images.map(\.height).max() ?? 0
            NSAttributedString(string: row.name, attributes: attributes).draw(at: CGPoint(x: 8, y: top - rowHeight / 2 - 8))
            for (index, image) in row.images.enumerated() {
                context.draw(
                    image, in: CGRect(x: label + index * (column + gap), y: top - image.height, width: image.width, height: image.height))
            }
            top -= rowHeight + gap
        }
        return try #require(context.makeImage())
    }

    private func write(_ image: CGImage, to url: URL) throws {
        let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try data.write(to: url)
    }
}
