import AppKit
import MouthtypeCore
import MouthtypeTestSupport
import SwiftUI
import Testing
@testable import MouthtypeMac

/// `count` people who each say one sentence.
private struct NamesEngine: Transcriber {
    let count: Int
    let id = "names", displayName = "Names"
    var words: [WordTiming] {
        (0..<count).flatMap { person in
            "Person \(person + 1) joins and says a sentence that runs well past the width of the sheet so it has to stop.".split(separator: " ")
                .enumerated().map { index, word in
                    let start = Double(person * 10) + Double(index) * 0.3
                    return WordTiming(word: String(word), start: start, end: start + 0.2, confidence: 1)
                }
        }
    }
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(text: words.map(\.word).joined(separator: " "), words: words, processingSeconds: 0, engineID: id)
    }
}
private struct NamesDecoder: AudioFileDecoding {
    func decode(_ url: URL, limits: AudioFileLimits) async throws -> DecodedAudioFile {
        DecodedAudioFile(samples: [0.1], durationSeconds: 252)
    }
}
private struct NamesSpeakers: SpeakerDiarizing {
    let count: Int
    func prepare(report: @escaping @Sendable (EnginePreparation) async -> Void) async throws {}
    func spans(in samples: [Float]) async throws -> [SpeakerSpan] {
        (0..<count).map { SpeakerSpan(speaker: "\($0)", start: Double($0 * 10), end: Double($0 * 10 + 9)) }
    }
}

/// A window that reports itself key without ever being shown, so SwiftUI follows the focus in it.
private final class KeyProbeWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

@MainActor @Suite(.serialized) struct SpeakerNamesRenderTests {
    private static let long = "Dr. Anastasia Wilhelmina Featherstonehaugh-Montgomery III, chair"

    private func queue(_ count: Int, files: [String] = ["standup.m4a"]) async -> FileTranscriptionQueue {
        let queue = FileTranscriptionQueue(
            makeJob: { AudioFileTranscription(decoder: NamesDecoder(), engine: NamesEngine(count: count)) },
            makeSpeakerDiarizer: { NamesSpeakers(count: count) }, defaults: TestDefaults.make("speaker-names-render"), copy: { _ in })
        queue.setIdentifySpeakers(true)
        queue.add(files.map { URL(fileURLWithPath: "/not-opened/\($0)") })
        await awaitCondition { !queue.isBusy }
        return queue
    }

    private func page(_ queue: FileTranscriptionQueue, name: String, size: NSSize) throws {
        for dark in [false, true] {
            let view = FileTranscriptionView(queue: queue, choose: {}, save: {}, saveAll: {}, clearFinished: {}, remove: { _ in })
            let bitmap = try SettingsRender.render(view, dark: dark, size: size)
            try SettingsRender.save(bitmap, name: "\(name)-\(dark ? "dark" : "light")")
        }
    }

    /// The sheet at the size it asks for, which has to fit the smallest window.
    private func sheet(_ queue: FileTranscriptionQueue, _ naming: SpeakerNaming, name: String) throws {
        for dark in [false, true] {
            let content = SpeakerNamesSheet(queue: queue, naming: naming, close: {})
            let fitting = NSHostingView(rootView: content).fittingSize
            #expect(fitting.width == 500 && fitting.height > 150)
            #expect(fitting.height <= FileTranscriptionView.minimumSize.height)
            let bitmap = try SettingsRender.render(content, dark: dark, size: fitting)
            try SettingsRender.save(bitmap, name: "\(name)-\(dark ? "dark" : "light")")
        }
    }

    @Test(arguments: [2, 8])
    func theButtonAndSheetRender(count: Int) async throws {
        let queue = await queue(count)
        let id = try #require(queue.items.first?.id)
        try page(queue, name: "button-\(count)", size: FileTranscriptionView.size)
        try page(queue, name: "button-\(count)-minimum", size: FileTranscriptionView.minimumSize)
        try sheet(queue, try #require(queue.speakerNaming(id)), name: "sheet-\(count)-empty")

        let naming = try #require(queue.speakerNaming(id))
        #expect(Self.long.count >= 60)
        naming.names[1] = String(Self.long.prefix(60))
        naming.names[2] = "Bo"
        try sheet(queue, naming, name: "sheet-\(count)-typed")

        #expect(queue.apply(naming))
        try page(queue, name: "named-\(count)", size: FileTranscriptionView.size)
        try page(queue, name: "named-\(count)-minimum", size: FileTranscriptionView.minimumSize)
    }

    @Test func aListOfFilesAtTheSmallestSizeKeepsTheButton() async throws {
        let queue = await queue(2, files: ["standup.m4a", "interview.m4a", "budget review.mp4", "voice memo.ogg"])
        try page(queue, name: "button-four-files-minimum", size: FileTranscriptionView.minimumSize)
    }

    @Test func aSheetWhoseTranscriptWasReplacedSaysSo() async throws {
        let queue = await queue(2)
        let id = try #require(queue.items.first?.id)
        let stale = try #require(queue.speakerNaming(id))
        stale.names[1] = "Ana"
        let first = try #require(queue.speakerNaming(id))
        first.names[2] = "Bo"
        #expect(queue.apply(first))
        #expect(queue.namingBlocker(stale) != nil)
        try sheet(queue, stale, name: "sheet-stale")
    }

    private func fields(_ view: NSView) -> [NSTextField] {
        ((view as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? []) + view.subviews.flatMap(fields)
    }

    /// Every accessibility label under `element`, by identifier.
    private func labels(_ element: Any, depth: Int = 0) -> [String: String] {
        guard depth < 40, let object = element as? NSObject else { return [:] }
        var found: [String: String] = [:]
        if object.responds(to: NSSelectorFromString("accessibilityIdentifier")),
            let id = object.value(forKey: "accessibilityIdentifier") as? String, !id.isEmpty,
            object.responds(to: NSSelectorFromString("accessibilityLabel")),
            let label = object.value(forKey: "accessibilityLabel") as? String
        {
            found[id] = label
        }
        guard object.responds(to: NSSelectorFromString("accessibilityChildren")) else { return found }
        for child in (object.value(forKey: "accessibilityChildren") as? [Any]) ?? [] {
            found.merge(labels(child, depth: depth + 1)) { first, _ in first }
        }
        return found
    }

    @Test func voiceOverReadsOneLabelledFieldPerSpeaker() async throws {
        _ = NSApplication.shared
        // SwiftUI only builds its accessibility tree for a process that says an assistive client is there.
        NSApp.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: NSNumber(value: true), with: "AXEnhancedUserInterface")
        let queue = await queue(8)
        let id = try #require(queue.items.first?.id)
        let naming = try #require(queue.speakerNaming(id))
        let (host, window) = SettingsRender.host(
            SpeakerNamesSheet(queue: queue, naming: naming, close: {}), dark: false, size: NSSize(width: 500, height: 460))
        defer { withExtendedLifetime(window) {} }
        await awaitCondition { (1...8).allSatisfy { labels(host)["speaker-name-\($0)"] != nil } }
        let found = labels(host)
        for number in 1...8 { #expect(found["speaker-name-\(number)"] == "Name for Speaker \(number)") }
        #expect(found["speaker-names-save"] == "Save speaker names")
        #expect(found["speaker-names-close"] == "Close without saving")
    }

    private func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: code))
    }

    @Test func theSheetWorksFromTheKeyboard() async throws {
        _ = NSApplication.shared
        let queue = await queue(8)
        let id = try #require(queue.items.first?.id)
        let naming = try #require(queue.speakerNaming(id))
        var closed = 0
        let window = KeyProbeWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 460), styleMask: [], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: SpeakerNamesSheet(queue: queue, naming: naming, close: { closed += 1 }))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        defer { withExtendedLifetime(window) {} }
        await awaitCondition { fields(host).count == 8 }
        let all = fields(host)
        #expect(all.count == 8)
        func focusedField() -> Int? { all.firstIndex { $0.currentEditor() != nil }.map { $0 + 1 } }

        // The first name has the focus as the sheet opens.
        await awaitCondition { focusedField() == 1 }
        #expect(focusedField() == 1)

        // Tab goes through every name in order, including the ones below the fold, and Shift-Tab comes back.
        for number in 2...8 {
            window.sendEvent(try key("\t", code: 48, in: window))
            await awaitCondition { focusedField() == number }
            #expect(focusedField() == number, "Tab didn't reach Speaker \(number)")
            host.layoutSubtreeIfNeeded()
        }
        for number in (1...7).reversed() {
            window.sendEvent(try key("\u{19}", code: 48, modifiers: .shift, in: window))
            await awaitCondition { focusedField() == number }
            #expect(focusedField() == number, "Shift-Tab didn't reach Speaker \(number)")
            host.layoutSubtreeIfNeeded()
        }

        // Typing reaches the draft, and Command-Return saves it.
        let editor = try #require(all[0].currentEditor() as? NSTextView)
        editor.insertText("Ana", replacementRange: editor.selectedRange())
        await awaitCondition { naming.names[1] == "Ana" }
        #expect(naming.names[1] == "Ana")
        #expect(window.performKeyEquivalent(with: try key("\r", code: 36, modifiers: .command, in: window)))
        await awaitCondition { closed == 1 }
        #expect(closed == 1 && queue.items[0].model.text.contains("Ana: Person 1"))

        #expect(window.performKeyEquivalent(with: try key("\u{1b}", code: 53, in: window)))
        await awaitCondition { closed == 2 }
        #expect(closed == 2)
        #expect(!window.isVisible)
    }

    private func render(_ alert: NSAlert, name: String, dark: Bool) throws {
        alert.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        alert.layout()
        let view = try #require(alert.window.contentView)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        alert.window.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            NSRect(origin: .zero, size: view.bounds.size).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        view.cacheDisplay(in: view.bounds, to: bitmap)
        #expect(!alert.window.isVisible)
        try SettingsRender.save(bitmap, name: "\(name)-\(dark ? "dark" : "light")")
    }

    @Test func theRunAgainQuestionRenders() throws {
        for dark in [false, true] {
            try render(FileTranscriptionPanels.replaceAlert(["standup.m4a"]), name: "run-again-question", dark: dark)
        }
    }

    @Test func theQuitQuestionAboutNamesRenders() throws {
        for dark in [false, true] {
            let losses = FileTranscriptionQueue.QuitLosses(unsaved: 1, unsavedNames: true)
            try render(FileTranscriptionPanels.quitAlert(losses), name: "quit-question-names", dark: dark)
        }
    }
}
