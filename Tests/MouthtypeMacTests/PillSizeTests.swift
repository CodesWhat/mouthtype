import AppKit
import MouthtypeTestSupport
import Testing
@testable import MouthtypeMac

@MainActor
@Suite struct PillSizeTests {
    private func defaults() -> UserDefaults {
        TestDefaults.make("pill-size-test")
    }

    private func controller(size: String, skin: String = "hifi") -> PillController {
        let preferences = defaults()
        preferences.set(skin, forKey: "pillSkin")
        preferences.set(size, forKey: "pillSize")
        return PillController(level: { .silence }, defaults: preferences)
    }

    @Test func savedLargeSizeDoublesTheActualChassis() throws {
        let pill = controller(size: "large")
        let view = try #require(pill.skin as? HiFiPillView)
        let chassis = try #require(view.container.sublayers?.first)
        #expect(chassis.frame.size == CGSize(width: 292, height: 64))
        #expect(view.bounds.contains(chassis.frame))
        #expect(chassis.magnificationFilter == .nearest)
        #expect(pill.panel.frame.size == PillGeometry.panelSize(for: .large))
    }

    @Test func largeControlsScaleWithTheArtAndStayInsideThePanel() throws {
        let standard = controller(size: "small")
        let large = controller(size: "large")
        standard.skin.showRecording(locked: true)
        large.skin.showRecording(locked: true)
        for control in [PillControl.cancel, .stop] {
            let normal = try #require(standard.skin.controlFrames[control])
            let bigger = try #require(large.skin.controlFrames[control])
            #expect(normal.size == CGSize(width: 11, height: 11) && bigger.size == CGSize(width: 23, height: 23))
            #expect(large.host.bounds.contains(PillHit.target(for: bigger)))
            #expect(PillHit.control(at: CGPoint(x: bigger.midX, y: bigger.midY), frames: large.skin.controlFrames) == control)
        }
    }

    @Test func cardClearsTheLargerPill() throws {
        let standard = controller(size: "small")
        let large = controller(size: "large")
        let normal = try #require(standard.cardAnchor())
        let bigger = try #require(large.cardAnchor())
        #expect(bigger.top - normal.top == 32)
        #expect(bigger.midX == normal.midX)
    }

    @Test func unknownSavedSizesFallBackToAutomatic() {
        for value in ["", "huge", "2", "Large"] {
            let preferences = defaults()
            preferences.set(value, forKey: "pillSize")
            #expect(PillSizePreference.current(preferences) == .automatic)
        }
    }

    @Test func aRecordingKeepsItsSizeUntilTheNextAppearance() throws {
        let preferences = defaults()
        preferences.set("hifi", forKey: "pillSkin")
        preferences.set("small", forKey: "pillSize")
        let pill = PillController(level: { .silence }, defaults: preferences)
        pill.showHandsFree()
        defer { pill.hide() }
        let original = pill.skin
        PillSizePreference.set(.large, in: preferences)
        pill.setSkin(.hifi)
        #expect(pill.skin === original && pill.skin.isLocked && pill.pillScale == .small)
        pill.hide()
        pill.showRecording()
        let view = try #require(pill.skin as? HiFiPillView)
        #expect(view.container.sublayers?.first?.frame.size == CGSize(width: 292, height: 64))
        #expect(pill.skin !== original)
        pill.hide()
        pill.setSkin(.classic)
        let classic = pill.skin
        pill.setSkin(.hifi)
        #expect(pill.skin !== classic)
        #expect((pill.skin as? HiFiPillView)?.container.sublayers?.first?.frame.width == 292)
    }

    @Test func theLastSizeChoiceWinsBeforeTheNextAppearance() throws {
        let preferences = defaults()
        preferences.set("hifi", forKey: "pillSkin")
        preferences.set("small", forKey: "pillSize")
        let pill = PillController(level: { .silence }, defaults: preferences)
        pill.showRecording()
        defer { pill.hide() }
        let original = pill.skin
        for size in [PillSize.large, .small] {
            PillSizePreference.set(size, in: preferences)
            pill.setSkin(.hifi)
        }
        pill.hide()
        pill.showRecording()
        #expect(pill.skin === original)
        #expect(preferences.string(forKey: "pillSize") == "small")
    }

    @Test func bitmapMessagesScrollByWhatEachSizesFaceOverflows() throws {
        let normal = try #require(controller(size: "small").skin as? HiFiPillView)
        let large = try #require(controller(size: "large").skin as? HiFiPillView)
        let message = PillMessage("Secure field, not pasted. Copied to the clipboard instead.")
        for view in [normal, large] { view.showMessage(message, overRecording: false) }
        for (view, scale) in [(normal, PillScale.small), (large, .large)] {
            let assets = try PillAssets.loadHiFi(scale)
            let slot = assets.layout.text.message
            let font = try #require(assets.fonts[slot.font])
            #expect(view.messageScrollDistance == font.width(of: message.singleLine) - slot.maxWidth)
            #expect(view.messageScrollDistance > 0)
        }
        #expect(large.controlFrames.isEmpty)
    }

}
