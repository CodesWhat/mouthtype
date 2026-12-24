import AppKit
import SwiftUI
import Testing

@testable import MouthtypeMac

@MainActor @Suite(.serialized) struct DictationHookSectionTests {
    @Test(arguments: [false, true]) func theSectionRendersEmptyChosenAndUnrunnable(enlarged: Bool) throws {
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
                .padding(16).frame(width: 540).background(DesignPalette.bg)
            let bitmap = try SettingsRender.render(section, dark: dark, size: NSSize(width: 540, height: 300))
            #expect(bitmap.pixelsWide > 0 && bitmap.pixelsHigh > 0)
            try SettingsRender.save(bitmap, name: "dictation-hook-\(name)\(suffix)\(dark ? "-dark" : "")")
            return bitmap.tiffRepresentation
        }
        let empty = try [false, true].map { try render("empty", dark: $0) }
        fixture.model.dictationHook.choose(script)
        fixture.model.dictationHook.setIncludesText(true)
        let chosen = try [false, true].map { try render("chosen", dark: $0) }
        #expect(empty[0] != chosen[0] && empty[1] != chosen[1])
        fixture.model.dictationHook.choose(fixture.directory.appendingPathComponent("gone.sh"))
        let unrunnable = try [false, true].map { try render("cant-run", dark: $0) }
        #expect(chosen[0] != unrunnable[0] && chosen[1] != unrunnable[1])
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
