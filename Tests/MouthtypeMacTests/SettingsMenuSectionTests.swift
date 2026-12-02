import AppKit
import Testing
@testable import MouthtypeMac

@MainActor @Suite struct SettingsMenuSectionTests {
    @Test func editWindowAndHelpMenusCarryTheStandardItems() throws {
        var helpShown = 0
        let section = SettingsMenuSection(open: {}, showHelp: { helpShown += 1 })
        let menu = section.applicationMenu()
        #expect(menu.items.map(\.title) == ["Mouthtype", "File", "Edit", "Window", "Help"])

        let edit = try #require(menu.items.first { $0.title == "Edit" }?.submenu)
        let redo = try #require(edit.items.first { $0.title == "Redo" })
        #expect(redo.action == Selector(("redo:")) && redo.keyEquivalent == "z")
        #expect(redo.keyEquivalentModifierMask == [.command, .shift])
        let undo = try #require(edit.items.first { $0.title == "Undo" })
        #expect(undo.keyEquivalentModifierMask == .command)
        #expect(edit.items.contains { $0.title == "Delete" && $0.action == #selector(NSText.delete(_:)) })

        let window = try #require(menu.items.first { $0.title == "Window" }?.submenu)
        let minimize = try #require(window.items.first { $0.title == "Minimize" })
        #expect(minimize.action == #selector(NSWindow.performMiniaturize(_:)) && minimize.keyEquivalent == "m")
        #expect(window.items.contains { $0.title == "Zoom" && $0.action == #selector(NSWindow.performZoom(_:)) })
        #expect(window.items.contains { $0.title == "Bring All to Front" && $0.action == #selector(NSApplication.arrangeInFront(_:)) })

        let help = try #require(menu.items.first { $0.title == "Help" }?.submenu)
        let guide = try #require(help.items.first { $0.title == "Mouthtype Help" })
        _ = guide.target?.perform(guide.action, with: guide)
        #expect(helpShown == 1)
    }
}
