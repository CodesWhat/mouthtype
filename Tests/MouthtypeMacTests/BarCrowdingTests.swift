import AppKit
import Testing
@testable import MouthtypeMac

/// What sits beside what on a recording bar before and after the clock grows at ten minutes, and the other fixes from the
/// review of the bars and cards.
@MainActor
@Suite struct BarCrowdingTests {
    private static let readings: [TimeInterval] = [599, 600, 3599]
    private static let fractions = [Float](repeating: 1, count: 10)

    private func make(_ kind: PillSkinKind, _ scale: PillScale, dark: Bool = true) throws -> any PillSkinView {
        _ = NSApplication.shared
        FontRegistry.registerBundledFonts()
        let frame = NSRect(origin: .zero, size: PillGeometry.panelSize(for: kind, scale: scale))
        let skin = try PillSkinFactory.make(kind, frame: frame, scale: scale)
        skin.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        skin.viewDidChangeEffectiveAppearance()
        if let squircle = skin as? SquirclePillView { squircle.reduceMotionOverride = true }
        if let hifi = skin as? HiFiPillView { hifi.reduceMotionOverride = true }
        skin.appear(reduceMotion: true)
        return skin
    }

    private func hiFi(_ scale: PillScale) throws -> HiFiPillView {
        try #require(try make(.hifi, scale) as? HiFiPillView)
    }

    private func squircle(_ kind: PillSkinKind, _ scale: PillScale, dark: Bool = true) throws -> SquirclePillView {
        try #require(try make(kind, scale, dark: dark) as? SquirclePillView)
    }

    /// The word "Paused" as drawn, in the skin view's coordinates.
    private func pausedBox(_ skin: any PillSkinView) throws -> CGRect {
        func centred(_ frame: CGRect, _ width: CGFloat) -> CGRect {
            CGRect(x: frame.midX - width / 2, y: frame.minY, width: width, height: frame.height)
        }
        let body = skin.bodyFrame
        switch skin {
        case let skin as ClassicPillView: return centred(skin.pausedFrame, skin.pausedTextWidth)
        case let skin as GlassPillView: return centred(skin.pausedFrame, skin.pausedTextWidth)
        case let skin as NotchPillView: return centred(skin.pausedFrame, skin.pausedTextWidth)
        case let skin as SquirclePillView:
            return centred(skin.pausedFrame, skin.pausedTextWidth).offsetBy(dx: body.minX, dy: body.minY)
        default:
            return try #require(skin as? HiFiPillView).windowWordFrame.offsetBy(dx: body.minX, dy: body.minY)
        }
    }

    @Test(arguments: PillSkinKind.allCases, [PillScale.small, .standard, .large])
    func theClockGrowsWithoutCrowdingOrMovingAnything(kind: PillSkinKind, scale: PillScale) throws {
        if kind == .notch && scale != .small { return }
        for locked in [false, true] {
            for paused in [false, true] {
                let skin = try make(kind, scale)
                skin.showRecording(locked: locked)
                skin.showFractions(Self.fractions)
                skin.setElapsed(599)
                skin.setPaused(paused)
                let body = skin.bodyFrame, controls = skin.controlFrames
                for seconds in Self.readings {
                    skin.setElapsed(seconds)
                    let state = "\(kind) \(scale) locked \(locked) paused \(paused) at \(seconds)"
                    #expect(skin.bodyFrame == body, "\(state)")
                    #expect(skin.controlFrames == controls, "\(state)")
                    let clock = skin.clockFit?.frame
                    if let clock {
                        for control in controls.values { #expect(!control.intersects(clock.insetBy(dx: -3, dy: 0)), "\(state)") }
                    }
                    guard paused else { continue }
                    let word = try pausedBox(skin).insetBy(dx: -3, dy: 0)
                    if let clock { #expect(!word.intersects(clock), "\(state): \(word) \(clock)") }
                    for control in controls.values { #expect(!word.intersects(control), "\(state): \(word) \(control)") }
                }
            }
        }
    }

    @Test(arguments: [PillSkinKind.matrix, .minimal], [PillScale.small, .standard, .large])
    func theLongClockStopsShortOfTheCancelButton(kind: PillSkinKind, scale: PillScale) throws {
        let skin = try squircle(kind, scale)
        skin.showRecording(locked: true)
        let room: CGFloat = scale == .small ? 6 : scale == .standard ? 8 : 11
        let cancel = try #require(skin.controlFrames[.cancel])
        for seconds in Self.readings {
            skin.setElapsed(seconds)
            let clock = try #require(skin.clockFit)
            #expect(cancel.minX - (clock.frame.minX + clock.textWidth) >= room - 0.01, "\(seconds): \(clock) \(cancel)")
        }
    }

    @Test(arguments: [PillScale.small, .standard, .large], [false, true])
    func theHiFiMeterClockAndPadlockKeepThreePointsApart(scale: PillScale, locked: Bool) throws {
        let skin = try hiFi(scale)
        skin.showRecording(locked: locked)
        skin.showFractions(Self.fractions)
        skin.setElapsed(5)
        let full = skin.meterFrame.maxX
        for seconds in Self.readings {
            skin.setElapsed(seconds)
            let body = skin.bodyFrame
            let clock = try #require(skin.clockFit).frame.offsetBy(dx: -body.minX, dy: -body.minY)
            // Small's clock and Large's padlock would crowd the last column from ten minutes.
            let dropped = seconds >= 600 && (scale == .small || (scale == .large && locked))
            #expect((skin.meterFrame.maxX < full) == dropped, "\(seconds)")
            var left = skin.meterFrame.maxX
            #expect(skin.showsPadlock == (locked && scale != .small), "\(seconds)")
            if skin.showsPadlock {
                #expect(skin.padlockFrame.minX - left >= 3, "\(seconds)")
                left = skin.padlockFrame.maxX
            }
            #expect(clock.minX - left >= 3, "\(seconds): \(clock) after \(left)")
        }
        skin.beginProcessing()
        #expect(skin.meterFrame.maxX == full)
    }

    @Test(arguments: [PillScale.small, .standard, .large])
    func aPausedHiFiTakeShowsPausedAndNoPadlock(scale: PillScale) throws {
        let skin = try hiFi(scale)
        skin.showRecording(locked: true)
        for seconds in Self.readings {
            skin.setElapsed(seconds)
            skin.setPaused(true)
            #expect(skin.windowWord == "PAUSED" && !skin.showsPadlock, "\(seconds)")
            skin.setPaused(false)
            #expect(skin.showsPadlock == (scale != .small), "\(seconds)")
        }
    }

    @Test(arguments: [PillScale.small, .standard, .large])
    func theLightWindowKeepsItsCornerUnderALongError(scale: PillScale) throws {
        let skin = try squircle(.matrix, scale, dark: false)
        skin.showMessage(PillMessage("Transcription failed", detail: SquirclePillViewTests.longError, isError: true), overRecording: false)
        let path = try #require(skin.windowPath)
        let window = path.boundingBoxOfPath
        let inset = 6 * scale.factor
        let corners = window.insetBy(dx: inset, dy: inset)
        let sign = skin.warningBox
        for point in [
            CGPoint(x: corners.minX, y: corners.minY), CGPoint(x: corners.minX, y: corners.maxY),
            CGPoint(x: corners.maxX, y: corners.minY), CGPoint(x: corners.maxX, y: corners.maxY),
            CGPoint(x: sign.minX, y: sign.minY), CGPoint(x: sign.minX, y: sign.maxY),
            CGPoint(x: sign.maxX, y: sign.minY), CGPoint(x: sign.maxX, y: sign.maxY),
        ] {
            #expect(path.contains(point), "\(point) is outside \(window)")
        }
    }

    @Test func theStatusDotGlowsOnlyOnTheDarkBody() throws {
        for dark in [false, true] {
            let skin = try squircle(.matrix, .small, dark: dark)
            skin.showRecording(locked: false)
            #expect(skin.lampGlow == (dark ? 1 : 0))
        }
    }

    @Test(arguments: [PillSkinKind.matrix, .minimal], [PillScale.small, .standard, .large])
    func aShortMessageIsNoNarrowerThanTheHeldPill(kind: PillSkinKind, scale: PillScale) throws {
        let skin = try squircle(kind, scale)
        skin.showRecording(locked: false)
        let held = skin.bodyFrame.width
        for text in ["No", "Pasted", "Cancelled"] {
            skin.showMessage(PillMessage(text), overRecording: false)
            #expect(skin.bodyFrame.width >= held, "\(text): \(skin.bodyFrame.width) against \(held)")
        }
    }

    @Test(arguments: [PillSkinKind.hifi, .classic, .matrix, .notch], [PillScale.small, .standard, .large])
    func reducedMotionPagesThroughAllOfALongMessage(kind: PillSkinKind, scale: PillScale) throws {
        if kind == .notch && scale != .small { return }
        let skin = try make(kind, scale)
        let message =
            kind == .hifi
            ? PillMessage("Mouthtype is busy", detail: "Try again in a moment")
            : PillMessage(
                "Transcription failed", detail: SquirclePillViewTests.longError + " " + SquirclePillViewTests.longError, isError: true)
        skin.showMessage(message, overRecording: false)
        let distance = skin.messageScrollDistance, window = skin.messageScrollPage
        #expect(distance > 0 && window > 0)
        let duration = Marquee.duration(distance: distance, window: window, reduceMotion: true)
        var pages: [Int] = []
        for time in stride(from: 0, to: duration, by: 0.1) {
            let offset = Marquee.offset(distance: distance, window: window, at: time, reduceMotion: true)
            if pages.last != offset { pages.append(offset) }
        }
        #expect(pages.first == 0 && pages.last == -distance)
        // Each page overlaps the one before, so nothing falls between them.
        #expect(zip(pages, pages.dropFirst()).allSatisfy { $0 - $1 < window }, "\(pages) in \(window)")
        #expect(abs(duration - Double(pages.count) * Marquee.pageHold) < 0.001)
        let shown = PillController.shownFor(2.5, distance: distance, window: window, speed: skin.messageScrollSpeed, reduceMotion: true)
        #expect(shown >= duration)
    }

    @Test func cancelledSitsLevelInTheSmallHiFiWindow() throws {
        let skin = try hiFi(.small)
        skin.showMessage("Cancelled")
        let slot = try PillAssets.loadHiFi(.small).layout.text.message
        #expect(Int(skin.pillSize.height - skin.messageFrame.maxY) == slot.y)
    }

    @Test(arguments: [PillScale.small, .standard, .large], ["cancel", "cancel_lit"])
    func theHiFiCancelCrossIsTheSameEveryWayRound(scale: PillScale, sprite: String) throws {
        let image = try #require(try PillAssets.loadHiFi(scale).sprites[sprite])
        let side = image.width
        #expect(image.height == side)
        let bitmap = NSBitmapImageRep(cgImage: image)
        /// The cross is the only dark thing inside the cap's two bevels.
        func ink(_ x: Int, _ y: Int) -> Bool {
            (bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.brightnessComponent ?? 1) < 0.25
        }
        var drawn = 0
        for x in 2..<(side - 2) {
            for y in 2..<(side - 2) {
                if ink(x, y) { drawn += 1 }
                #expect(ink(x, y) == ink(side - 1 - x, y) && ink(x, y) == ink(x, side - 1 - y), "\(x), \(y)")
            }
        }
        #expect(drawn > 0)
    }

    private func card(_ card: DeliveryCard, scale: PillScale, readout: PillReadoutColour) throws -> HiFiCardView {
        _ = NSApplication.shared
        FontRegistry.registerBundledFonts()
        let view = DeliveryCardView(frame: .zero)
        view.configure(style: .hifi, scale: scale, embedded: false, readout: readout)
        view.render(CardViewState(card: card), typography: Typography.current())
        return try #require(view.hifi)
    }

    private func luminance(_ hex: String) throws -> CGFloat {
        let parts = try #require(PillLayout.color(hex: hex).components)
        let linear = parts.prefix(3).map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
    }

    @Test(arguments: PillReadoutColour.allCases, [PillScale.small, .standard, .large])
    func theLitButtonLabelReadsOnItsCap(readout: PillReadoutColour, scale: PillScale) throws {
        let hifi = try card(.pasteFailed("words"), scale: scale, readout: readout)
        let button = try #require(hifi.buttonViews[.copy])
        let ink = try luminance(button.litHex), cap = try luminance(hifi.assets.spec.colors.cap)
        #expect((max(ink, cap) + 0.05) / (min(ink, cap) + 0.05) >= 4.5, "\(button.litHex)")
    }

    @Test(arguments: [PillScale.small, .standard, .large])
    func theHiFiCountdownBarFillsItsWidth(scale: PillScale) throws {
        let hifi = try card(.cancelled(), scale: scale, readout: .amber)
        let bar = try #require(hifi.frames?.bar)
        let vfd = hifi.assets.metrics.vfd
        let pieces = (bar.w + vfd.barSegGap) / (vfd.barSegW + vfd.barSegGap)
        #expect(bar.w - (pieces * (vfd.barSegW + vfd.barSegGap) - vfd.barSegGap) <= 1)
    }
}
