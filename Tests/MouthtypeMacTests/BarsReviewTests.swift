import Testing
import AppKit
import MouthtypeTestSupport
@testable import MouthtypeMac

@MainActor
private final class SilentAnnouncer: Announcer {
    func announce(_ text: String) {}
}

@MainActor
private final class IgnoredClipboard: ClipboardWriting {
    func write(_ text: String) {}
}

/// Two displays side by side, and the pointer. A card opened on the left one has to stay there.
@MainActor
private final class Desk {
    static func display(_ id: UInt32, x: CGFloat) -> PillPlacement.Screen {
        PillPlacement.Screen(
            frame: CGRect(x: x, y: 0, width: 1500, height: 900), visibleFrame: CGRect(x: x, y: 0, width: 1500, height: 870), id: id)
    }

    let left = Desk.display(1, x: 0)
    let right = Desk.display(2, x: 1500)
    var screens: [PillPlacement.Screen] = []
    var pointer = CGPoint(x: 700, y: 400)
    let pill: PillController
    let cards = DeliveryCardController()
    let presenter: DeliveryCardPresenter

    init(_ kind: PillSkinKind, position: PillPosition) throws {
        _ = NSApplication.shared
        let defaults = try #require(TestDefaults.suite(TestDefaults.name("two-displays")))
        PillSkinPreference.set(kind, in: defaults)
        PillPositionPreference.set(position, in: defaults)
        pill = PillController(level: { .silence }, defaults: defaults)
        presenter = DeliveryCardPresenter(surface: cards, clipboard: IgnoredClipboard(), clock: FakeClock(start: 0))
        presenter.announcer = SilentAnnouncer()
        screens = [left, right]
        pill.screensSource = { [weak self] in self?.screens ?? [] }
        pill.pointerSource = { [weak self] in self?.pointer ?? .zero }
        cards.defaults = defaults
        cards.anchor = { [weak pill] in pill?.cardAnchor(keeping: $0) }
        // What the dictation controller does when a card with a line arrives.
        presenter.onCardChange = { [weak pill] card in if card != nil { pill?.hide() } }
    }

    func end() {
        presenter.dismiss()
        pill.hide()
        pill.panel.orderOut(nil)
        cards.panel.orderOut(nil)
    }
}

@MainActor
@Suite(.serialized) struct BarsReviewTests {
    @Test(arguments: [PillSkinKind.classic, .notch])
    func aCardStaysOnTheDisplayItOpenedOn(kind: PillSkinKind) throws {
        let desk = try Desk(kind, position: .top)
        defer { desk.end() }
        desk.pill.showProcessing(cancellable: true)
        desk.pointer = CGPoint(x: 2200, y: 400)
        desk.presenter.present(.pasteFailed("words"))
        #expect(desk.pill.state == .hidden)
        #expect(desk.cards.panel.frame.midX == 750)
        desk.presenter.perform(.copy)
        #expect(desk.cards.panel.frame.midX == 750)

        // Its display is unplugged: it moves to the one that is left.
        desk.screens = [desk.right]
        desk.cards.screensChanged()
        #expect(desk.cards.panel.frame.midX == 2250)
    }

    @Test(arguments: [PillSkinKind.matrix, .minimal])
    func aFoldedCardLeavesAnUnpluggedDisplay(kind: PillSkinKind) throws {
        let desk = try Desk(kind, position: .bottom)
        defer { desk.end() }
        desk.presenter.present(.pasteFailed("words"))
        #expect(desk.cards.isMerged && desk.pill.panel.frame.midX == 750)
        desk.screens = [desk.right]
        desk.pill.screensChanged()
        #expect(desk.pill.panel.frame.midX == 2250 && desk.pill.isGrown)
    }

    @Test func anIdenticalCardThatReplacesItselfStartsItsRingAgain() throws {
        let desk = try Desk(.classic, position: .bottom)
        defer { desk.end() }
        desk.presenter.present(.needsAccessibility("words"))
        let first = try #require(desk.cards.view.countdownStart)
        Thread.sleep(forTimeInterval: 0.05)
        desk.presenter.present(.needsAccessibility("words"))
        #expect(try #require(desk.cards.view.countdownStart) > first)
    }

    @Test(arguments: [PillSkinKind.classic, .glass, .matrix, .minimal, .notch], [PillSize.small, .standard, .large])
    func theWordPausedFitsInsideThePill(kind: PillSkinKind, size: PillSize) throws {
        _ = NSApplication.shared
        let defaults = try #require(TestDefaults.suite(TestDefaults.name("paused-fits")))
        PillSkinPreference.set(kind, in: defaults)
        PillSizePreference.set(size, in: defaults)
        let pill = PillController(level: { .silence }, defaults: defaults)
        defer { pill.hide(); pill.panel.orderOut(nil) }
        for locked in [false, true] {
            if locked { pill.showHandsFree() } else { pill.showRecording() }
            pill.setRecordingPaused(true)
            let (frame, text): (CGRect, CGFloat)
            switch pill.skin {
            case let skin as ClassicPillView: (frame, text) = (skin.pausedFrame, skin.pausedTextWidth)
            case let skin as GlassPillView: (frame, text) = (skin.pausedFrame, skin.pausedTextWidth)
            case let skin as SquirclePillView: (frame, text) = (skin.pausedFrame, skin.pausedTextWidth)
            case let skin as NotchPillView: (frame, text) = (skin.pausedFrame, skin.pausedTextWidth)
            default: (frame, text) = (.zero, 1)
            }
            #expect(text > 0 && frame.width >= text, "\(locked ? "locked" : "held"): \(text) in \(frame.width)")
            pill.setRecordingPaused(false)
        }
    }

    @Test(arguments: [PillScale.small, .standard, .large])
    func aHiFiTitleStaysWholeInTheTitleBar(scale: PillScale) throws {
        _ = NSApplication.shared
        FontRegistry.registerBundledFonts()
        let view = DeliveryCardView(frame: .zero)
        view.configure(style: .hifi, scale: scale, embedded: false, readout: .amber)
        let card = DeliveryCard.rememberSpelling(SpellingPair(heard: "Shawn", corrected: "Sean"))
        view.render(CardViewState(card: card), typography: Typography.current())
        let hifi = try #require(view.hifi)
        let frames = try #require(hifi.frames)
        #expect(hifi.titleLines.joined(separator: " ") == "REMEMBER THIS SPELLING?")
        #expect(hifi.lines.map(HiFiCardText.text(of:)) == ["Shawn \u{2192} Sean"])
        // The bar grows by a line for each extra line of title, and the text window starts under it.
        let m = hifi.assets.metrics
        let line = hifi.assets.labelFont.metrics.cellHeight + m.vfd.lineGap
        #expect(try #require(frames.vfd).y == m.titleBar + m.vfd.gapTop + (hifi.titleLines.count - 1) * line)
        if scale == .small { #expect(hifi.titleLines.count == 2) }
    }

    @Test(arguments: [PillScale.small, .standard, .large])
    func aHiFiCardWithNoTextHoldsOnlyTheCountdownBar(scale: PillScale) throws {
        _ = NSApplication.shared
        FontRegistry.registerBundledFonts()
        let view = DeliveryCardView(frame: .zero)
        view.configure(style: .hifi, scale: scale, embedded: false, readout: .amber)
        view.render(CardViewState(card: .cancelled()), typography: Typography.current())
        let hifi = try #require(view.hifi)
        let m = hifi.assets.metrics
        #expect(hifi.lines.isEmpty && hifi.vfdLinesVisible == 0)
        #expect(try #require(hifi.frames?.vfd).h == 2 * (m.vfd.ring + m.vfd.padY) + m.vfd.barH)
    }

    /// The notch pill hangs from the top of its canvas, so a crop measured upside down came out blank.
    @Test(arguments: [PreviewWallpaper.light, .dark])
    func theNotchTileShowsItsPill(wallpaper: PreviewWallpaper) throws {
        _ = NSApplication.shared
        let image = try #require(PillTileImage.image(skin: .notch, readout: .default, wallpaper: wallpaper))
        let cg = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let bitmap = NSBitmapImageRep(cgImage: cg)
        var drawn = 0
        for x in 0..<bitmap.pixelsWide {
            for y in 0..<bitmap.pixelsHigh where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.9 { drawn += 1 }
        }
        #expect(drawn > bitmap.pixelsWide * bitmap.pixelsHigh / 2)
    }

    /// The three longest-lived messages stay up no more than a tenth longer than before the redraw.
    @Test(arguments: [PillSize.small, .standard, .large])
    func longMessagesLeaveAboutAsSoonAsTheyUsedTo(size: PillSize) throws {
        _ = NSApplication.shared
        let defaults = try #require(TestDefaults.suite(TestDefaults.name("marquee-time")))
        PillSkinPreference.set(.hifi, in: defaults)
        PillSizePreference.set(size, in: defaults)
        let pill = PillController(level: { .silence }, defaults: defaults)
        defer { pill.hide(); pill.panel.orderOut(nil) }
        let messages: [(PillMessage, old: TimeInterval)] = [
            (PillMessage("Microphone access needed", detail: "Allow it in System Settings", isError: true), 10.1),
            (PillMessage("Chosen microphone unavailable", detail: "Choose an input in Mouthtype Settings", isError: true), 13.1),
            (PillMessage("Mouthtype is busy", detail: "Try again in a moment"), 7.5),
        ]
        for (message, old) in messages {
            pill.showMessage(message, duration: 2.5)
            let distance = pill.skin.messageScrollDistance
            #expect(distance > 0)
            let shown = PillController.shownFor(
                2.5, distance: distance, window: pill.skin.messageScrollPage, speed: pill.skin.messageScrollSpeed, reduceMotion: false)
            #expect(shown <= old * 1.1, "\(message.headline): \(shown)s against \(old)s")
        }
    }

    @Test(arguments: [PillSize.small, .standard, .large])
    func cancelledIsDrawnWholeAtEverySize(size: PillSize) throws {
        _ = NSApplication.shared
        let defaults = try #require(TestDefaults.suite(TestDefaults.name("cancelled-fits")))
        PillSkinPreference.set(.hifi, in: defaults)
        PillSizePreference.set(size, in: defaults)
        let pill = PillController(level: { .silence }, defaults: defaults)
        defer { pill.hide(); pill.panel.orderOut(nil) }
        pill.showMessage("Cancelled", duration: 2.5)
        #expect(pill.skin.messageScrollDistance == 0)
    }

    @Test func aCardWithNoArtForItsSizeDrawsAsClassic() throws {
        _ = NSApplication.shared
        let view = DeliveryCardView(frame: .zero)
        let card = CardViewState(card: .pasteFailed("words"))
        view.configure(style: .hifi, scale: .small, embedded: false)
        view.render(card, typography: Typography.current())
        #expect(view.showsHiFi)
        view.hifiAssets = { _ in nil }
        view.configure(style: .hifi, scale: .large, embedded: false)
        view.render(card, typography: Typography.current())
        #expect(view.hifi == nil && !view.showsHiFi && view.faceSize != .zero)
    }

    /// A pill up on a big display doesn't lend its size to a card that sits on a small one.
    @Test func aCardOnAnotherDisplayIsSizedForThatDisplay() throws {
        _ = NSApplication.shared
        let defaults = try #require(TestDefaults.suite(TestDefaults.name("card-other-display")))
        PillSkinPreference.set(.hifi, in: defaults)
        PillSizePreference.set(.automatic, in: defaults)
        let big = PillPlacement.Screen(
            frame: CGRect(x: 0, y: 0, width: 3440, height: 1440), visibleFrame: CGRect(x: 0, y: 0, width: 3440, height: 1415), id: 1)
        let small = PillPlacement.Screen(
            frame: CGRect(x: 3440, y: 0, width: 1280, height: 800), visibleFrame: CGRect(x: 3440, y: 0, width: 1280, height: 775), id: 2)
        let pill = PillController(level: { .silence }, defaults: defaults)
        pill.screensSource = { [big, small] }
        pill.pointerSource = { CGPoint(x: 1000, y: 700) }
        defer { pill.hide(); pill.panel.orderOut(nil) }
        pill.showRecording()
        let there = PillSkinKind.hifi.scale(for: .automatic, visibleWidth: small.visibleFrame.width)
        #expect(pill.pillScale != there)
        #expect(pill.cardAnchor(keeping: big.id)?.scale == pill.pillScale)
        #expect(pill.cardAnchor(keeping: small.id)?.scale == there)
    }
}
