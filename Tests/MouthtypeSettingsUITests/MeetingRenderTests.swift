import AppKit
import MouthtypeCore
import MouthtypeTestSupport
import SwiftUI
import Testing
@testable import MouthtypeMac

private struct MeetingDecoder: AudioFileDecoding {
    var seconds: Double = 7_140
    func decode(_ url: URL, limits: AudioFileLimits) async throws -> DecodedAudioFile {
        DecodedAudioFile(samples: [0.1], durationSeconds: seconds)
    }
}

/// A few minutes of a made-up meeting, a turn each ten seconds.
private enum RealisticMeeting {
    static let seconds = 160
    static let turns: [(speaker: Int, said: String)] = [
        (1, "All right, let\u{2019}s start with the release. Where did we get to on the sync bug that was holding it up last week?"),
        (
            2,
            """
            It\u{2019}s fixed. The problem was that two devices could write the same record within a second of each other and the older one \
            won. I changed it to compare the revision first, and I\u{2019}ve run it against the three reports we had. All of them come out \
            right now.
            """
        ),
        (1, "Good. Is there anything about it that still worries you?"),
        (
            2,
            """
            Only the upgrade path. Somebody who skips a version will have records with no revision at all. I want to add a test for that \
            before we tag anything, and I can have it done by Wednesday.
            """
        ),
        (
            3,
            """
            While you\u{2019}re in there, the support inbox has had four messages about the export button doing nothing. It turns out it \
            works, it just saves to the last folder used and says nothing about it.
            """
        ),
        (1, "So the fix is telling people where the file went."),
        (3, "Exactly. A line under the button with the folder name, and a way to open it. It\u{2019}s half a day. I\u{2019}ll write it up and pick it up after the release notes."),
        (2, "Please don\u{2019}t put it in this release. We said we\u{2019}d freeze on Monday, and the last time we slipped one small thing in, it cost us a week."),
        (3, "Fine by me. It goes in the next one."),
        (
            1,
            """
            Then the plan is that we freeze Monday, Speaker 2 finishes the upgrade test by Wednesday, and we ship on Thursday if it\u{2019}s \
            green. I\u{2019}ll tell the beta group today so they know what\u{2019}s coming. Anything else?
            """
        ),
        (3, "Just the pricing page. It still shows the old plan names."),
        (1, "I\u{2019}ll fix that this afternoon."),
    ]
    static let notes = """
        SUMMARY
        The sync bug is fixed by comparing revisions first, with a test for upgrades still to write. The export button works but never \
        says where the file went, so that waits for the next release. The team freezes on Monday and ships on Thursday if the tests pass.
        ACTION ITEMS
        - Speaker 2 adds a test for upgrading from a version with no revisions by Wednesday.
        - Speaker 3 writes up the export folder line and builds it for the next release.
        - Speaker 1 tells the beta group today what is coming.
        - Speaker 1 fixes the old plan names on the pricing page this afternoon.
        """

    static var speakerTurns: [SpeakerTurn] {
        turns.enumerated().map { index, turn in
            let said = turn.said.split(separator: " ").map(String.init)
            let each = 9 / Double(said.count)
            return SpeakerTurn(
                speaker: turn.speaker,
                words: said.enumerated().map {
                    let start = Double(index * 10) + Double($0.offset) * each
                    return WordTiming(word: $0.element, start: start, end: start + each, confidence: 1)
                })
        }
    }
}

private struct RealisticEngine: Transcriber {
    let id = "meeting-realistic", displayName = "Render only"
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(
            text: RealisticMeeting.turns.map(\.said).joined(separator: " "), words: RealisticMeeting.speakerTurns.flatMap(\.words),
            processingSeconds: 0, engineID: id)
    }
}

private struct RealisticSpeakers: SpeakerDiarizing {
    func prepare(report: @escaping @Sendable (EnginePreparation) async -> Void) async throws { await report(.cached) }
    func spans(in samples: [Float]) async throws -> [SpeakerSpan] {
        RealisticMeeting.turns.enumerated().map {
            SpeakerSpan(speaker: "\($0.element.speaker)", start: Double($0.offset * 10), end: Double($0.offset * 10) + 9.5)
        }
    }
}

private struct MeetingEngine: Transcriber {
    let id = "meeting-render", displayName = "Render only"
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(
            text: "Shall we start with the release? Yes, the build is green.",
            words: [
                WordTiming(word: "Shall", start: 0, end: 0.2, confidence: 1), WordTiming(word: "we", start: 0.2, end: 0.3, confidence: 1),
                WordTiming(word: "start", start: 0.3, end: 0.5, confidence: 1), WordTiming(word: "with", start: 0.5, end: 0.6, confidence: 1),
                WordTiming(word: "the", start: 0.6, end: 0.7, confidence: 1), WordTiming(word: "release?", start: 0.7, end: 1, confidence: 1),
                WordTiming(word: "Yes,", start: 2, end: 2.2, confidence: 1), WordTiming(word: "the", start: 2.2, end: 2.3, confidence: 1),
                WordTiming(word: "build", start: 2.3, end: 2.5, confidence: 1), WordTiming(word: "is", start: 2.5, end: 2.6, confidence: 1),
                WordTiming(word: "green.", start: 2.6, end: 3, confidence: 1),
            ], processingSeconds: 0, engineID: id)
    }
}

private struct MeetingSpeakers: SpeakerDiarizing {
    func prepare(report: @escaping @Sendable (EnginePreparation) async -> Void) async throws { await report(.cached) }
    func spans(in samples: [Float]) async throws -> [SpeakerSpan] {
        [SpeakerSpan(speaker: "a", start: 0, end: 1.5), SpeakerSpan(speaker: "b", start: 1.5, end: 3)]
    }
}

@MainActor private final class RenderNotesModel: MeetingNotesModel {
    var notesModelName = "Gemma 4 E4B"
    var notesModelSizeMB = 5_150
    var notesModelStatus = NotesModelStatus.downloaded
    var downloads = 0
    var calls = 0
    var reply: @MainActor (Int) async throws -> String = { _ in "" }
    func downloadNotesModel() { downloads += 1 }
    func cancelNotesModelDownload() {}
    func holdNotesModel() {}
    func releaseNotesModel() {}
    func generate(_ prompt: MeetingNotesPrompt) async throws -> String {
        calls += 1
        return try await reply(calls)
    }
}

private struct RenderEnglish: LanguageDetector {
    func hypotheses(for text: String, among candidates: [DictationLanguage]) -> [(language: DictationLanguage, confidence: Double)] { [] }
    func bestGuess(for text: String) -> (language: DictationLanguage, confidence: Double)? { (.english, 1) }
}

/// Enough words that notes take more than one block.
private struct LongMeetingEngine: Transcriber {
    let id = "meeting-long", displayName = "Render only"
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> Transcription {
        let sentence = "Shall we start with the release and then look at the open bugs before lunch?"
        let said = Array(repeating: sentence, count: 800).joined(separator: " ").split(separator: " ").map(String.init)
        // Timed within the two speakers' spans, so the render carries their labels.
        let each = 3 / Double(said.count)
        return Transcription(
            text: said.joined(separator: " "),
            words: said.enumerated().map {
                WordTiming(word: $0.element, start: Double($0.offset) * each, end: Double($0.offset + 1) * each, confidence: 1)
            }, processingSeconds: 0, engineID: id)
    }
}

/// A meeting's recording as the app would have it, the size its length makes it and with nothing in it: the file takes no
/// room on disk and nothing reads it.
private func meetingRecording(seconds: Int, in archive: AudioArchive) throws -> URL {
    let url = try archive.write(samples: [0.1], id: "Meeting 2026-12-29 at 11.05.23").url
    let handle = try FileHandle(forWritingTo: url)
    try handle.truncate(atOffset: UInt64(seconds * AudioArchive.sampleRate * 2))
    try handle.close()
    return url
}

/// A picture of a menu's items. The system draws the real menu, and nothing can draw that offscreen.
private struct MenuPicture: View {
    let rows: [(title: String, enabled: Bool, separator: Bool)]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(rows.indices, id: \.self) { index in
                if rows[index].separator {
                    Divider().padding(.horizontal, 10).padding(.vertical, 5)
                } else {
                    Text(rows[index].title).font(.system(size: 13))
                        .foregroundStyle(Color(nsColor: rows[index].enabled ? .labelColor : .disabledControlTextColor))
                        .padding(.horizontal, 14).frame(height: 22)
                }
            }
        }
        .padding(.vertical, 6).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

@MainActor @Suite(.serialized) struct MeetingRenderTests {
    private func save<Content: View>(_ content: Content, name: String, size: NSSize) throws {
        for dark in [false, true] {
            let bitmap = try SettingsRender.render(content, dark: dark, size: size)
            try SettingsRender.save(bitmap, name: "\(name)-\(dark ? "dark" : "light")")
        }
    }

    private func saveAlert(_ make: () -> NSAlert, name: String) throws {
        // The test process has no bundle, so it is given the icon the app's alerts show.
        let packaged = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("packaging/AppIcon.icns")
        let icon = try #require(NSImage(contentsOf: packaged))
        for dark in [false, true] {
            let alert = make()
            alert.icon = icon
            alert.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            alert.layout()
            let view = try #require(alert.window.contentView)
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            // The content view draws no background of its own, so the window's goes under it.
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
    }

    @Test func consentRenders() throws {
        try saveAlert({ MeetingConsent.alert() }, name: "meeting-consent")
        try saveAlert({ MeetingConsent.alert(historyPaused: true) }, name: "meeting-consent-history-paused")
    }

    @Test func deleteQuestionRenders() throws {
        try saveAlert(FileTranscriptionPanels.deleteMeetingAlert, name: "meeting-delete-question")
    }

    @Test func menuWithMeetingsRenders() throws {
        let recordings = try ["2026-12-29 at 11.05.23", "2026-12-28 at 16.30.00", "2026-12-21 at 09.00.12"].map {
            let start = try #require(MeetingRecorder.start(ofID: "Meeting \($0)"))
            return MeetingController.Recording(url: URL(fileURLWithPath: "/not-opened/Meeting \($0).wav"), startedAt: start.date)
        }
        let section = MeetingMenuSection(
            phase: { .idle }, hasRecordings: { true }, start: {}, stop: {}, show: {}, meetings: { recordings })
        section.refresh()
        let submenu = try #require(section.items[1].submenu)
        #expect(submenu.items.count == 5 && section.items[1].title == "Meetings")
        let rows = submenu.items.map { (title: $0.title, enabled: true, separator: $0.isSeparatorItem) }
        let height = rows.reduce(12) { $0 + ($1.separator ? 11 : 22) }
        try save(MenuPicture(rows: rows), name: "meeting-menu-submenu", size: NSSize(width: 260, height: CGFloat(height)))
    }

    @Test func reopenedRenders() async throws {
        let support = TestScratch.folder("meeting-render-reopened")
        let archive = MeetingRecorder.archive(supportDirectory: support)
        let name = "Meeting 2026-12-29 at 11.05.23"
        let url = try meetingRecording(seconds: RealisticMeeting.seconds, in: archive)
        let store = MeetingTextStore(recordings: archive)
        let turns = RealisticMeeting.speakerTurns
        let notes = try #require(MeetingNotesPrompt.parse(RealisticMeeting.notes))
        store.save(
            MeetingText(
                transcript: RealisticMeeting.turns.map(\.said).joined(separator: " "), words: turns.flatMap(\.words),
                speakerTurns: turns, speakerNotice: nil, speakerStepFailed: false, duration: Double(RealisticMeeting.seconds), notes: notes),
            id: name)
        let queue = FileTranscriptionQueue(
            makeJob: { throw CocoaError(.featureUnsupported) }, defaults: TestDefaults.make("meeting-render"),
            notesModel: RenderNotesModel(), meetingStore: { store }, copy: { _ in })
        await queue.openMeeting(url)
        #expect(queue.shown?.model.notes != nil && !queue.isBusy)
        try saveNotes(queue, name: "reopened")

        queue.add([URL(fileURLWithPath: "/not-opened/interview.txt")])
        try saveNotes(queue, name: "reopened-listed")
    }

    @Test func indicatorRenders() throws {
        let cases: [(String, MeetingIndicator.Reading)] = [
            ("normal", .init(elapsed: 754)),
            ("near-limit", .init(elapsed: 6_612, isNearingLimit: true)),
            ("no-sound", .init(elapsed: 42, isComputerSilent: true)),
        ]
        for (name, reading) in cases {
            let view = MeetingIndicatorView(reading: reading, stop: {})
            let size = NSHostingView(rootView: view).fittingSize
            #expect(size.width == MeetingIndicatorView.width && size.height > 30)
            try save(view, name: "meeting-indicator-\(name)", size: size)
        }
    }

    @Test func menuWhileRecordingRenders() throws {
        let daily = DailyMenu()
        daily.add(section: FileTranscriptionMenuSection {})
        daily.add(
            section: MeetingMenuSection(phase: { .recording }, hasRecordings: { true }, start: {}, stop: {}, show: {}), startsGroup: false)
        daily.add(section: ScratchpadMenuSection {}, startsGroup: false)
        daily.refresh()
        let rows = daily.menu.items.map { (title: $0.title, enabled: $0.isEnabled, separator: $0.isSeparatorItem) }
        #expect(rows.map(\.title).starts(with: ["Transcribe File\u{2026}", "Stop Meeting Recording", "Meetings", "Scratchpad"]))
        let height = rows.reduce(12) { $0 + ($1.separator ? 11 : 22) }
        try save(MenuPicture(rows: rows), name: "meeting-menu-recording", size: NSSize(width: 260, height: CGFloat(height)))
    }

    @Test func stoppedByItselfRenders() async throws {
        let queue = FileTranscriptionQueue(
            makeJob: { AudioFileTranscription(decoder: MeetingDecoder(), engine: MeetingEngine()) },
            makeSpeakerDiarizer: { MeetingSpeakers() }, defaults: TestDefaults.make("meeting-render"), copy: { _ in })
        let note = MeetingController.message(
            reason: .timeLimit, outcome: .saved(URL(fileURLWithPath: "/not-opened/meeting.wav")), lostSeconds: 3)
        let started = try #require(Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 11, minute: 5, second: 23)))
        let name = MeetingRecorder.defaultID(for: started)
        #expect(name == "Meeting 2026-12-29 at 11.05.23")
        queue.add([URL(fileURLWithPath: "/not-opened/\(name).wav")], identifyingSpeakers: true, note: note)
        for _ in 0..<3_000 where queue.isBusy { try await Task.sleep(for: .milliseconds(1)) }
        #expect(queue.shown?.model.text.hasPrefix("Speaker 1:") == true)
        let view = FileTranscriptionView(queue: queue, choose: {}, save: {}, saveAll: {}, clearFinished: {})
        try save(view, name: "meeting-stopped-by-itself", size: FileTranscriptionView.size)
    }

    private func notesQueue(
        _ model: RenderNotesModel, engine: any Transcriber = MeetingEngine(), speakers: any SpeakerDiarizing = MeetingSpeakers(),
        seconds: Int = 7_140
    ) async throws -> FileTranscriptionQueue {
        let archive = MeetingRecorder.archive(supportDirectory: TestScratch.folder("meeting-render-notes"))
        let store = MeetingTextStore(recordings: archive)
        let queue = FileTranscriptionQueue(
            makeJob: { AudioFileTranscription(decoder: MeetingDecoder(seconds: Double(seconds)), engine: engine) },
            makeSpeakerDiarizer: { speakers }, defaults: TestDefaults.make("meeting-render"), notesModel: model,
            languageDetector: RenderEnglish(), meetingStore: { store }, copy: { _ in })
        queue.add([try meetingRecording(seconds: seconds, in: archive)], identifyingSpeakers: true)
        for _ in 0..<3_000 where queue.isBusy { try await Task.sleep(for: .milliseconds(1)) }
        #expect(queue.shown?.model.hasResult == true)
        return queue
    }

    private func saveNotes(_ queue: FileTranscriptionQueue, name: String) throws {
        let view = FileTranscriptionView(queue: queue, choose: {}, save: {}, saveAll: {}, clearFinished: {})
        try save(view, name: "notes-\(name)", size: FileTranscriptionView.size)
        try save(view, name: "notes-\(name)-minimum", size: FileTranscriptionView.minimumSize)
    }

    private func finishNotes(_ queue: FileTranscriptionQueue) async throws {
        let item = try #require(queue.items.first)
        queue.makeNotes(item.id)
        for _ in 0..<3_000 where item.model.isMakingNotes { try await Task.sleep(for: .milliseconds(1)) }
        #expect(!item.model.isMakingNotes)
    }

    @Test func notesRender() async throws {
        let model = RenderNotesModel()
        model.reply = { _ in RealisticMeeting.notes }
        let queue = try await notesQueue(model, engine: RealisticEngine(), speakers: RealisticSpeakers(), seconds: RealisticMeeting.seconds)
        #expect(queue.shown?.model.speakerTurns.count == RealisticMeeting.turns.count)
        try saveNotes(queue, name: "before")
        let transcriptOnly = try documentHeight(queue)
        try await finishNotes(queue)
        #expect(queue.shown?.model.notes?.actionItems.count == 4)
        try saveNotes(queue, name: "done")
        // Far enough down to show the end of the notes over the start of the transcript.
        try saveScrolled(queue, name: "done-scrolled", by: try documentHeight(queue) - transcriptOnly - 150)

        model.reply = { _ in "SUMMARY\nThey checked that the build is green. Nothing else came up.\nACTION ITEMS\nNONE" }
        try await finishNotes(queue)
        #expect(queue.shown?.model.notes?.actionItems == [])
        try saveNotes(queue, name: "done-no-actions")

        model.reply = { _ in "no notes here" }
        try await finishNotes(queue)
        #expect(queue.shown?.model.notesMessage != nil && queue.shown?.model.notes != nil)
        try saveNotes(queue, name: "failed")

        // The most buttons the row under the card ever holds, with the longest label.
        queue.add([URL(fileURLWithPath: "/not-opened/interview.wav")])
        for _ in 0..<3_000 where queue.isBusy { try await Task.sleep(for: .milliseconds(1)) }
        queue.select(queue.items[0].id)
        #expect(queue.readyItems.count == 2 && queue.shown?.isMeeting == true)
        model.notesModelStatus = .missing(failure: nil)
        try saveNotes(queue, name: "done-crowded")
        #expect(model.downloads == 0)
    }

    private func scrollView(_ queue: FileTranscriptionQueue, dark: Bool) throws -> (NSView, NSScrollView, NSWindow) {
        let view = FileTranscriptionView(queue: queue, choose: {}, save: {}, saveAll: {}, clearFinished: {})
        let (host, window) = SettingsRender.host(view, dark: dark, size: FileTranscriptionView.size)
        func find(_ view: NSView) -> NSScrollView? { (view as? NSScrollView) ?? view.subviews.lazy.compactMap(find).first }
        return (host, try #require(find(host)), window)
    }

    private func documentHeight(_ queue: FileTranscriptionQueue) throws -> CGFloat {
        let (_, scroll, window) = try scrollView(queue, dark: false)
        return try withExtendedLifetime(window) { try #require(scroll.documentView).frame.height }
    }

    private func saveScrolled(_ queue: FileTranscriptionQueue, name: String, by offset: CGFloat) throws {
        for dark in [false, true] {
            let (host, scroll, window) = try scrollView(queue, dark: dark)
            let end = max(0, (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: min(max(offset, 0), end)))
            scroll.reflectScrolledClipView(scroll.contentView)
            host.layoutSubtreeIfNeeded()
            #expect(scroll.contentView.bounds.origin.y > 0 && !window.isVisible)
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try SettingsRender.save(bitmap, name: "notes-\(name)-\(dark ? "dark" : "light")")
        }
    }

    @Test func notesInProgressRender() async throws {
        let model = RenderNotesModel()
        model.reply = { number in
            if number > 1 { try await Task.sleep(for: .seconds(60)) }
            return "SUMMARY\nThe release.\nACTION ITEMS\nNONE"
        }
        let queue = try await notesQueue(model, engine: LongMeetingEngine())
        let item = try #require(queue.items.first)
        queue.makeNotes(item.id)
        for _ in 0..<3_000 where item.model.notesProgress?.done != 1 { try await Task.sleep(for: .milliseconds(1)) }
        #expect(item.model.notesProgress?.done == 1)
        try saveNotes(queue, name: "making")
        item.model.cancelNotes()
    }

    @Test func notesWithoutTheModelRender() async throws {
        let model = RenderNotesModel()
        model.notesModelStatus = .missing(failure: nil)
        let queue = try await notesQueue(model)
        try saveNotes(queue, name: "model-missing")
        model.notesModelStatus = .downloading(fraction: 0.4)
        try saveNotes(queue, name: "model-downloading")
        #expect(model.downloads == 0 && model.calls == 0)
    }
}
