import AppKit
import Testing
@testable import MouthtypeMac

/// AppKit's default window animation runs a blocking loop on orderOut/orderFront, which hung parallel test runs.
@MainActor
@Suite struct PanelAnimationTests {
    @Test func thePillPanelHasNoWindowAnimation() {
        #expect(makePillController().panel.animationBehavior == .none)
    }

    @Test func theCardPanelHasNoWindowAnimation() {
        _ = NSApplication.shared
        #expect(DeliveryCardController().panel.animationBehavior == .none)
    }
}
