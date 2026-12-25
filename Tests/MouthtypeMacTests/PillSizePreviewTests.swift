import AppKit
import Testing
@testable import MouthtypeMac

/// Writes the pill at each skin and size to PNG files when `MOUTHTYPE_PILL_SIZE_PREVIEWS` names a directory, through the
/// same offscreen layer rendering the settings pill preview uses. Without it the test only checks that rendering works.
@MainActor
@Suite struct PillSizePreviewTests {
    private static let fractions: [Float] = [0.2, 0.4, 0.6, 0.8, 0.5, 0.35, 0.65, 0.3, 0.2, 0.1]
    private static let backing: CGFloat = 2

    private enum Scene: String, CaseIterable {
        case recording, locked, paused, pausedLocked, processing, message, messageDetail, error
    }

    private func skinView(_ kind: PillSkinKind, scale: PillScale, size: CGSize) throws -> any PillSkinView {
        try PillSkinFactory.make(kind, frame: NSRect(origin: .zero, size: size), scale: scale)
    }

    private func render(_ kind: PillSkinKind, scale: PillScale, scene: Scene) throws -> CGImage {
        let canvas = PillGeometry.panelSize(for: scale)
        let view = try skinView(kind, scale: scale, size: canvas)
        view.appear(reduceMotion: true)
        switch scene {
        case .recording:
            view.showRecording(locked: false)
            view.showFractions(Self.fractions)
        case .locked:
            view.showRecording(locked: true)
            view.showFractions(Self.fractions)
            view.setElapsed(12)
        case .paused, .pausedLocked:
            view.showRecording(locked: scene == .pausedLocked)
            view.showFractions(Self.fractions)
            view.setElapsed(12)
            view.setPaused(true)
        case .processing:
            view.beginProcessing()
            view.updateProcessing(time: 0)
        case .message:
            view.showMessage(PillMessage("Cancelled"), overRecording: false)
        case .messageDetail:
            view.showMessage(PillMessage("Mouthtype is busy", detail: "Try again in a moment"), overRecording: false)
        case .error:
            view.showMessage(PillMessage("Paste failed", detail: "Your text is safe", isError: true), overRecording: false)
        }

        let pixels = (width: Int(canvas.width * Self.backing), height: Int(canvas.height * Self.backing))
        let context = try #require(
            CGContext(
                data: nil, width: pixels.width, height: pixels.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
        context.scaleBy(x: Self.backing, y: Self.backing)
        context.setFillColor(NSColor(hex: 0x8E96A3).cgColor)
        context.fill(CGRect(origin: .zero, size: canvas))
        view.renderOffscreen(in: context)
        return try #require(context.makeImage())
    }

    @Test func everySkinSizeAndSceneRendersAndOptionallyWritesPNGs() throws {
        _ = NSApplication.shared
        FontRegistry.registerBundledFonts()
        let directory = ProcessInfo.processInfo.environment["MOUTHTYPE_PILL_SIZE_PREVIEWS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let directory { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        for kind in PillSkinKind.allCases {
            for scale in [PillScale.small, .standard, .large] {
                for scene in Scene.allCases where kind != .notch || scale == .small {
                    let image = try render(kind, scale: scale, scene: scene)
                    #expect(image.width > 0 && image.height > 0)
                    guard let directory else { continue }
                    let name = "\(kind.rawValue)-\(scale)-\(scene.rawValue).png"
                    let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                    try data.write(to: directory.appendingPathComponent(name))
                }
            }
        }
    }
}
