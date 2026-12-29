import AppKit
import MouthtypeTestSupport
import Testing
@testable import MouthtypeMac

@Suite struct PillLayoutTests {
    private let assets = try! PillAssets.loadHiFi()
    private static let sizes: [(PillScale, PillLayout.Size)] = [
        (.small, .init(w: 146, h: 32)), (.standard, .init(w: 219, h: 48)), (.large, .init(w: 292, h: 64)),
    ]

    @Test(arguments: [PillScale.small, .standard, .large])
    func everyRectLiesInsideThePill(scale: PillScale) throws {
        let assets = try PillAssets.loadHiFi(scale)
        let layout = assets.layout
        let size = layout.size
        #expect(Self.sizes.contains { $0.0 == scale && $0.1 == size })
        #expect(layout.window.isInside(size))
        for (name, sprite) in layout.sprites {
            #expect(sprite.rect.isInside(size), "\(name)")
        }
        for column in layout.meter.segments {
            for segment in column { #expect(segment.isInside(size)) }
        }
        for slot in [layout.text.timer, layout.text.timerLocked, layout.text.message, layout.text.paused] {
            let height = layout.fonts[slot.font]?.cellHeight ?? 0
            #expect(PillLayout.Rect(x: slot.x, y: slot.y, w: slot.maxWidth, h: height).isInside(size))
        }
        #expect(assets.chassis.width == size.w && assets.chassis.height == size.h)
    }

    @Test(arguments: [PillScale.small, .standard, .large])
    func meterSegmentsStayInsideTheWindowAndNeverOverlap(scale: PillScale) throws {
        let layout = try PillAssets.loadHiFi(scale).layout
        let all = layout.meter.segments.flatMap { $0 }
        #expect(layout.meter.segments.count == layout.meter.columns)
        #expect(layout.meter.segments.allSatisfy { $0.count == layout.meter.segmentsPerColumn })
        #expect(layout.meter.rowTiers.count == layout.meter.segmentsPerColumn)
        for segment in all {
            let w = layout.window
            #expect(segment.x >= w.x && segment.y >= w.y && segment.x + segment.w <= w.x + w.w && segment.y + segment.h <= w.y + w.h)
        }
        for i in all.indices {
            for j in all.indices where j > i { #expect(!all[i].overlaps(all[j])) }
        }
    }

    @Test(arguments: [PillScale.small, .standard, .large])
    func textSlotsLieInsideTheWindowAndTheTimerFits(scale: PillScale) throws {
        let assets = try PillAssets.loadHiFi(scale)
        let layout = assets.layout
        let w = layout.window
        for slot in [layout.text.timer, layout.text.timerLocked, layout.text.message, layout.text.paused] {
            #expect(slot.x >= w.x && slot.x + slot.maxWidth <= w.x + w.w)
        }
        let clock = try #require(assets.fonts[layout.text.timerLocked.font])
        #expect(clock.width(of: "9:59") <= layout.text.timerLocked.maxWidth)
        // Under ten minutes nothing moves.
        for locked in [false, true] {
            let slot = locked ? layout.text.timerLocked : layout.text.timer
            #expect(layout.timerX(locked: locked, width: clock.width(of: "9:59")) == slot.x)
        }
        // Five characters stay in the window, clear of the meter.
        let meterEnd = try #require(layout.meter.segments.flatMap { $0 }.map { $0.x + $0.w }.max())
        let long = clock.width(of: "59:59")
        #expect(layout.timerX(locked: false, width: long) <= layout.text.timer.x)
        for locked in [false, true] {
            let x = layout.timerX(locked: locked, width: long)
            #expect(x > meterEnd)
            #expect(x + long < w.x + w.w)
        }
        // "PAUSED" ends at least 3 points before the clock beside it, at its longest too.
        if layout.pausedTimer {
            var face = try #require(assets.fonts[layout.text.paused.font]).metrics
            face.gap = layout.text.paused.gap ?? face.gap
            #expect(layout.text.paused.x + face.width(of: "PAUSED") + 3 <= layout.timerX(locked: true, width: long))
        }
        // Small has no padlock; Standard keeps it ahead of even a long reading.
        #expect((layout.sprites["padlock"] == nil) == (scale == .small))
        if scale == .standard {
            let padlock = try #require(layout.sprites["padlock"])
            let shift = layout.timerX(locked: true, width: long) - layout.text.timerLocked.x
            #expect(padlock.x + shift > meterEnd)
            #expect(padlock.x + padlock.w + shift < layout.timerX(locked: true, width: long))
        }
    }

    @Test(arguments: [PillScale.small, .standard, .large])
    func everyStateSpriteIsPresentAndStatePairsShareARect(scale: PillScale) throws {
        let assets = try PillAssets.loadHiFi(scale)
        let sprites = assets.layout.sprites
        for name in ["talk_up", "talk_down", "led_off", "led_on", "led_glow", "cancel", "cancel_lit", "stop", "stop_lit", "warn"] {
            #expect(sprites[name] != nil && assets.sprites[name] != nil, "\(name)")
        }
        for (a, b) in [("talk_up", "talk_down"), ("led_off", "led_on"), ("cancel", "cancel_lit"), ("stop", "stop_lit")] {
            #expect(sprites[a]?.rect == sprites[b]?.rect)
        }
        for (name, sprite) in sprites {
            #expect(assets.sprites[name]?.width == sprite.w && assets.sprites[name]?.height == sprite.h)
        }
    }

    @Test func colorsParseFromHex() {
        let c = PillLayout.color(hex: assets.layout.colors.segmentNormal)
        #expect(c.numberOfComponents == 4)
        #expect(PillLayout.color(hex: "#ff0000").components?.prefix(3) == [1, 0, 0])
    }
}

@Suite struct PillTimelineTests {
    @Test func timerTextIsMinutesAndPaddedSecondsAndClamps() {
        #expect(PillTimeline.timerText(seconds: 0) == "0:00")
        #expect(PillTimeline.timerText(seconds: 7) == "0:07")
        #expect(PillTimeline.timerText(seconds: 84) == "1:24")
        #expect(PillTimeline.timerText(seconds: 599) == "9:59")
        #expect(PillTimeline.timerText(seconds: 600) == "10:00")
        #expect(PillTimeline.timerText(seconds: 3599) == "59:59")
        #expect(PillTimeline.timerText(seconds: 5000) == "59:59")
        #expect(PillTimeline.timerText(seconds: -4) == "0:00")
    }

    @Test func ledIsSteadyWhileHeldAndBlinksAboutOnceASecondWhenLocked() {
        #expect(PillTimeline.ledOn(elapsed: 3.7, locked: false))
        #expect(PillTimeline.ledOn(elapsed: 0.1, locked: true))
        #expect(!PillTimeline.ledOn(elapsed: 0.6, locked: true))
        #expect(PillTimeline.ledOn(elapsed: 1.1, locked: true))
    }

    @Test func marqueeCentresWhatFitsAndScrollsWhatDoesNot() {
        #expect(Marquee.layout(textWidth: 53, windowWidth: 64) == .centered(offset: 5))
        #expect(Marquee.layout(textWidth: 64, windowWidth: 64) == .centered(offset: 0))
        #expect(Marquee.layout(textWidth: 143, windowWidth: 64) == .scrolling(distance: 79))
    }

    @Test func marqueeHoldsScrollsOnceAndStopsAtTheEnd() {
        #expect(Marquee.offset(distance: 79, window: 64, at: 0) == 0)
        #expect(Marquee.offset(distance: 79, window: 64, at: Marquee.hold) == 0)
        #expect(Marquee.offset(distance: 79, window: 64, at: Marquee.hold + 1) == -30)
        #expect(Marquee.offset(distance: 79, window: 64, at: 100) == -79)
        #expect(Marquee.duration(distance: 79, window: 64) > Marquee.hold * 2)
    }
}

@MainActor
@Suite(.serialized) struct PillClockFitTests {
    /// The skins that draw no clock.
    private static let clockless: Set<PillSkinKind> = [.classic, .glass]

    @Test func theLongestReadingFitsEverySkinAtEverySize() throws {
        _ = NSApplication.shared
        for kind in PillSkinKind.allCases {
            for size in PillSize.allCases {
                let scale = kind.scale(for: size, visibleWidth: 0)
                let frame = NSRect(origin: .zero, size: PillGeometry.panelSize(for: kind, scale: scale))
                for locked in [false, true] {
                    let skin = try PillSkinFactory.make(kind, frame: frame, scale: scale)
                    if let squircle = skin as? SquirclePillView { squircle.reduceMotionOverride = true }
                    skin.appear(reduceMotion: true)
                    skin.showRecording(locked: locked)
                    skin.setElapsed(599)
                    let body = skin.bodyFrame
                    skin.setElapsed(600)
                    #expect(skin.bodyFrame == body, "\(kind) \(size) moved at 10:00")
                    skin.setElapsed(3599)
                    #expect(skin.bodyFrame == body)
                    // Matrix and Minimal show REC, not a clock, while the key is held.
                    let shows = !Self.clockless.contains(kind) && (locked || kind == .hifi || kind == .notch)
                    #expect((skin.clockFit != nil) == shows, "\(kind) locked \(locked)")
                    guard let clock = skin.clockFit else { continue }
                    #expect(clock.textWidth <= clock.frame.width + 0.01, "\(kind) \(size) \(locked) \(clock)")
                    #expect(body.contains(clock.frame), "\(kind) \(size) \(clock.frame) \(body)")
                    for control in skin.controlFrames.values {
                        #expect(!control.intersects(clock.frame), "\(kind) \(size) \(clock.frame) \(control)")
                    }
                }
            }
        }
    }

    /// The light Matrix clock sits in a window, and a long reading keeps clear of its right edge.
    @Test(arguments: [PillScale.small, .standard, .large], [600, 3599])
    func aLongMatrixReadingLeavesThreePointsInsideTheWindow(scale: PillScale, seconds: Int) throws {
        _ = NSApplication.shared
        let frame = NSRect(origin: .zero, size: PillGeometry.panelSize(for: .matrix, scale: scale))
        let skin = try #require(try PillSkinFactory.make(.matrix, frame: frame, scale: scale) as? SquirclePillView)
        skin.reduceMotionOverride = true
        skin.appear(reduceMotion: true)
        skin.showRecording(locked: true)
        skin.setElapsed(599)
        let short = try #require(skin.clockFit)
        skin.setElapsed(TimeInterval(seconds))
        let long = try #require(skin.clockFit)
        let window = MatrixPillLayout.windowFrame(capsule: skin.bodyFrame, locked: true, metrics: .init(scale))
        #expect(window.maxX - (long.frame.minX + long.textWidth) >= 3 * scale.factor - 0.01, "\(window) \(long)")
        #expect(long.frame.minX == short.frame.minX)
        #expect(abs(long.frame.midY - short.frame.midY) <= 1 * scale.factor)
    }

    /// The next take starts short again on the same skin.
    @Test(arguments: [PillSkinKind.matrix, .minimal, .hifi, .notch], [PillScale.small, .standard, .large])
    func aClockThatShowedFiveCharactersGoesBackToFour(kind: PillSkinKind, scale: PillScale) throws {
        _ = NSApplication.shared
        func skin() throws -> any PillSkinView {
            let frame = NSRect(origin: .zero, size: PillGeometry.panelSize(for: kind, scale: scale))
            let skin = try PillSkinFactory.make(kind, frame: frame, scale: scale)
            if let squircle = skin as? SquirclePillView { squircle.reduceMotionOverride = true }
            skin.appear(reduceMotion: true)
            skin.showRecording(locked: true)
            return skin
        }
        let fresh = try skin()
        fresh.setElapsed(5)
        let used = try skin()
        used.setElapsed(3599)
        used.beginProcessing()
        used.showRecording(locked: true)
        used.setElapsed(5)
        let expected = try #require(fresh.clockFit), actual = try #require(used.clockFit)
        #expect(actual.frame == expected.frame)
        #expect(actual.textWidth == expected.textWidth)
    }

    @Test(arguments: [PillScale.small, .standard, .large])
    func theHiFiClockIsBackAfterReducedMotionProcessing(scale: PillScale) throws {
        _ = NSApplication.shared
        let frame = NSRect(origin: .zero, size: PillGeometry.panelSize(for: .hifi, scale: scale))
        let skin = try #require(try PillSkinFactory.make(.hifi, frame: frame, scale: scale) as? HiFiPillView)
        skin.reduceMotionOverride = true
        skin.appear(reduceMotion: true)
        skin.showRecording(locked: true)
        skin.setElapsed(5)
        skin.beginProcessing()
        #expect(skin.windowWord == "WORKING")
        skin.showRecording(locked: true)
        skin.setElapsed(1)
        // Before any level has arrived.
        #expect(skin.windowWord == nil)
        #expect(skin.clockFit != nil)
        #expect(skin.controlFrames.count == 2)
    }

    @Test(arguments: [PillScale.small, .standard, .large])
    func theHiFiPadlockIsBackInItsPlaceOnTheNextTake(scale: PillScale) throws {
        _ = NSApplication.shared
        let frame = NSRect(origin: .zero, size: PillGeometry.panelSize(for: .hifi, scale: scale))
        let skin = try #require(try PillSkinFactory.make(.hifi, frame: frame, scale: scale) as? HiFiPillView)
        skin.showRecording(locked: true)
        skin.setElapsed(5)
        // Small has no padlock; Large keeps it through a long reading, the meter giving up a column for it.
        #expect(skin.showsPadlock == (scale != .small))
        guard scale != .small else { return }
        let home = skin.padlockFrame
        skin.setElapsed(3599)
        #expect(skin.showsPadlock)
        #expect(skin.padlockFrame.minX < home.minX)
        // The take ends, and the next one is held before it is locked.
        skin.beginProcessing()
        skin.showRecording(locked: false)
        skin.showRecording(locked: true)
        #expect(skin.padlockFrame == home)
        skin.setElapsed(5)
        #expect(skin.padlockFrame == home)
        // A pill that went away without processing keeps its old reading until the next one arrives.
        skin.setElapsed(3599)
        skin.showRecording(locked: false)
        skin.showRecording(locked: true)
        skin.setElapsed(5)
        #expect(skin.padlockFrame == home)
    }

    @Test func aPausedLongReadingStaysClearOfThePauseButton() throws {
        _ = NSApplication.shared
        for kind in PillSkinKind.allCases where !Self.clockless.contains(kind) {
            for size in PillSize.allCases {
                let name = TestDefaults.name("clock-pill")
                let defaults = try #require(TestDefaults.suite(name))
                PillSkinPreference.set(kind, in: defaults)
                PillSizePreference.set(size, in: defaults)
                let pill = PillController(level: { .silence }, defaults: defaults)
                defer { pill.hide(); pill.panel.orderOut(nil) }
                pill.showRecording()
                pill.showHandsFree()
                pill.setRecordingPaused(true)
                pill.skin.setElapsed(3599)
                // Small Hi-Fi has no room for a clock beside "PAUSED".
                if kind == .hifi && size == .small {
                    #expect(pill.skin.clockFit == nil)
                    continue
                }
                let clock = try #require(pill.skin.clockFit)
                #expect(!pill.host.pauseButton.isHidden)
                #expect(!clock.frame.intersects(pill.host.pauseButton.frame), "\(kind) \(size)")
            }
        }
    }
}
