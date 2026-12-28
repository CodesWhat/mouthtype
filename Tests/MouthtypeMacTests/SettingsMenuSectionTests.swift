import AppKit
import Testing
@testable import MouthtypeMac

@MainActor @Suite struct SettingsMenuSectionTests {
    @Test func editWindowAndHelpMenusCarryTheStandardItems() throws {
        var helpShown = 0
        let section = SettingsMenuSection(open: {}, showHelp: { helpShown += 1 })
        let menu = section.applicationMenu()
        #expect(menu.items.map(\.title) == ["Mouthtype", "File", "Edit", "View", "Window", "Help"])

        let edit = try #require(menu.items.first { $0.title == "Edit" }?.submenu)
        let redo = try #require(edit.items.first { $0.title == "Redo" })
        #expect(redo.action == Selector(("redo:")) && redo.keyEquivalent == "z")
        #expect(redo.keyEquivalentModifierMask == [.command, .shift])
        let undo = try #require(edit.items.first { $0.title == "Undo" })
        #expect(undo.action == Selector(("undo:")) && undo.keyEquivalent == "z" && undo.keyEquivalentModifierMask == .command)
        let kept: [(String, Selector, String)] = [
            ("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"),
            ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a"),
        ]
        for (title, action, key) in kept {
            let item = try #require(edit.items.first { $0.title == title }, "\(title)")
            #expect(item.action == action && item.keyEquivalent == key && item.keyEquivalentModifierMask == .command, "\(title)")
        }
        let appMenu = try #require(menu.items.first { $0.title == "Mouthtype" }?.submenu)
        #expect(appMenu.items.map(\.title) == ["Open Mouthtype", "Settings\u{2026}", "", "Quit Mouthtype"])
        let settingsItem = try #require(appMenu.items.first { $0.title == "Settings\u{2026}" })
        #expect(settingsItem.keyEquivalent == ",")
        let quit = try #require(appMenu.items.last)
        #expect(quit.action == #selector(NSApplication.terminate(_:)) && quit.keyEquivalent == "q")
        let file = try #require(menu.items.first { $0.title == "File" }?.submenu)
        let close = try #require(file.items.first { $0.title == "Close Window" })
        #expect(close.action == #selector(NSWindow.performClose(_:)) && close.keyEquivalent == "w")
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
