import AppKit
import MouthtypeTestSupport
import SwiftUI
import Testing

@testable import MouthtypeMac

@Suite(.serialized) @MainActor struct ScratchpadRenderTests {
    private static let short = "Ask Priya about the launch date. Book the room for Thursday."
    private static let long = String(
        repeating: "Notes from the walkthrough: the second screen needs a shorter title, and the export step should say where the file went. ",
        count: 14)

    private func pad(_ text: String, easyReader: Bool = false) -> ScratchpadModel {
        let defaults = TestDefaults.make("scratchpad-render")
        defaults.set(easyReader, forKey: SettingsModel.easyReaderKey)
        let model = ScratchpadModel(pasteboard: .withUniqueName(), defaults: defaults)
        if !text.isEmpty { _ = model.insert(text) }
        return model
    }

    private func renderBoth(_ model: ScratchpadModel, name: String, size: NSSize = ScratchpadView.size) throws {
        for dark in [false, true] {
            let view = ScratchpadView(model: model, shortcutName: { "Right Option" })
            let bitmap = try SettingsRender.render(view, dark: dark, size: size)
            #expect(bitmap.pixelsWide >= Int(size.width))
            guard let directory = ProcessInfo.processInfo.environment["MOUTHTYPE_SETTINGS_PREVIEWS"] else { continue }
            let data = try #require(bitmap.representation(using: .png, properties: [:]))
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            let file = "\(directory)/scratchpad-\(name)-\(dark ? "dark" : "light").png"
            try data.write(to: URL(fileURLWithPath: file))
        }
    }

    @Test func theScratchpadRendersEmptyFilledAndLong() throws {
        for (easy, suffix) in [(false, ""), (true, "-easy-reader")] {
            for (name, text) in [("empty", ""), ("filled", Self.short), ("long", Self.long)] {
                try renderBoth(pad(text, easyReader: easy), name: name + suffix)
                try renderBoth(pad(text, easyReader: easy), name: "minimum-\(name)\(suffix)", size: ScratchpadView.minimumSize)
            }
        }
    }
}
