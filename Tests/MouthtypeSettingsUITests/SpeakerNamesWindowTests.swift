import AppKit
import MouthtypeCore
import MouthtypeTestSupport
import SwiftUI
import Testing
@testable import MouthtypeMac

private struct WindowEngine: Transcriber {
    let id = "window-names", displayName = "Names"
    static let words = [
        WordTiming(word: "Hello.", start: 0, end: 0.5, confidence: 1), WordTiming(word: "Hi.", start: 2, end: 2.5, confidence: 1),
    ]
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(text: "Hello. Hi.", words: Self.words, processingSeconds: 0, engineID: id)
    }
}
private struct WindowDecoder: AudioFileDecoding {
    func decode(_ url: URL, limits: AudioFileLimits) async throws -> DecodedAudioFile {
        DecodedAudioFile(samples: [0.1], durationSeconds: 4)
    }
}
private struct WindowSpeakers: SpeakerDiarizing {
    func prepare(report: @escaping @Sendable (EnginePreparation) async -> Void) async throws {}
    func spans(in samples: [Float]) async throws -> [SpeakerSpan] {
        [SpeakerSpan(speaker: "a", start: 0, end: 1.5), SpeakerSpan(speaker: "b", start: 1.5, end: 4)]
    }
}

@MainActor private final class TakenKeys {
    var codes: [UInt16] = []
}

/// A window that reports itself key without ever being shown, so SwiftUI follows the focus in it.
private final class ComposingProbeWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

/// The real window and page. It is ordered in, as AppKit only puts a sheet up over such a window, but it and its sheets are
/// transparent, it ignores the mouse, and the app is never activated.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct SpeakerNamesWindowTests {
    private static let unnamed = "Speaker 1: Hello.\n\nSpeaker 2: Hi."

    private func queue(_ files: [String] = ["talk.wav"]) async -> FileTranscriptionQueue {
        _ = NSApplication.shared
        // SwiftUI only builds its accessibility tree for a process that says an assistive client is there.
        NSApp.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: NSNumber(value: true), with: "AXEnhancedUserInterface")
        let queue = FileTranscriptionQueue(
            makeJob: { AudioFileTranscription(decoder: WindowDecoder(), engine: WindowEngine()) },
            makeSpeakerDiarizer: { WindowSpeakers() }, defaults: TestDefaults.make("speaker-names-window"), copy: { _ in })
        queue.setIdentifySpeakers(true)
        queue.add(files.map { URL(fileURLWithPath: "/not-opened/\($0)") })
        await awaitCondition { !queue.isBusy }
        return queue
    }

    private func open(_ queue: FileTranscriptionQueue) -> (FileTranscriptionWindow, NSWindow) {
        let controller = FileTranscriptionWindow(queue: queue)
        let window = controller.window!
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.animationBehavior = .none
        window.orderFrontRegardless()
        return (controller, window)
    }

    /// Also what keeps the controller alive for the test, as the app keeps its own.
    private func close(_ controller: FileTranscriptionWindow) {
        guard let window = controller.window else { return }
        for sheet in window.sheets.reversed() { window.endSheet(sheet) }
        window.delegate = nil
        window.orderOut(nil)
    }

    /// The sheet over `window`, made transparent as soon as it is there.
    private func sheet(over window: NSWindow, other: NSWindow? = nil) async -> NSWindow? {
        await awaitCondition {
            window.attachedSheet?.alphaValue = 0
            return window.attachedSheet != nil && window.attachedSheet !== other
        }
        return window.attachedSheet === other ? nil : window.attachedSheet
    }

    private func element(_ element: Any, depth: Int = 0, where matches: (NSObject) -> Bool) -> NSObject? {
        guard depth < 40, let object = element as? NSObject else { return nil }
        if matches(object) { return object }
        guard object.responds(to: NSSelectorFromString("accessibilityChildren")) else { return nil }
        for child in (object.value(forKey: "accessibilityChildren") as? [Any]) ?? [] {
            if let found = self.element(child, depth: depth + 1, where: matches) { return found }
        }
        return nil
    }

    private func value(_ object: NSObject, _ key: String) -> String? {
        object.responds(to: NSSelectorFromString(key)) ? object.value(forKey: key) as? String : nil
    }

    /// Presses the page's control as VoiceOver would.
    private func press(_ key: String, _ name: String, in window: NSWindow) async {
        var found: NSObject?
        await awaitCondition {
            found = window.contentView.flatMap { view in element(view) { value($0, key) == name } }
            return found != nil
        }
        guard let found else {
            Issue.record("No control \(name)")
            return
        }
        found.perform(NSSelectorFromString("accessibilityPerformPress"))
    }

    private func views<T: NSView>(_ view: NSView, as type: T.Type) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views($0, as: type) }
    }

    private func fields(_ sheet: NSWindow) -> [NSTextField] {
        sheet.contentView.map { views($0, as: NSTextField.self).filter(\.isEditable) } ?? []
    }

    private func button(_ title: String, in sheet: NSWindow) -> NSButton? {
        sheet.contentView.flatMap { views($0, as: NSButton.self).first { $0.title == title } }
    }

    private func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: code))
    }

    // MARK: The page

    @Test func theButtonPresentsTheSheetAndEscapeDropsAChangedDraft() async throws {
        let queue = await queue()
        let (controller, window) = open(queue)
        defer { close(controller) }
        await press("accessibilityIdentifier", "file-name-speakers", in: window)
        let sheet = try #require(await sheet(over: window))
        let naming = try #require(queue.openNaming)
        #expect(naming.itemID == queue.items[0].id && naming.transcriptRevision == queue.items[0].model.transcriptRevision)

        await awaitCondition { fields(sheet).count == 2 }
        let field = try #require(fields(sheet).first)
        #expect(sheet.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText("Ana", replacementRange: editor.selectedRange())
        await awaitCondition { queue.hasUnsavedNames }
        #expect(naming.names[1] == "Ana" && queue.hasUnsavedNames)

        // Esc cancels, as in the app's other sheets: the typed name goes and the transcript stays as it was.
        #expect(sheet.performKeyEquivalent(with: try key("\u{1b}", code: 53, in: sheet)))
        await awaitCondition { window.attachedSheet == nil }
        #expect(window.attachedSheet == nil && queue.openNaming == nil && !queue.hasUnsavedNames)
        #expect(queue.items[0].model.text == Self.unnamed)
    }

    @Test(arguments: [false, true])
    func runAgainAsksOnTheRealAlert(replace: Bool) async throws {
        let queue = await queue()
        queue.setIdentifySpeakers(false)
        let (controller, window) = open(queue)
        defer { close(controller) }
        await press("accessibilityIdentifier", "file-run-again", in: window)
        let alert = try #require(await sheet(over: window))
        let cancel = try #require(button("Cancel", in: alert)), again = try #require(button("Run again", in: alert))
        #expect(queue.items[0].model.text == Self.unnamed)
        (replace ? again : cancel).performClick(nil)
        await awaitCondition { window.attachedSheet == nil }
        #expect(window.attachedSheet == nil)
        await awaitCondition { !queue.isBusy }
        #expect(queue.items[0].model.text == (replace ? "Hello. Hi." : Self.unnamed))
    }

    @Test(arguments: [false, true])
    func theListsRemoveButtonAsksOnTheRealAlert(clear: Bool) async throws {
        let queue = await queue(["one.wav", "two.wav"])
        let (controller, window) = open(queue)
        defer { close(controller) }
        await press("accessibilityLabel", "Remove one.wav", in: window)
        let alert = try #require(await sheet(over: window))
        let cancel = try #require(button("Cancel", in: alert)), remove = try #require(button("Clear", in: alert))
        #expect(queue.items.count == 2)
        (clear ? remove : cancel).performClick(nil)
        await awaitCondition { window.attachedSheet == nil }
        #expect(queue.items.map(\.model.filename) == (clear ? ["two.wav"] : ["one.wav", "two.wav"]))
    }

    // MARK: The replace question

    @Test func theQuestionWaitsForAnotherSheetToGo() async throws {
        let queue = await queue()
        queue.setIdentifySpeakers(false)
        let (controller, window) = open(queue)
        defer { close(controller) }
        await press("accessibilityIdentifier", "file-name-speakers", in: window)
        let names = try #require(await sheet(over: window))
        // As a drop or a file panel behind the sheet would.
        queue.retry(queue.items[0].id)
        try await Task.sleep(for: .milliseconds(300))
        #expect(window.attachedSheet === names)
        queue.openNaming = nil
        let alert = try #require(await sheet(over: window, other: names))
        try #require(button("Run again", in: alert)).performClick(nil)
        await awaitCondition { queue.items[0].model.text == "Hello. Hi." }
        #expect(queue.items[0].model.text == "Hello. Hi.")
    }

    /// A sheet keeps the window open against every close a person has, so only the app itself could close it under one.
    @Test func theWindowCannotBeClosedUnderTheNamesSheet() async throws {
        let queue = await queue()
        let (controller, window) = open(queue)
        defer { close(controller) }
        await press("accessibilityIdentifier", "file-name-speakers", in: window)
        let sheet = try #require(await sheet(over: window))
        let naming = try #require(queue.openNaming)
        naming.names[1] = "Ana"
        _ = sheet.performKeyEquivalent(with: try key("w", code: 13, modifiers: .command, in: sheet))
        sheet.performClose(nil)
        _ = window.performKeyEquivalent(with: try key("w", code: 13, modifiers: .command, in: window))
        window.performClose(nil)
        window.standardWindowButton(.closeButton)?.performClick(nil)
        try await Task.sleep(for: .milliseconds(300))
        #expect(window.isVisible && window.attachedSheet === sheet && queue.openNaming === naming && queue.hasUnsavedNames)
    }

    /// Orders the closed window back in, without activating the app, and waits long enough for a sheet to come back.
    private func reopen(_ window: NSWindow) async throws {
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(500))
        window.attachedSheet?.alphaValue = 0
    }

    @Test func closingTheWindowDropsTheDraft() async throws {
        let queue = await queue()
        let (controller, window) = open(queue)
        defer { close(controller) }
        await press("accessibilityIdentifier", "file-name-speakers", in: window)
        _ = try #require(await sheet(over: window))
        try #require(queue.openNaming).names[1] = "Ana"
        window.close()
        #expect(!window.isVisible && queue.openNaming == nil && !queue.hasUnsavedNames)
        try await reopen(window)
        #expect(window.attachedSheet == nil && window.sheets.isEmpty && queue.openNaming == nil)
        #expect(queue.items[0].model.text == Self.unnamed)
    }

    @Test(arguments: [false, true])
    func closingTheWindowAnswersEachOpenQuestionOnce(behindAnotherSheet: Bool) async throws {
        let queue = await queue(["one.wav", "two.wav"])
        queue.setIdentifySpeakers(false)
        let (controller, window) = open(queue)
        defer { close(controller) }
        // Count what the window's questions answer.
        let ask = try #require(queue.askToReplace)
        var answers: [String: [Bool]] = [:]
        queue.askToReplace = { names, hasNotes, hasNames, answer in
            ask(names, hasNotes, hasNames) {
                answers[names[0], default: []].append($0)
                answer($0)
            }
        }
        if behindAnotherSheet {
            await press("accessibilityIdentifier", "file-name-speakers", in: window)
            _ = try #require(await sheet(over: window))
        }
        queue.retry(queue.items[0].id)
        queue.retry(queue.items[1].id)
        _ = try #require(await sheet(over: window))
        window.close()
        #expect(answers == ["one.wav": [false], "two.wav": [false]])
        try await reopen(window)
        #expect(window.attachedSheet == nil && window.sheets.isEmpty && queue.openNaming == nil && !queue.isBusy)
        #expect(answers == ["one.wav": [false], "two.wav": [false]])
        #expect(queue.items.map(\.model.state) == [.finished, .finished] && queue.unsavedCount == 2)
        // Both count as cancelled, so both can be asked about again.
        var asked: [[String]] = []
        queue.askToReplace = { names, _, _, _ in asked.append(names) }
        queue.retry(queue.items[0].id)
        queue.retry(queue.items[1].id)
        #expect(asked == [["one.wav"], ["two.wav"]])
    }

    // MARK: Input methods

    /// Stands in for an input method, which takes a key from the field editor: notes each key that gets that far and lets it go
    /// no further. SwiftUI only takes its own class of field editor, so this one's class is narrowed rather than replaced.
    private func takeKeys(from editor: NSTextView) throws -> TakenKeys {
        let taken = TakenKeys()
        let base: AnyClass = type(of: editor)
        let narrowed: AnyClass = try #require(objc_allocateClassPair(base, "MouthtypeTakesKeys\(UUID().uuidString)", 0))
        let keyDown: @convention(block) (NSTextView, NSEvent) -> Void = { _, event in
            let code = event.keyCode
            MainActor.assumeIsolated { taken.codes.append(code) }
        }
        class_addMethod(narrowed, #selector(NSResponder.keyDown(with:)), imp_implementationWithBlock(keyDown), "v@:@")
        objc_registerClassPair(narrowed)
        object_setClass(editor, narrowed)
        return taken
    }

    /// While an input method has marked text, its keys are its own. A window that reports itself key is used, so the
    /// shortcuts and the focus behave as in the app.
    @Test func keysBelongToTheInputMethodWhileTextIsMarked() async throws {
        let queue = await queue()
        let naming = try #require(queue.speakerNaming(queue.items[0].id))
        var closed = 0
        let window = ComposingProbeWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 460), styleMask: [], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: SpeakerNamesSheet(queue: queue, naming: naming, close: { closed += 1 }))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        defer { withExtendedLifetime(window) {} }
        await awaitCondition { fields(window).count == 2 }
        let all = fields(window)
        await awaitCondition { all[0].currentEditor() != nil }
        let editor = try #require(all[0].currentEditor() as? NSTextView)
        func mark(_ text: String) async throws {
            editor.setMarkedText(
                text, selectedRange: NSRange(location: text.utf16.count, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            #expect(editor.hasMarkedText())
            try await Task.sleep(for: .milliseconds(100))
        }
        let base: AnyClass = type(of: editor)
        let taken = try takeKeys(from: editor)
        try await mark("\u{306B}\u{307B}\u{3093}")

        // As AppKit dispatches them: a key no shortcut takes goes on to the field editor, and so to the input method.
        for event in [
            try key("\r", code: 36, modifiers: .command, in: window), try key("\u{1b}", code: 53, in: window),
            try key("\t", code: 48, in: window),
        ] {
            if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(taken.codes == [36, 53, 48])
        #expect(closed == 0 && queue.items[0].model.text == Self.unnamed)
        #expect(all[0].currentEditor() != nil && all[1].currentEditor() == nil)

        // Once the text is committed, the keys are the sheet's again.
        object_setClass(editor, base)
        editor.insertText("\u{65E5}\u{672C}", replacementRange: NSRange(location: NSNotFound, length: 0))
        await awaitCondition { naming.names[1] == "\u{65E5}\u{672C}" }
        try await Task.sleep(for: .milliseconds(100))
        #expect(window.performKeyEquivalent(with: try key("\r", code: 36, modifiers: .command, in: window)))
        await awaitCondition { closed == 1 }
        #expect(closed == 1 && queue.items[0].model.text.hasPrefix("\u{65E5}\u{672C}: Hello."))
        #expect(!window.isVisible)
    }

    @Test func saveWithTheMouseCommitsTheMarkedTextFirst() async throws {
        let queue = await queue()
        let naming = try #require(queue.speakerNaming(queue.items[0].id))
        var closed = 0
        let window = ComposingProbeWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 460), styleMask: [], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: SpeakerNamesSheet(queue: queue, naming: naming, close: { closed += 1 }))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        defer { withExtendedLifetime(window) {} }
        await awaitCondition { fields(window).first?.currentEditor() != nil }
        let editor = try #require(fields(window).first?.currentEditor() as? NSTextView)
        editor.setMarkedText(
            "\u{65E5}\u{672C}", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(100))
        await press("accessibilityIdentifier", "speaker-names-save", in: window)
        await awaitCondition { closed == 1 }
        #expect(closed == 1 && !editor.hasMarkedText())
        #expect(queue.items[0].model.text.hasPrefix("\u{65E5}\u{672C}: Hello."))
    }

    /// The sheet with two fields in a window of its own, the first one focused.
    private func probe(
        _ queue: FileTranscriptionQueue, _ naming: SpeakerNaming, close: @escaping () -> Void
    ) async -> ComposingProbeWindow {
        let window = ComposingProbeWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 460), styleMask: [], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: SpeakerNamesSheet(queue: queue, naming: naming, close: close))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        await awaitCondition { fields(window).count == 2 && fields(window)[0].currentEditor() != nil }
        return window
    }

    /// A text view of some other window, as an editor elsewhere in the app is.
    private func elsewhere() -> (NSWindow, NSTextView) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        window.contentView = view
        window.makeFirstResponder(view)
        return (window, view)
    }

    private func markText(_ text: String, in editor: NSTextView) async throws {
        editor.setMarkedText(
            text, selectedRange: NSRange(location: text.utf16.count, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(editor.hasMarkedText())
        try await Task.sleep(for: .milliseconds(100))
    }

    @Test func composingElsewhereLeavesTheSheetsKeysAlone() async throws {
        let queue = await queue()
        let naming = try #require(queue.speakerNaming(queue.items[0].id))
        var closed = 0
        let window = await probe(queue, naming) { closed += 1 }
        let (other, view) = elsewhere()
        defer { withExtendedLifetime((window, other)) {} }
        try await markText("\u{306B}", in: view)
        #expect(window.performKeyEquivalent(with: try key("\u{1b}", code: 53, in: window)))
        await awaitCondition { closed == 1 }
        #expect(closed == 1)
        #expect(window.performKeyEquivalent(with: try key("\r", code: 36, modifiers: .command, in: window)))
        await awaitCondition { closed == 2 }
        #expect(closed == 2 && view.hasMarkedText())
    }

    @Test func textElsewhereDoesNotEndTheSheetsComposing() async throws {
        let queue = await queue()
        let naming = try #require(queue.speakerNaming(queue.items[0].id))
        var closed = 0
        let window = await probe(queue, naming) { closed += 1 }
        let (other, view) = elsewhere()
        defer { withExtendedLifetime((window, other)) {} }
        let editor = try #require(fields(window)[0].currentEditor() as? NSTextView)
        try await markText("\u{306B}", in: editor)
        view.insertText("typed", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(100))
        _ = window.performKeyEquivalent(with: try key("\r", code: 36, modifiers: .command, in: window))
        _ = window.performKeyEquivalent(with: try key("\u{1b}", code: 53, in: window))
        try await Task.sleep(for: .milliseconds(200))
        #expect(closed == 0 && editor.hasMarkedText() && queue.items[0].model.text == Self.unnamed)
    }

    @Test func saveCommitsTheSheetsFieldToItsSpeakerAndNoOtherEditor() async throws {
        let queue = await queue()
        let naming = try #require(queue.speakerNaming(queue.items[0].id))
        var closed = 0
        let window = await probe(queue, naming) { closed += 1 }
        let (other, view) = elsewhere()
        defer { withExtendedLifetime((window, other)) {} }
        let second = fields(window)[1]
        #expect(window.makeFirstResponder(second))
        let editor = try #require(second.currentEditor() as? NSTextView)
        try await markText("\u{65E5}\u{672C}", in: editor)
        // Marked after the sheet's, so it is the last one heard from.
        try await markText("\u{306B}", in: view)
        await press("accessibilityIdentifier", "speaker-names-save", in: window)
        await awaitCondition { closed == 1 }
        #expect(closed == 1 && !editor.hasMarkedText() && view.hasMarkedText())
        #expect(queue.items[0].model.text == "Speaker 1: Hello.\n\n\u{65E5}\u{672C}: Hi.")
    }

    /// Moving to another field commits what was marked, and the keys are the sheet's again.
    @Test func leavingAComposingFieldGivesTheSheetItsKeysBack() async throws {
        let queue = await queue()
        let naming = try #require(queue.speakerNaming(queue.items[0].id))
        var closed = 0
        let window = await probe(queue, naming) { closed += 1 }
        defer { withExtendedLifetime(window) {} }
        let editor = try #require(fields(window)[0].currentEditor() as? NSTextView)
        try await markText("\u{306B}", in: editor)
        #expect(window.makeFirstResponder(fields(window)[1]))
        try await Task.sleep(for: .milliseconds(200))
        #expect(window.performKeyEquivalent(with: try key("\u{1b}", code: 53, in: window)))
        await awaitCondition { closed == 1 }
        #expect(closed == 1)
    }
}
