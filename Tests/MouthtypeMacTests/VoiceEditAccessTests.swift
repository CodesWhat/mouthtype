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

    @Test func eachVoiceCommandOpensItsOwnMode() throws {
        var opened: [VoiceEditMode] = []
        let section = VoiceEditMenuSection { opened.append($0) }
        #expect(section.items.map(\.title) == ["Edit Selection by Voice", "Edit Last Take by Voice", "Draft by Voice"])
        for item in section.items {
            let action = try #require(item.action)
            _ = (item.target as? NSObject)?.perform(action, with: item)
        }
        #expect(opened == [.selection, .lastTake, .draft])
    }

    @Test func transformSelectionExplainsWhyItIsDisabledWithoutAccessibility() async throws {
        let section = TransformSelectionMenuSection(open: { _ in }, editTransforms: {}, capture: { .accessDenied })
        let menu = try #require(section.items.first?.submenu)
        section.prepareForMenuOpen()
        await section.pendingCapture?.value
        let note = try #require(menu.items.first)
        #expect(note.title == VoiceEditAccess.deniedMessage.headline)
        #expect(note.toolTip == VoiceEditAccess.deniedMessage.detail)
        #expect(!note.isEnabled)
        #expect(menu.items.filter { !$0.isSeparatorItem && $0.isEnabled }.map(\.title) == ["Edit Transforms…"])
    }

    @Test func theAccessibilityNoteGoesAwayOnceTheSelectionReads() async throws {
        let state = TestCell(MenuCapture.accessDenied)
        let section = TransformSelectionMenuSection(open: { _ in }, editTransforms: {}, capture: { state.value })
        let menu = try #require(section.items.first?.submenu)
        section.prepareForMenuOpen()
        await section.pendingCapture?.value
        state.value = .ready
        section.prepareForMenuOpen()
        await section.pendingCapture?.value
        #expect(menu.items.first?.title == "Clean up")
        #expect(menu.items.filter { !$0.isSeparatorItem && $0.isEnabled }.count == menu.items.filter { !$0.isSeparatorItem }.count)
    }
}
