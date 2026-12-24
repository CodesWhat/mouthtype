import AppKit
import MouthtypeCore
import SwiftUI
import Testing

@testable import MouthtypeMac

@MainActor @Suite(.serialized) struct SettingsTransferRenderTests {
    @Test(arguments: [false, true]) func theSettingsFileRowRenders(enlarged: Bool) throws {
        let fixture = try SettingsTransferFixture()
        defer { fixture.tearDown() }
        FontRegistry.registerBundledFonts()
        #expect(AdvancedSection.allCases.last == .settingsFile)
        for dark in [false, true] {
            let row = SettingsFileSection(transfer: fixture.model.transfer)
                .environment(\.designReading, DesignReading(enlarged: enlarged))
                .padding(16).frame(width: 540).background(DesignPalette.bg)
            try render(row, width: 540, name: "settings-file-row\(enlarged ? "-easy" : "")", dark: dark)
        }
    }

    @Test(arguments: [false, true]) func theImportSheetRendersEveryState(enlarged: Bool) throws {
        let fixture = try SettingsTransferFixture()
        defer { fixture.tearDown() }
        FontRegistry.registerBundledFonts()
        try fixture.vocabulary.save(heard: "priya", written: "Priya")
        let suffix = enlarged ? "-easy" : ""
        var dictionary: [Any] = [["heard": "priya", "written": "Prya"]]
        for number in 1...30 { dictionary.append(["heard": "heard \(number)", "written": "Written\(number)"]) }
        let data = try SettingsTransferFixture.file(
            settings: ["pill.position": "top", "pill.size": "large", "app.easyReader": true, "recording.sounds": "loud", "from.later": 1],
            dictionary: dictionary, phrases: [["trigger": "sign off", "expansion": String(repeating: "Thanks and regards. ", count: 20)]])

        fixture.preview(data)
        #expect(fixture.model.transfer.canImport)
        try renderSheet(fixture, enlarged: enlarged, name: "settings-import-preview\(suffix)")

        fixture.preview(try SettingsTransferFixture.file())
        #expect(!fixture.model.transfer.canImport)
        try renderSheet(fixture, enlarged: enlarged, name: "settings-import-nothing\(suffix)")

        fixture.preview(Data("nope".utf8))
        try renderSheet(fixture, enlarged: enlarged, name: "settings-import-refused\(suffix)")

        fixture.model.importBlocker = { "Finish or cancel the current dictation first." }
        fixture.preview(data)
        try renderSheet(fixture, enlarged: enlarged, name: "settings-import-busy\(suffix)")

        fixture.model.importBlocker = { nil }
        fixture.model.applyImportedSpeakers = { _ in "Finish the file transcription first." }
        fixture.preview(try SettingsTransferFixture.file(settings: ["pill.position": "top", "files.identifySpeakers": true]))
        fixture.model.transfer.confirmImport()
        #expect(fixture.model.transfer.result != nil)
        try renderSheet(fixture, enlarged: enlarged, name: "settings-import-done\(suffix)")
    }

    private func renderSheet(_ fixture: SettingsTransferFixture, enlarged: Bool, name: String) throws {
        for dark in [false, true] {
            let sheet = SettingsImportView(transfer: fixture.model.transfer)
                .environment(\.designReading, DesignReading(enlarged: enlarged))
            try render(sheet, width: SettingsImportView.width, name: name, dark: dark)
        }
    }

    private func render(_ content: some View, width: CGFloat, name: String, dark: Bool) throws {
        let host = NSHostingView(rootView: content.environment(\.colorScheme, dark ? .dark : .light))
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        let size = host.fittingSize
        #expect(size.width == width)
        // The Settings window can't be shorter than this, so a sheet that fits it fits the screen.
        #expect(size.height <= SettingsTheme.windowSize.height, "\(name) is \(size.height) tall")
        host.setFrameSize(size)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        #expect(bitmap.pixelsWide >= Int(size.width) && bitmap.pixelsHigh >= Int(size.height))
        #expect(!window.isVisible)
        try SettingsRender.save(bitmap, name: "\(name)-\(dark ? "dark" : "light")")
    }
}
