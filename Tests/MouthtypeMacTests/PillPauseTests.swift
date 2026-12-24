import AppKit
import Testing
@testable import MouthtypeMac

@MainActor
@Suite(.serialized) struct PillPauseTests {
    @Test func pauseAndResumeStayBesideEverySkin() throws {
        _ = NSApplication.shared
        for kind in PillSkinKind.allCases {
            for size in [PillSize.standard, .large] {
                let name = "pause-pill-\(UUID().uuidString)"
                let defaults = try #require(UserDefaults(suiteName: name))
                defer { defaults.removePersistentDomain(forName: name) }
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
            if squircle.isLocked {
                return try #require(squircle.clockColour).alphaComponent < 1
            }
            let grey = squircle.lampFill == SquirclePillView.pausedLampColour.cgColor
            #expect((squircle.recString == "PAUSED") == grey)
            if grey { #expect(squircle.lampAnimation == nil && squircle.lampMotion == .steady) }
            return grey
        }
        if let notch = skin as? NotchPillView {
            let grey = notch.lampFill == NotchPillView.pausedLampColor.cgColor
            if notch.isLocked {
                let clock = try #require(notch.clockColour)
                #expect((clock.alphaComponent < 1) == grey)
            }
            if grey { #expect(notch.lampOpacity == 1) }
            return grey
        }
        let hifi = try #require(skin as? HiFiPillView)
        if hifi.isLocked { return hifi.timerAlpha < 1 && !hifi.showsLED }
        let up = !hifi.isTalkDown
        if up { #expect(!hifi.showsLED) }
        return up
    }

    private func expectLook(_ skin: any PillSkinView, paused: Bool, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let looks = try looksPaused(skin)
        #expect(looks == paused, sourceLocation: sourceLocation)
    }

    private func withPill(_ kind: PillSkinKind, size: PillSize = .standard, _ body: @MainActor (PillController, UserDefaults) throws -> Void) throws {
        _ = NSApplication.shared
        let name = "paused-look-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        PillSkinPreference.set(kind, in: defaults)
        PillSizePreference.set(size, in: defaults)
        let pill = PillController(level: { .silence }, defaults: defaults)
        defer { pill.hide(); pill.panel.orderOut(nil) }
        try body(pill, defaults)
    }

    @Test(arguments: marked, [PillSize.standard, .large])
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

    @Test(arguments: marked)
    func thePausedLookGoesWhenTheTakeDoes(kind: PillSkinKind) throws {
        try withPill(kind) { pill, _ in
            @MainActor func pausedTake() throws {
                pill.showRecording()
                pill.setRecordingPaused(false)
                pill.setRecordingPaused(true)
                try expectLook(pill.skin, paused: true)
            }
            // Stop and cancel both end the take with nil.
            try pausedTake()
            pill.setRecordingPaused(nil)
            try expectLook(pill.skin, paused: false)
            pill.showProcessing(cancellable: true)
            pill.hide()
            // The next take, with no end call in between.
            try pausedTake()
            pill.hide()
            pill.showRecording()
            try expectLook(pill.skin, paused: false)
        }
    }

    @Test(arguments: marked)
    func processingAndAMessageClearItAndTheRecordingTakesItBack(kind: PillSkinKind) throws {
        try withPill(kind) { pill, _ in
            @MainActor func flag() -> Bool {
                (pill.skin as? SquirclePillView)?.isPaused ?? (pill.skin as? NotchPillView)?.isPaused ?? (pill.skin as? HiFiPillView)?.isPaused ?? false
            }
            pill.showRecording()
            pill.showHandsFree()
            pill.setRecordingPaused(true)
            pill.showHandsFreeNotice("Still here")
            #expect(!flag())
            pill.showHandsFree()
            try expectLook(pill.skin, paused: true)
            pill.showProcessing()
            #expect(!flag())
        }
    }

    /// "PAUSED" is longer than the slot "REC" fits, so the held pill widens for it and narrows again.
    @Test(arguments: [PillSkinKind.matrix, .minimal], [PillSize.standard, .large])
    func theWordPausedFitsInsideThePill(kind: PillSkinKind, size: PillSize) throws {
        try withPill(kind, size: size) { pill, _ in
            pill.showRecording()
            pill.setRecordingPaused(false)
            let held = pill.skin.bodyFrame
            pill.setRecordingPaused(true)
            let skin = try #require(pill.skin as? SquirclePillView)
            #expect(skin.recString == "PAUSED")
            #expect(skin.recTextWidth <= skin.recFrame.width)
            #expect(skin.recFrame.maxX <= skin.bodyFrame.width - 11 * pill.pillScale.factor)
            #expect(pill.host.pauseButton.frame.minX > skin.bodyFrame.maxX)
            pill.setRecordingPaused(false)
            #expect(skin.recString == "REC" && pill.skin.bodyFrame == held)
        }
    }
}
