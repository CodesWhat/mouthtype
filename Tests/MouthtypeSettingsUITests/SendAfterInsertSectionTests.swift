import AppKit
import MouthtypeTestSupport
import SwiftUI
import Testing

@testable import MouthtypeMac

@MainActor @Suite(.serialized) struct SendAfterInsertSectionTests {
    private func throwaway(_ body: (UserDefaults) throws -> Void) throws {
        let name = TestDefaults.name("SendAfterInsertSectionTests")
        let defaults = try #require(TestDefaults.suite(name))
        FontRegistry.registerBundledFonts()
        try body(defaults)
    }

    /// A minimal .app bundle in a temp directory; a nil identifier leaves it out of the Info.plist.
    private func fakeApp(named name: String, bundleID: String?, in directory: URL) throws -> URL {
        let app = directory.appendingPathComponent(name + ".app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var plist: [String: Any] = ["CFBundleName": name, "CFBundlePackageType": "APPL"]
        if let bundleID { plist["CFBundleIdentifier"] = bundleID }
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        return app
    }

    private func tempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("send-after-insert-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func addingARealAppBundleStoresItsIdentifier() throws {
        try throwaway { defaults in
            let directory = try tempDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let model = SettingsModel(defaults: defaults)
            model.addSendAfterInsertApplication(at: try fakeApp(named: "Chatty", bundleID: "test.chatty", in: directory))
            #expect(model.sendAfterInsertBundleIDs == ["test.chatty"])
            #expect(model.sendAfterInsertError == nil)
            #expect(SendAfterInsertSettings(defaults: defaults).isEnabled(bundleID: "test.chatty"))
        }
    }

    @Test func aNonAppURLOrABundleWithoutAnIdentifierSetsOnlyItsOwnError() throws {
        try throwaway { defaults in
            let directory = try tempDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let model = SettingsModel(defaults: defaults)
            model.addSendAfterInsertApplication(at: directory.appendingPathComponent("notes.txt"))
            #expect(model.sendAfterInsertError == "Mouthtype can't identify that app, so it wasn't added. Choose another app.")
            model.addSendAfterInsertApplication(at: try fakeApp(named: "Anon", bundleID: nil, in: directory))
            #expect(model.sendAfterInsertError != nil)
            #expect(model.sendAfterInsertBundleIDs.isEmpty)
            #expect(model.appStylesError == nil)
            model.addSendAfterInsertApplication(at: try fakeApp(named: "Chatty", bundleID: "test.chatty", in: directory))
            #expect(model.sendAfterInsertError == nil)
        }
    }

    @Test func removingAnAppDropsItFromTheModelAndDefaults() throws {
        try throwaway { defaults in
            let model = SettingsModel(defaults: defaults)
            model.addSendAfterInsert(bundleID: "test.one")
            model.addSendAfterInsert(bundleID: "test.two")
            model.removeSendAfterInsert(bundleID: "test.one")
            #expect(model.sendAfterInsertBundleIDs == ["test.two"])
            #expect(defaults.stringArray(forKey: "sendAfterInsertBundleIDs") == ["test.two"])
            model.removeSendAfterInsert(bundleID: "test.unknown")
            #expect(model.sendAfterInsertBundleIDs == ["test.two"])
        }
    }

    @Test func settingTheChordUpdatesTheModelAndPersists() throws {
        try throwaway { defaults in
            let model = SettingsModel(defaults: defaults)
            #expect(model.sendChord == .returnKey)
            model.setSendChord(.controlReturn)
            #expect(model.sendChord == .controlReturn)
            #expect(SettingsModel(defaults: defaults).sendChord == .controlReturn)
        }
    }

    @Test func onlyTerminalRowsGetTheUnconfirmedNote() {
        for bundleID in PasteTargetPolicy.unconfirmedSendBundleIDs {
            #expect(SendAfterInsertSection.note(for: bundleID) == "Sends once the terminal takes the paste.")
        }
        #expect(SendAfterInsertSection.note(for: "com.apple.finder") == nil)
        #expect(SendAfterInsertSection.note(for: "test.chatty") == nil)
    }

    @Test func nameFallsBackToTheIdentifierForAnUnknownApp() {
        #expect(SendAfterInsertApps.name(bundleID: "test.not.installed.\(UUID().uuidString)").hasPrefix("test.not.installed."))
    }

    @Test func nameReadsTheInstalledAppsDisplayName() {
        #expect(SendAfterInsertApps.name(bundleID: "com.apple.finder") == "Finder")
    }

    @Test func theSectionRendersEmptyAndWithAppsInBothThemes() throws {
        try throwaway { defaults in
            let empty = SettingsModel(defaults: defaults)
            let emptyBitmaps = try [false, true].map {
                try SettingsRender.render(SendAfterInsertSection(model: empty).panelRows(empty).padding(20), dark: $0, size: NSSize(width: 720, height: 350))
            }
            SendAfterInsertSettings(defaults: defaults).add("com.apple.finder")
            SendAfterInsertSettings(defaults: defaults).add("test.not.installed")
            let filled = SettingsModel(defaults: defaults)
            #expect(filled.sendAfterInsertBundleIDs.count == 2)
            let filledBitmaps = try [false, true].map {
                try SettingsRender.render(SendAfterInsertSection(model: filled).panelRows(filled).padding(20), dark: $0, size: NSSize(width: 720, height: 420))
            }
            for bitmap in emptyBitmaps + filledBitmaps { #expect(bitmap.pixelsWide > 0 && bitmap.pixelsHigh > 0) }
            #expect(emptyBitmaps[0].tiffRepresentation != filledBitmaps[0].tiffRepresentation)
        }
        try throwaway { defaults in
            let model = SettingsModel(defaults: defaults)
            model.addSendAfterInsert(bundleID: "test.bad")
            model.addSendAfterInsertApplication(at: URL(fileURLWithPath: "/tmp/nothing.txt"))
            #expect(model.sendAfterInsertError != nil)
            _ = try SettingsRender.render(SendAfterInsertSection(model: model).panelRows(model).padding(20), dark: false, size: NSSize(width: 720, height: 420))
        }
    }

    @Test func anUnsavedSpokenPhraseDraftHoldsBackImportAndSync() throws {
        try throwaway { defaults in
            let model = SettingsModel(defaults: defaults)
            model.setSpokenSendEnabled(true)
            model.spokenSendDraft = "send it, send message,"
            #expect(model.transfer.blockReason == nil)
            model.dropUnchangedDrafts()
            #expect(model.spokenSendDraft == nil)
            model.spokenSendDraft = "ship it"
            model.dropUnchangedDrafts()
            #expect(model.spokenSendDraft == "ship it")
            #expect(model.transfer.blockReason == "Save or discard the phrase you're editing first.")
            model.setSpokenSendEnabled(false)
            #expect(model.transfer.blockReason == nil, "the field isn't shown")
        }
    }

    /// The section in a window that's never shown, over a model with spoken send on.
    @MainActor private final class Hosted {
        let defaults: UserDefaults
        let model: SettingsModel
        let host: NSHostingView<AnyView>
        let window: SettingsNSWindow

        init() throws {
            _ = NSApplication.shared
            defaults = try #require(TestDefaults.suite(TestDefaults.name("SendAfterInsertSectionTests")))
            model = SettingsModel(defaults: defaults)
            model.setSpokenSendEnabled(true)
            host = NSHostingView(rootView: AnyView(SendAfterInsertSection(model: model).panelRows(model)))
            window = SettingsNSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 720, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
        }

        var saved: [String] { SendAfterInsertSettings(defaults: defaults).spokenSendPhrases }

        func settle(until done: () -> Bool = { false }) async throws {
            for _ in 0..<400 where !done() {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        /// Presses a rendered control, as VoiceOver would.
        func press(_ identifier: String) async throws -> Bool {
            // SwiftUI builds its accessibility tree only once something asks for one.
            let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
            NSApp.accessibilitySetValue(true, forAttribute: enhanced)
            defer { NSApp.accessibilitySetValue(false, forAttribute: enhanced) }
            func search(_ element: AnyObject) -> Bool {
                if element.accessibilityIdentifier?() == identifier, element.accessibilityPerformPress?() == true { return true }
                let children: [Any] = element.accessibilityChildren?() ?? []
                return children.contains { search($0 as AnyObject) }
            }
            // Not `settle`, which goes on asking after the answer is yes and would press again.
            for _ in 0..<400 {
                if search(host) { return true }
                try await Task.sleep(for: .milliseconds(5))
            }
            return false
        }

        /// Types over the phrases field, which keeps the focus.
        func type(_ text: String) async throws {
            func fields(_ view: NSView) -> [NSTextField] { (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields) }
            func phrases() -> NSTextField? { fields(host).first { $0.isEditable } }
            try await settle { phrases() != nil }
            let field = try #require(phrases())
            #expect(window.makeFirstResponder(field))
            let editor = try #require(field.currentEditor() as? NSTextView)
            editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            try await settle { model.spokenSendDraft == text }
            #expect(model.spokenSendDraft == text)
        }
    }

    @Test(arguments: [false, true])
    func leavingTheSectionSavesTheSpokenPhraseDraft(focused: Bool) async throws {
        let section = try Hosted()
        defer { section.window.close() }
        if focused { try await section.type("ship it") } else { section.model.spokenSendDraft = "ship it" }
        try await section.settle()
        section.host.rootView = AnyView(EmptyView())
        try await section.settle { section.model.spokenSendDraft == nil }
        #expect(section.model.spokenSendDraft == nil)
        #expect(section.saved == ["ship it"] && section.model.spokenSendPhrases == ["ship it"])
    }

    @Test func theUsersSwitchSavesTheDraftAsItTurnsSpokenSendOff() async throws {
        let section = try Hosted()
        defer { section.window.close() }
        try await section.type("ship it")
        #expect(try await section.press("settings-spoken-send"))
        try await section.settle { !section.model.spokenSendEnabled }
        #expect(!section.model.spokenSendEnabled && section.model.spokenSendDraft == nil)
        #expect(section.saved == ["ship it"])
    }

    /// An import or sync turns it off and brings phrases, and no old draft shows over them when it's on again.
    @Test func anImportThatTurnsSpokenSendOffDropsTheDraft() async throws {
        let section = try Hosted()
        defer { section.window.close() }
        try await section.type("ship it")
        section.model.setSpokenSendEnabled(false)
        try await section.settle()
        #expect(section.model.spokenSendDraft == nil)
        #expect(section.saved == SendAfterInsertSettings.defaultSpokenSendPhrases)
        section.model.setSpokenSendPhrases("over and out")
        section.model.setSpokenSendEnabled(true)
        try await section.settle()
        #expect(section.model.spokenSendDraft == nil)
        #expect(section.saved == ["over and out"])
    }
}
