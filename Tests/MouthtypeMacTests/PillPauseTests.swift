import AppKit
import MouthtypeTestSupport
import Testing
@testable import MouthtypeMac

@MainActor
@Suite(.serialized) struct PillPauseTests {
    @Test func pauseAndResumeStayBesideEverySkin() throws {
        _ = NSApplication.shared
        for kind in PillSkinKind.allCases {
            for size in [PillSize.small, .standard, .large] {
                let name = TestDefaults.name("pause-pill")
                let defaults = try #require(TestDefaults.suite(name))
                PillSkinPreference.set(kind, in: defaults)
                PillSizePreference.set(size, in: defaults)
                let pill = PillController(level: { .silence }, defaults: defaults)
                defer { pill.hide(); pill.panel.orderOut(nil) }
                let button = pill.host.pauseButton
                var actions: [PillControl] = []
                pill.onControl = { actions.append($0) }
                pill.showRecording()
                #expect(button.isHidden)
                pill.setRecordingPaused(false)
                for paused in [false, true] {
                    if paused { pill.showHandsFree() }
                    pill.setRecordingPaused(paused)
                    #expect(!button.isHidden && button.paused == paused)
                    #expect(pill.host.bounds.contains(button.frame), "\(kind) \(size) \(button.frame)")
                    #expect(button.frame.minX > pill.skin.bodyFrame.maxX)
                    for other in pill.skin.controlFrames.values {
                        #expect(!PillHit.target(for: other).intersects(button.frame))
                    }
                    let point = CGPoint(x: button.frame.midX, y: button.frame.midY)
                    pill.updateInteractivity(pointer: pill.panel.convertPoint(toScreen: pill.host.convert(point, to: nil)))
                    #expect(!pill.panel.ignoresMouseEvents)
                    #expect(pill.host.hitTest(point) === button)
                    let action = try #require(button.action)
                    let sent = button.sendAction(action, to: button.target)
                    #expect(sent)
                }
                #expect(actions == [.pause, .pause])
                pill.setRecordingPaused(nil)
                pill.showProcessing(cancellable: true)
                #expect(button.isHidden)
            }
        }
    }

    private nonisolated static let marked: [PillSkinKind] = [.matrix, .minimal, .hifi, .notch]

    /// Whether the skin on screen wears its paused look, checked against every mark it draws.
    private func looksPaused(_ skin: any PillSkinView) throws -> Bool {
        if let squircle = skin as? SquirclePillView {
            // The two bars take the lamp's place and "Paused" the meter's; a locked clock stays.
            let paused = squircle.showsPauseGlyph
            #expect((squircle.pausedText == "Paused") == paused && squircle.showsMeter == !paused)
            if paused { #expect(squircle.lampAnimation == nil && squircle.lampMotion == .steady) }
            return paused
        }
        if let notch = skin as? NotchPillView {
            let paused = notch.showsPauseGlyph
            #expect((notch.pausedText == "Paused") == paused && notch.showsBars == !paused)
            if paused { #expect(notch.lampOpacity == 1) }
            return paused
        }
        let hifi = try #require(skin as? HiFiPillView)
        let paused = hifi.windowWord == "PAUSED"
        if paused { #expect(!hifi.showsLED && !hifi.isTalkDown && !hifi.showsPadlock) }
        return paused
    }

    private func expectLook(_ skin: any PillSkinView, paused: Bool, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let looks = try looksPaused(skin)
        #expect(looks == paused, sourceLocation: sourceLocation)
    }

    private func withPill(_ kind: PillSkinKind, size: PillSize = .small, _ body: @MainActor (PillController, UserDefaults) throws -> Void) throws {
        _ = NSApplication.shared
        let name = TestDefaults.name("paused-look")
        let defaults = try #require(TestDefaults.suite(name))
        PillSkinPreference.set(kind, in: defaults)
        PillSizePreference.set(size, in: defaults)
        let pill = PillController(level: { .silence }, defaults: defaults)
        defer { pill.hide(); pill.panel.orderOut(nil) }
        try body(pill, defaults)
    }

    @Test(arguments: marked, [PillSize.small, .standard, .large])
    func aPausedTakeStopsLookingLikeItRecords(kind: PillSkinKind, size: PillSize) throws {
        try withPill(kind, size: size) { pill, _ in
            pill.showRecording()
            pill.setRecordingPaused(false)
            try expectLook(pill.skin, paused: false)
            pill.setRecordingPaused(true)
            try expectLook(pill.skin, paused: true)
            // Locking while paused keeps it, and so does a resize on the frames that follow.
            pill.showHandsFree()
            pill.skin.setElapsed(3599)
            pill.skin.needsLayout = true
            pill.skin.layoutSubtreeIfNeeded()
            try expectLook(pill.skin, paused: true)
            pill.setRecordingPaused(false)
            try expectLook(pill.skin, paused: false)
        }
    }

    private func clock(_ skin: any PillSkinView) -> String {
        if let squircle = skin as? SquirclePillView { return squircle.clockString }
        if let notch = skin as? NotchPillView { return notch.clockText }
        return PillTimeline.timerText(seconds: (skin as? HiFiPillView)?.timerSeconds ?? -1)
    }

    /// The clock as it reads a minute from now: stopped for a paused take, running for a live one.
    private func clockInAMinute(_ pill: PillController) -> String {
        pill.updateChrome(now: CACurrentMediaTime() + 60.5)
        return clock(pill.skin)
    }

    @Test(arguments: marked, [false, true])
    func aPausedTakeThatEndsStaysPausedUntilThePillMovesOn(kind: PillSkinKind, locked: Bool) throws {
        try withPill(kind) { pill, _ in
            pill.showRecording()
            if locked { pill.showHandsFree() }
            pill.setRecordingPaused(false)
            pill.setRecordingPaused(true)
            // Stop, cancel, discard and a lost microphone all send nil while the pill is still a recording.
            pill.setRecordingPaused(nil)
            #expect(pill.host.pauseButton.isHidden)
            try expectLook(pill.skin, paused: true)
            #expect(clockInAMinute(pill) == PillTimeline.timerText(seconds: 0))
            pill.skin.setElapsed(0)
            try expectLook(pill.skin, paused: true)
        }
    }

    enum Exit: CaseIterable { case processing, message, cancellableMessage, hide }

    @Test(arguments: marked, Exit.allCases)
    func theNextTakeStartsUnpaused(kind: PillSkinKind, exit: Exit) throws {
        for locked in [false, true] {
            try withPill(kind) { pill, _ in
                pill.showRecording()
                pill.setRecordingPaused(false)
                pill.setRecordingPaused(true)
                pill.setRecordingPaused(nil)
                switch exit {
                case .processing: pill.showProcessing(cancellable: true)
                case .message: pill.showMessage("Cancelled")
                case .cancellableMessage: pill.showCancellableMessage(PillMessage("Loading"), duration: 2)
                case .hide: pill.hide()
                }
                // Both ways a take can begin, with the pill still up or fading.
                if locked { pill.showHandsFree() } else { pill.showRecording() }
                try expectLook(pill.skin, paused: false)
                #expect(clockInAMinute(pill) == PillTimeline.timerText(seconds: 60))
                pill.setRecordingPaused(false)
                try expectLook(pill.skin, paused: false)
            }
        }
    }

    /// Whether anything on the pill says it is recording right now.
    private func litAsRecording(_ skin: any PillSkinView) throws -> Bool {
        skin.setElapsed(0)
        if let squircle = skin as? SquirclePillView { return squircle.showsRecLabel || squircle.showsClock }
        if let notch = skin as? NotchPillView { return notch.clockFit != nil }
        let hifi = try #require(skin as? HiFiPillView)
        return hifi.showsLED || hifi.isTalkDown
    }

    @Test(arguments: marked, [false, true])
    func aNoticeOverAPausedTakeLightsNothing(kind: PillSkinKind, pausedUnderTheNotice: Bool) throws {
        #expect(PillTimeline.ledOn(elapsed: 0, locked: true))
        try withPill(kind) { pill, _ in
            pill.showRecording()
            pill.showHandsFree()
            pill.setRecordingPaused(false)
            if !pausedUnderTheNotice { pill.setRecordingPaused(true) }
            pill.showHandsFreeNotice("Still here")
            if pausedUnderTheNotice { pill.setRecordingPaused(true) }
            let lit = try litAsRecording(pill.skin)
            #expect(!lit)
            pill.showHandsFree()
            try expectLook(pill.skin, paused: true)
            pill.showHandsFreeNotice("Again")
            pill.setRecordingPaused(false)
            pill.showHandsFree()
            try expectLook(pill.skin, paused: false)
        }
    }

    /// "Paused" takes the meter's place, so the pill is as wide paused as recording.
    @Test(arguments: [PillSkinKind.classic, .glass, .matrix, .minimal, .notch], [PillSize.small, .standard, .large])
    func pausedIsAsWideAsRecording(kind: PillSkinKind, size: PillSize) throws {
        for locked in [false, true] {
            try withPill(kind, size: size) { pill, _ in
                if locked { pill.showHandsFree() } else { pill.showRecording() }
                pill.setRecordingPaused(false)
                let recording = pill.skin.bodyFrame
                pill.setRecordingPaused(true)
                #expect(pill.skin.bodyFrame == recording)
                if let squircle = pill.skin as? SquirclePillView { #expect(squircle.pausedText == "Paused") }
                if let classic = pill.skin as? ClassicPillView { #expect(classic.pausedText == "Paused" && !classic.showsBars) }
                if let glass = pill.skin as? GlassPillView { #expect(glass.isPaused) }
                if let notch = pill.skin as? NotchPillView { #expect(notch.pausedText == "Paused" && !notch.showsBars) }
                pill.setRecordingPaused(false)
                #expect(pill.skin.bodyFrame == recording)
            }
        }
    }

    @Test(arguments: [PillSkinKind.matrix, .minimal], [PillSize.small, .standard, .large])
    func aHeldPillOpensAtTheWidthItKeeps(kind: PillSkinKind, size: PillSize) throws {
        try withPill(kind, size: size) { pill, _ in
            let skin = try #require(pill.skin as? SquirclePillView)
            skin.reduceMotionOverride = false
            pill.showRecording()
            let first = skin.bodyFrame
            #expect(!skin.widthInMotion)
            for paused in [false, true, false] {
                pill.setRecordingPaused(paused)
                #expect(skin.bodyFrame == first)
                #expect(!skin.widthInMotion)
            }
        }
    }

    @Test(arguments: [PillSkinKind.matrix, .minimal], [PillSize.small, .standard, .large])
    func lettingGoKeepsTheWidth(kind: PillSkinKind, size: PillSize) throws {
        try withPill(kind, size: size) { pill, _ in
            let skin = try #require(pill.skin as? SquirclePillView)
            skin.reduceMotionOverride = false
            pill.showRecording()
            pill.setRecordingPaused(false)
            let held = skin.bodyFrame
            pill.setRecordingPaused(nil)
            pill.showProcessing(cancellable: true)
            #expect(skin.bodyFrame == held)
            #expect(!skin.widthInMotion)
            // The click that cancels lands on what is drawn, out to both ends.
            for x in [held.minX + 1, held.maxX - 1] {
                pill.updateInteractivity(pointer: pill.panel.convertPoint(toScreen: pill.host.convert(CGPoint(x: x, y: held.midY), to: nil)))
                #expect(!pill.panel.ignoresMouseEvents)
            }
        }
    }

    @Test(arguments: [PillSkinKind.matrix, .minimal])
    func aPillOpeningFromHiddenStartsAtItsOwnWidth(kind: PillSkinKind) throws {
        for message in [false, true] {
            try withPill(kind) { pill, _ in
                let skin = try #require(pill.skin as? SquirclePillView)
                skin.reduceMotionOverride = false
                if message { pill.showMessage("No") } else { pill.showProcessing() }
                #expect(!skin.widthInMotion)
                // A later message still springs to its width.
                pill.showMessage("A much longer line than the one before it")
                #expect(skin.widthInMotion)
            }
        }
    }

    /// A cancelled take with no audio kept hides the pill and shows "Cancelled" in the same turn.
    @Test(arguments: [PillSkinKind.matrix, .minimal], [false, true])
    func aPillShownAgainWhileItFadesSpringsToTheMessage(kind: PillSkinKind, locked: Bool) throws {
        try withPill(kind) { pill, _ in
            let skin = try #require(pill.skin as? SquirclePillView)
            skin.reduceMotionOverride = false
            if locked { pill.showHandsFree() } else { pill.showRecording() }
            pill.hide()
            // Longer than the held pill: a short message now keeps the held width, with nothing to spring to.
            pill.showMessage("A much longer line than the one before it")
            #expect(skin.widthInMotion)
        }
    }

    @Test(arguments: marked, [PillSize.small, .standard, .large])
    func thePauseButtonStaysUnderThePointer(kind: PillSkinKind, size: PillSize) throws {
        try withPill(kind, size: size) { pill, _ in
            pill.showRecording()
            pill.setRecordingPaused(false)
            let button = pill.host.pauseButton
            let frame = button.frame
            for paused in [true, false, true] {
                pill.setRecordingPaused(paused)
                #expect(button.frame == frame)
                #expect(!frame.intersects(pill.skin.bodyFrame))
                // What is drawn is what takes the click, out to the button's corners.
                for point in [
                    CGPoint(x: frame.minX + 1, y: frame.minY + 1), CGPoint(x: frame.midX, y: frame.midY),
                    CGPoint(x: frame.maxX - 1, y: frame.maxY - 1),
                ] {
                    #expect(pill.host.hitTest(point) === button)
                    pill.updateInteractivity(pointer: pill.panel.convertPoint(toScreen: pill.host.convert(point, to: nil)))
                    #expect(!pill.panel.ignoresMouseEvents)
                }
            }
        }
    }

    /// A card folded into the light Matrix pill has a readout window that ends after the clock.
    @Test(arguments: [PillSize.small, .standard, .large], [NSAppearance.Name.aqua, .darkAqua])
    func theReadoutWindowHoldsTheWordPaused(size: PillSize, appearance: NSAppearance.Name) throws {
        try withPill(.matrix, size: size) { pill, _ in
            pill.panel.appearance = NSAppearance(named: appearance)
            pill.showRecording()
            pill.setRecordingPaused(false)
            let skin = try #require(pill.skin as? SquirclePillView)
            skin.viewDidChangeEffectiveAppearance()
            skin.growCard(
                width: 260 * pill.pillScale.factor, height: 80 * pill.pillScale.factor,
                readout: CardReadout(label: "SAFE", tone: .quiet), showReadout: false)
            for paused in [true, false, true] {
                pill.setRecordingPaused(paused)
                guard let window = skin.windowRect else {
                    #expect(appearance == .darkAqua)
                    continue
                }
                #expect(appearance == .aqua)
                #expect(window.maxX >= skin.bodyFrame.minX + skin.recFrame.maxX + 3 * pill.pillScale.factor)
                #expect(window.maxX <= skin.bodyFrame.maxX)
            }
        }
    }
}
