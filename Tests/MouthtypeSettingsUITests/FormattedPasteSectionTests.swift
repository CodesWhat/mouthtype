import AppKit
import SwiftUI
import Testing

@testable import MouthtypeMac

@MainActor @Suite(.serialized) struct FormattedPasteSectionTests {
    @Test(arguments: [false, true]) func theSectionRendersEmptyFilledAndWithAnError(enlarged: Bool) throws {
        let fixture = try SettingsTransferFixture()
        defer { fixture.tearDown() }
        FontRegistry.registerBundledFonts()
        let suffix = enlarged ? "-easy" : ""
        func render(_ name: String, dark: Bool) throws -> Data? {
            let section = FormattedPasteSection(model: fixture.model).panelRows(fixture.model)
                .environment(\.designReading, DesignReading(enlarged: enlarged))
                .padding(16).frame(width: 540).background(DesignPalette.bg)
            let bitmap = try SettingsRender.render(section, dark: dark, size: NSSize(width: 540, height: 320))
            #expect(bitmap.pixelsWide > 0 && bitmap.pixelsHigh > 0)
            try SettingsRender.save(bitmap, name: "formatted-paste-\(name)\(suffix)\(dark ? "-dark" : "")")
            return bitmap.tiffRepresentation
        }
        let empty = try [false, true].map { try render("empty", dark: $0) }
        fixture.model.addFormattedPaste(bundleID: "com.apple.finder")
        fixture.model.addFormattedPaste(bundleID: "test.not.installed")
        let filled = try [false, true].map { try render("filled", dark: $0) }
        #expect(empty[0] != filled[0] && empty[1] != filled[1])
        fixture.model.addFormattedPasteApplication(at: URL(fileURLWithPath: "/tmp/nothing.txt"))
        let failed = try render("error", dark: false)
        #expect(failed != filled[0])
    }

    @Test func theJumpMenuOffersTheSection() {
        #expect(AdvancedSection.allCases.contains(.formatted))
        #expect(AdvancedSection.formatted.rawValue == "Paste with formatting")
    }
}
