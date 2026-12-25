import AppKit
import SwiftUI
import Testing
@testable import MouthtypeMac

@MainActor @Suite(.serialized) struct SpellingImportRenderTests {
    @Test func importPreviewAndErrorsRenderWithoutOpeningAFilePicker() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileVocabulary(url: dir.appendingPathComponent("dictionary.json"))
        try store.save(heard: "mouth type", written: "Mouthtype")
        let editor = SpellingEditor(store: store)
        FontRegistry.registerBundledFonts()
        editor.previewImport(data: Data("heard,written\nshawn,Sean\nmouth type,Mouthtype\nshawn,Sean".utf8), fileName: "team-names.csv")
        try render(editor, name: "spelling-import-ready", size: NSSize(width: 720, height: 560))
        #expect(editor.canImport)
        #expect(try store.allRules().count == 1)
        editor.cancelImport()
        editor.previewImport(
            data: Data("heard,written\nmouth type,Other\n,Missing\nnew,New".utf8),
            fileName: "Team names and exact aliases for the forthcoming customer support and product documentation rollout with conflicts to resolve before importing.csv")
        try render(editor, name: "spelling-import-errors", size: NSSize(width: 620, height: 520))
        #expect(!editor.canImport)
        editor.cancelImport()
        editor.previewImport(data: Data("bad header".utf8), fileName: "invalid.csv")
        try render(editor, name: "spelling-import-invalid", size: NSSize(width: 620, height: 480))
        #expect(editor.importPreview?.problem != nil)
    }

    @Test func importSheetRendersAllValidWarningsAndManyRowsInLightAndDark() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileVocabulary(url: dir.appendingPathComponent("dictionary.json"))
        try store.save(heard: "priya", written: "Priya")
        let editor = SpellingEditor(store: store)
        FontRegistry.registerBundledFonts()
        editor.previewImport(data: Data("heard,written\nshawn,Sean\npriya,Priya\ndry doc,Drydock".utf8), fileName: "names.csv")
        #expect(editor.canImport)
        try renderBoth(editor, name: "spelling-import-sheet-valid")
        editor.cancelImport()
        editor.previewImport(data: Data("heard,written\nshawn,Sean\npriya,Priya\n,Hyprland\nomar key,Omarchy\nwin,Winn".utf8), fileName: "names.csv")
        #expect(!editor.canImport)
        #expect(editor.importPreview?.rows.contains { $0.everydayWarning != nil } == true)
        try renderBoth(editor, name: "spelling-import-sheet-invalid")
        editor.cancelImport()
        var many = "heard,written\n"
        for n in 1...20 { many += "heard \(n),Written\(n)\n" }
        many += ",Late error\n"
        editor.previewImport(data: Data(many.utf8), fileName: "many.csv")
        #expect(!editor.canImport)
        try renderBoth(editor, name: "spelling-import-sheet-many-invalid-late")
        editor.cancelImport()
        editor.previewImport(data: Data(many.split(separator: "\n").dropLast().joined(separator: "\n").utf8), fileName: "many.csv")
        #expect(editor.canImport)
        try renderBoth(editor, name: "spelling-import-sheet-many")
    }

    @Test func typeWhisperSheetRendersTheLeftOutNoteWithAndWithoutRowsInLightAndDark() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let editor = SpellingEditor(store: FileVocabulary(url: dir.appendingPathComponent("dictionary.json")))
        FontRegistry.registerBundledFonts()
        let leftOut = """
            {"type":"term","original":"Sleeping","isEnabled":false},
            {"type":"term","original":"Dozing","isEnabled":false},
            {"type":"correction","original":"qu+x","replacement":"Qux","isEnabled":true,"isRegex":true},
            {"type":"correction","original":"um","isEnabled":true},
            {"type":"correction","original":"US","replacement":"United States","caseSensitive":true,"isEnabled":true},
            {"type":"correction","original":"IT","replacement":"information technology","caseSensitive":true,"isEnabled":true}
            """
        let rows = """
            {"type":"term","original":"Blorptastic","isEnabled":true},
            {"type":"correction","original":"zib zab","replacement":"ZibZab","isEnabled":true}
            """
        editor.previewImport(data: Data("[\(rows),\(leftOut)]".utf8), fileName: "dictionary-export.json", source: .typeWhisper)
        #expect(editor.canImport && editor.importPreview?.skippedNote != nil)
        try renderBoth(editor, name: "spelling-import-typewhisper-rows")
        editor.cancelImport()
        editor.previewImport(data: Data("[\(leftOut)]".utf8), fileName: "dictionary-export.json", source: .typeWhisper)
        #expect(!editor.canImport && editor.importPreview?.rows.isEmpty == true)
        #expect(editor.importPreview?.skippedNote != nil && editor.importPreview?.problem == nil)
        try renderBoth(editor, name: "spelling-import-typewhisper-all-left-out")
    }

    /// Every error and warning is in the table, and a long table builds only the rows in view.
    @Test func thousandsOfBadRowsOpenWithoutBuildingEveryOneAndWarningsPastTheFirstRowsShow() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let editor = SpellingEditor(store: FileVocabulary(url: dir.appendingPathComponent("dictionary.json")))
        FontRegistry.registerBundledFonts()
        func open(_ csv: String, expecting rows: Int) async throws {
            editor.previewImport(data: Data(csv.utf8), fileName: "many.csv")
            var built = Set<Int>()
            let started = ContinuousClock.now
            let host = NSHostingView(rootView: SpellingImportView(editor: editor, onRowBuilt: { built.insert($0) }))
            let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            host.setFrameSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            print("\(rows) shown rows opened in \(ContinuousClock.now - started), \(built.count) built")
            #expect(built.contains(0))
            #expect(built.count < 200, "opening built \(built.count) rows")
            let scroll = try #require(descendants(of: host).compactMap { $0 as? NSScrollView }.first)
            let reachedEnd = await awaitCondition {
                let document = scroll.documentView?.frame.height ?? 0
                scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, document - scroll.contentView.bounds.height)))
                scroll.reflectScrolledClipView(scroll.contentView)
                host.layoutSubtreeIfNeeded()
                return built.contains(rows - 1)
            }
            #expect(reachedEnd, "the last row was never built; the furthest was \(built.max() ?? -1)")
            editor.cancelImport()
        }
        try await open("heard,written\n" + String(repeating: ",Missing\n", count: SpellingCSV.maximumRows), expecting: SpellingCSV.maximumRows)
        // Six preview rows, then the two everyday words from far down the file.
        let fine = (1...40).map { "heard \($0),Written\($0)" }.joined(separator: "\n")
        let csv = "heard,written\n\(fine)\nwin,Winn\nwill,Wil\n"
        editor.previewImport(data: Data(csv.utf8), fileName: "many.csv")
        #expect(editor.importPreview?.rows.count { $0.everydayWarning != nil } == 2)
        editor.cancelImport()
        try await open(csv, expecting: 8)
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    private func renderBoth(_ editor: SpellingEditor, name: String) throws {
        for dark in [false, true] {
            let host = NSHostingView(rootView: SpellingImportView(editor: editor).environment(\.colorScheme, dark ? .dark : .light))
            let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            let size = host.fittingSize
            #expect(size.width == SpellingImportView.width)
            host.setFrameSize(size)
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            #expect(bitmap.pixelsWide >= Int(size.width) && bitmap.pixelsHigh >= Int(size.height))
            if let directory = ProcessInfo.processInfo.environment["MOUTHTYPE_SETTINGS_PREVIEWS"] {
                let output = URL(fileURLWithPath: directory, isDirectory: true)
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
            }
        }
    }

    private func render(_ editor: SpellingEditor, name: String, size: NSSize) throws {
        let view = NSHostingView(rootView: SpellingImportView(editor: editor))
        view.setFrameSize(size)
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        #expect(bitmap.pixelsWide >= Int(size.width) && bitmap.pixelsHigh >= Int(size.height))
        if let directory = ProcessInfo.processInfo.environment["MOUTHTYPE_SETTINGS_PREVIEWS"] {
            let output = URL(fileURLWithPath: directory, isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent(name + ".png"))
        }
    }
}
