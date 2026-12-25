import AppKit
import SwiftUI
import Testing

@testable import MouthtypeMac

@MainActor @Suite(.serialized) struct DictationHookSectionTests {
    /// The file is looked at off the main actor, so the note follows a moment later.
    private func looked(_ hook: DictationHook) async {
        let clock = ContinuousClock()
        let end = clock.now + .seconds(10)
        while hook.isLooking, clock.now < end { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(!hook.isLooking)
    }

    @Test(arguments: [false, true]) func theSectionRendersEmptyChosenAndUnrunnable(enlarged: Bool) async throws {
        let fixture = try SettingsTransferFixture()
        defer { fixture.tearDown() }
        FontRegistry.registerBundledFonts()
        let script = fixture.directory.appendingPathComponent("pause-music.sh")
        try Data("#!/bin/sh\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let suffix = enlarged ? "-easy" : ""
        func render(_ name: String, dark: Bool) throws -> Data? {
            let section = DictationHookSection(model: fixture.model)
                .environment(\.designReading, DesignReading(enlarged: enlarged))
                .panelRows(fixture.model)
                .padding(16).frame(width: 540).background(DesignPalette.bg)
            let bitmap = try SettingsRender.render(section, dark: dark, size: NSSize(width: 540, height: 300))
            #expect(bitmap.pixelsWide > 0 && bitmap.pixelsHigh > 0)
            try SettingsRender.save(bitmap, name: "dictation-hook-\(name)\(suffix)\(dark ? "-dark" : "")")
            return bitmap.tiffRepresentation
        }
        let empty = try [false, true].map { try render("empty", dark: $0) }
        fixture.model.dictationHook.choose(script)
        fixture.model.dictationHook.setIncludesText(true)
        await looked(fixture.model.dictationHook)
        let chosen = try [false, true].map { try render("chosen", dark: $0) }
        #expect(empty[0] != chosen[0] && empty[1] != chosen[1])
        fixture.model.dictationHook.choose(fixture.directory.appendingPathComponent("gone.sh"))
        await looked(fixture.model.dictationHook)
        let unrunnable = try [false, true].map { try render("cant-run", dark: $0) }
        #expect(chosen[0] != unrunnable[0] && chosen[1] != unrunnable[1])
    }

    @Test func theNoteIsCheckedAgainWhenTheSectionAppearsAndTheWindowBecomesActive() async throws {
        let fixture = try SettingsTransferFixture()
        defer { fixture.tearDown() }
        let script = fixture.directory.appendingPathComponent("hook.sh")
        try Data("#!/bin/sh\n".utf8).write(to: script)
        func setMode(_ mode: Int) throws { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: script.path) }
        try setMode(0o644)
        let hook = fixture.model.dictationHook
        hook.choose(script)
        await looked(hook)
        #expect(hook.cantRun)
        // Fixed in another app, then back to the window, which refreshes the model.
        try setMode(0o755)
        SettingsWindow(model: fixture.model, reduceTransparency: { true }, favicons: SettingsRender.favicons)
            .windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        await looked(hook)
        #expect(!hook.cantRun)
        try setMode(0o644)
        _ = try SettingsRender.render(DictationHookSection(model: fixture.model).panelRows(fixture.model), dark: false, size: NSSize(width: 540, height: 300))
        await looked(hook)
        #expect(hook.cantRun)
    }

    @Test func theJumpMenuOffersTheSection() {
        #expect(AdvancedSection.allCases.contains(.automation))
        #expect(AdvancedSection.automation.rawValue == "Automation")
    }

    @Test func theChoiceAndTheTextSwitchStayOutOfASettingsFile() throws {
        let fixture = try SettingsTransferFixture()
        defer { fixture.tearDown() }
        fixture.defaults.set("/tmp/private-script.sh", forKey: DictationHook.pathKey)
        fixture.defaults.set(true, forKey: DictationHook.includeTextKey)
        #expect(PortableSettings.excluded[DictationHook.pathKey] != nil)
        #expect(PortableSettings.excluded[DictationHook.includeTextKey] != nil)

        let file = fixture.directory.appendingPathComponent("export.json")
        fixture.model.transfer.export(to: file)
        let exported = try String(contentsOf: file, encoding: .utf8)
        #expect(!exported.contains("private-script") && !exported.contains("dictationHook"))

        fixture.preview(
            try SettingsTransferFixture.file(
                settings: [DictationHook.pathKey: "/tmp/other.sh", DictationHook.includeTextKey: false]))
        #expect(!fixture.model.transfer.canImport)
        fixture.model.transfer.confirmImport()
        #expect(fixture.defaults.string(forKey: DictationHook.pathKey) == "/tmp/private-script.sh")
        #expect(fixture.defaults.bool(forKey: DictationHook.includeTextKey))
    }
}
