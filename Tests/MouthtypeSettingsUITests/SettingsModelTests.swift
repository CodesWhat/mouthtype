import AppKit
import Foundation
import MouthtypeTestSupport
import SwiftUI
import Testing
import os
@testable import MouthtypeCore
@testable import MouthtypeMac

@MainActor @Suite struct SettingsModelTests {
    @Test func revealAdvancedTurnsTheSwitchOnAndOpensTheAdvancedPage() throws {
        let name = TestDefaults.name("SettingsModelReveal")
        let defaults = try #require(TestDefaults.suite(name))
        let model = SettingsModel(defaults: defaults)
        #expect(!model.advancedOptions)
        model.revealAdvanced(.boostWords)
        #expect(model.settingsRevealed == .boostWords, "the hint lands on its row")
        #expect(model.advancedOptions)
        #expect(model.settingsOpen)
        #expect(model.modalPage == .advanced)
        #expect(SettingsModel(defaults: defaults).advancedOptions)
    }

    @Test func healthShowsTheSpeedRowFromASeededSummary() throws {
        FontRegistry.registerBundledFonts()
        let name = TestDefaults.name("SettingsModelSpeed")
        let defaults = try #require(TestDefaults.suite(name))
        let model = SettingsModel(defaults: defaults)
        let diagnostics = SettingsDiagnostics()
        #expect(diagnostics.latencyReadout == nil)
        diagnostics.latency = LatencySummary(takes: 50, speechMs: 210, cleanupMs: 480, insertMs: 30, keyUpToInsertedMs: 720)
        #expect(diagnostics.latencyReadout == "Speed (last 50 takes): speech 0.21 s · cleanup 0.48 s · insert 0.03 s")
        diagnostics.latency = LatencySummary(takes: 8, speechMs: 210, cleanupMs: nil, insertMs: 30, keyUpToInsertedMs: nil)
        #expect(diagnostics.latencyReadout == "Speed (last 8 takes): speech 0.21 s · insert 0.03 s")
        func height() -> CGFloat {
            let view = SettingsDiagnosticsView(state: diagnostics, model: model, actions: SettingsActions())
            let rows = view.panelRows(model, actions: SettingsActions(diagnostics: diagnostics))
            return NSHostingView(rootView: rows.frame(width: 600)).fittingSize.height
        }
        let withRow = height()
        diagnostics.latency = nil
        #expect(withRow > height(), "the Speed row only shows with a summary")
    }

    @Test func refreshReloadsTheAutoDetectListAndTellsOnlyOfAnEngineChange() throws {
        let fixture = try SettingsTransferFixture()
        defer { fixture.tearDown() }
        let model = fixture.model
        model.setAutoDetectLanguages([.english])
        DictationLanguageSetting.setAutoDetectLanguages([.french], in: fixture.defaults)
        let told = fixture.calls.languages.count
        model.refresh()
        #expect(model.autoDetectLanguages == [.french] && !model.usesWhisper)
        #expect(fixture.calls.languages.count == told, "the engine stays, so nothing is told")
        DictationLanguageSetting.setAutoDetectLanguages([.french, .japanese], in: fixture.defaults)
        model.refresh()
        #expect(model.autoDetectLanguages == [.french, .japanese] && model.usesWhisper)
        #expect(fixture.calls.languages.count == told + 1)
        // Picking the old list again is a change.
        model.setAutoDetectLanguages([.english])
        #expect(DictationLanguageSetting.savedAutoDetectLanguages(fixture.defaults) == [.english])
    }

    /// The editor is open and no sheet is up yet, as between the click and the sheet showing.
    @Test(arguments: [false, true])
    func aPageThatGoesBeforeItsSheetIsUpEndsEditing(custom: Bool) async throws {
        let folder = TestScratch.folder("page-without-sheet")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let phrases = PhraseEditor(store: FilePhrases(url: folder.appendingPathComponent("phrases.json")))
        let transforms = CustomTransformEditor(store: CustomTransformStore(url: folder.appendingPathComponent("custom-transforms.json")))
        let page = PhraseEditorView(editor: phrases, customTransforms: transforms, startTab: custom ? .yours : .phrases)
        let host = NSHostingView(rootView: AnyView(page))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        if custom { transforms.newTransform() } else { phrases.newPhrase() }
        #expect(custom ? transforms.isEditing : phrases.isEditing)
        host.rootView = AnyView(EmptyView())
        for _ in 0..<400 where transforms.isEditing || phrases.isEditing {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!transforms.isEditing && !phrases.isEditing)
    }

    /// The Transforms page keeps the binding, so a list left open would show its sheet again on coming back.
    @Test func aTransformsListThatGoesBeforeItsSheetIsUpShutsIt() async throws {
        let folder = TestScratch.folder("list-without-sheet")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let transforms = CustomTransformEditor(store: CustomTransformStore(url: folder.appendingPathComponent("custom-transforms.json")))
        let open = OSAllocatedUnfairLock(initialState: false)
        let list = CustomTransformsList(
            editor: transforms, undo: DeleteUndo(), sheetOpen: Binding(get: { open.withLock { $0 } }, set: { value in open.withLock { $0 = value } }))
        let host = NSHostingView(rootView: AnyView(list))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        // All in one turn, so the list goes before the sheet can show.
        transforms.newTransform()
        open.withLock { $0 = true }
        host.rootView = AnyView(EmptyView())
        for _ in 0..<400 where transforms.isEditing {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!transforms.isEditing)
        #expect(!open.withLock { $0 })
    }

    @Test func anOpenOrUnsavedLibraryEditorCountsAsEditing() throws {
        let folder = TestScratch.folder("library-editing")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let spellings = SpellingEditor(store: FileVocabulary(url: folder.appendingPathComponent("dictionary.json")))
        let phrases = PhraseEditor(store: FilePhrases(url: folder.appendingPathComponent("phrases.json")))
        let transforms = CustomTransformEditor(store: CustomTransformStore(url: folder.appendingPathComponent("custom-transforms.json")))
        let model = SettingsModel(
            defaults: TestDefaults.make("SettingsModelEditing"), spellings: spellings, phrases: phrases, customTransforms: transforms)
        #expect(!model.isEditingLibrary)

        spellings.newSpelling()
        #expect(model.isEditingLibrary)
        spellings.written = "Sean"
        spellings.save()
        #expect(!model.isEditingLibrary)
        spellings.select(try #require(spellings.words.first))
        #expect(model.isEditingLibrary && !spellings.isDirty)
        spellings.cancel()

        phrases.newPhrase()
        #expect(model.isEditingLibrary)
        phrases.trigger = "sig"
        phrases.expansion = "Regards"
        phrases.save()
        phrases.cancel()
        #expect(!model.isEditingLibrary)
        phrases.select(try #require(phrases.items.first))
        #expect(model.isEditingLibrary && !phrases.isDirty)
        phrases.endEditing()
        #expect(!model.isEditingLibrary)
        phrases.expansion = "Best"
        #expect(model.isEditingLibrary, "unsaved with no sheet")
        phrases.cancel()

        transforms.newTransform()
        #expect(model.isEditingLibrary)
        transforms.name = "Bullets"
        transforms.instruction = "Make a list"
        transforms.save()
        transforms.cancel()
        #expect(!model.isEditingLibrary)
        transforms.select(try #require(transforms.items.first))
        #expect(model.isEditingLibrary && !transforms.isDirty)
        transforms.endEditing()
        transforms.name = "Numbered"
        #expect(model.isEditingLibrary, "unsaved with no sheet")
        transforms.cancel()
        #expect(!model.isEditingLibrary)
    }
}
