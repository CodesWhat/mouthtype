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
}
