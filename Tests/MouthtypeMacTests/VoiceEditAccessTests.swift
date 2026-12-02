import AppKit
import Testing

@testable import MouthtypeMac

@MainActor @Suite struct VoiceEditAccessTests {
    @Test func withoutAccessibilityTheWindowStaysClosedAndTheUserIsToldWhy() {
        var presented = 0
        var refusals: [PillMessage] = []
        VoiceEditAccess.open(trusted: false, present: { presented += 1 }, refuse: { refusals.append($0) })
        #expect(presented == 0)
        #expect(refusals == [VoiceEditAccess.deniedMessage])
        #expect(VoiceEditAccess.deniedMessage.isError)
    }

    @Test func withAccessibilityTheWindowOpensWithoutARefusal() {
        var presented = 0
        var refusals: [PillMessage] = []
        VoiceEditAccess.open(trusted: true, present: { presented += 1 }, refuse: { refusals.append($0) })
        #expect(presented == 1)
        #expect(refusals.isEmpty)
    }

    @Test func theMenuItemRunsTheOpenAction() throws {
        var opened = 0
        let section = VoiceEditMenuSection { opened += 1 }
        let item = try #require(section.items.first)
        let action = try #require(item.action)
        _ = (item.target as? NSObject)?.perform(action)
        #expect(opened == 1)
    }
}
