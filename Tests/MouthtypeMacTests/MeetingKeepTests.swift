import Foundation
@testable import MouthtypeCore
import MouthtypeTestSupport
import Testing

@testable import MouthtypeMac

private struct KeepDecoder: AudioFileDecoding {
    func decode(_ url: URL, limits: AudioFileLimits) async throws -> DecodedAudioFile {
        DecodedAudioFile(samples: [0.1], durationSeconds: 3)
    }
}

private struct KeepEngine: Transcriber {
    let id = "keep", displayName = "Keep"
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(
            text: "Low. High.",
            words: [WordTiming(word: "Low.", start: 0.2, end: 0.8, confidence: 1), WordTiming(word: "High.", start: 1.2, end: 1.8, confidence: 1)],
            processingSeconds: 0, engineID: id)
    }
}

private struct KeepSpeakers: SpeakerDiarizing {
    func prepare(report: @escaping @Sendable (EnginePreparation) async -> Void) async throws { await report(.cached) }
    func spans(in samples: [Float]) async throws -> [SpeakerSpan] {
        [SpeakerSpan(speaker: "a", start: 0, end: 1), SpeakerSpan(speaker: "b", start: 1, end: 2)]
    }
}

private final class KeepInput: CaptureInputDriving {
    func prepare(device: InputDevice, followsDefault: Bool) throws {}
    func start(device: InputDevice, followsDefault: Bool, sink: InputSink) throws -> InputDevice { device }
    func stop() {}
    func releaseReady(wait: Bool) {}
    func readySettingChanged() {}
}

/// A meetings folder of its own, with nothing that reaches the real data folder or defaults.
@MainActor
private final class Meetings {
    static let name = "Meeting 2026-12-29 at 11.05.23"
    let support = TestScratch.folder("meeting-keep")
    let defaults = TestDefaults.make("meeting-keep")
    let notes = FakeNotesModel()
    /// How many runs the queues made here have started.
    var runs = 0

    var archive: AudioArchive { MeetingRecorder.archive(supportDirectory: support) }
    var store: MeetingTextStore { MeetingTextStore(recordings: archive) }
    var recording: URL { archive.url(for: Self.name) }
    var textFile: URL { support.appendingPathComponent("meetings/text/\(Self.name).json") }
    var hasRecording: Bool { FileManager.default.fileExists(atPath: recording.path) }
    var hasText: Bool { FileManager.default.fileExists(atPath: textFile.path) }

    @discardableResult
    func record(_ id: String = Meetings.name) throws -> URL {
        try archive.write(samples: [0.1], id: id).url
    }

    /// As one launch of the app has it: its own queue and store over the folder.
    func app(_ store: MeetingTextStore? = nil) -> (FileTranscriptionQueue, MeetingTextStore) {
        let store = store ?? self.store
        let queue = FileTranscriptionQueue(
            makeJob: { [unowned self] in
                runs += 1
                return AudioFileTranscription(decoder: KeepDecoder(), engine: KeepEngine())
            },
            makeSpeakerDiarizer: { KeepSpeakers() }, defaults: defaults, notesModel: notes, languageDetector: EnglishNotes(),
            meetingStore: { store }, copy: { _ in })
        return (queue, store)
    }

    /// Opens the recording and waits out whatever that runs and writes.
    func open(_ queue: FileTranscriptionQueue, _ store: MeetingTextStore) async throws -> FileTranscriptionModel {
        await queue.openMeeting(recording)
        await pollUntil { queue.shown?.model.state == .finished }
        await settle(store)
        return try #require(queue.shown?.model)
    }

    func makeNotes(_ queue: FileTranscriptionQueue, _ store: MeetingTextStore) async throws {
        let item = try #require(queue.shown)
        queue.makeNotes(item.id)
        await pollUntil { !item.model.isMakingNotes && self.notes.releases == self.notes.holds }
        await settle(store)
    }

    /// Lets the queued writes finish and their answers reach the main actor.
    func settle(_ store: MeetingTextStore) async {
        store.flush()
        for _ in 0..<50 { await Task.yield() }
    }
}

private func text(_ transcript: String, notes: MeetingNotes? = nil) -> MeetingText {
    MeetingText(
        transcript: transcript, words: [], speakerTurns: [], speakerNotice: nil, speakerStepFailed: false, duration: 1, notes: notes)
}

private func save(_ value: MeetingText, id: String, in store: MeetingTextStore) async -> Bool {
    await withCheckedContinuation { continuation in
        store.save(value, id: id) { continuation.resume(returning: $0) }
    }
}

private func setPermissions(_ permissions: Int, _ url: URL) throws {
    try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
}

@MainActor private func exports(_ model: FileTranscriptionModel) throws -> [String] {
    try TranscriptFormat.allCases.map { try model.export(as: $0) }
}

@MainActor @Suite struct MeetingKeepTests {
    @Test func aNewInstanceShowsWhatWasSavedAndTranscribesNothing() async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, store) = meetings.app()
        let first = try await meetings.open(queue, store)
        try await meetings.makeNotes(queue, store)
        #expect(meetings.runs == 1 && first.notes != nil && !first.isUnsaved && meetings.hasText)
        let saved = try exports(first)

        let (again, reopenedStore) = meetings.app()
        await again.openMeeting(meetings.recording)
        await meetings.settle(reopenedStore)
        let reopened = try #require(again.shown)
        #expect(meetings.runs == 1 && !again.isBusy && reopened.isMeeting && again.items.count == 1)
        #expect(reopened.model.state == .finished && !reopened.model.isUnsaved && !again.canRunAgain(reopened))
        #expect(reopened.model.text == "Speaker 1: Low.\n\nSpeaker 2: High." && reopened.model.plainText == "Low. High.")
        #expect(reopened.model.speakerTurns == first.speakerTurns && reopened.model.words == first.words)
        #expect(reopened.model.notes == first.notes && reopened.model.duration == 3)
        #expect(try exports(reopened.model) == saved)
        #expect(again.quitLosses == FileTranscriptionQueue.QuitLosses())
    }

    @Test func openingAListedMeetingOnlyPicksIt() async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, store) = meetings.app()
        _ = try await meetings.open(queue, store)
        queue.add([URL(fileURLWithPath: "/not-opened/other.txt")])
        queue.select(queue.items[1].id)
        await queue.openMeeting(meetings.recording)
        #expect(queue.shown?.model.filename == "\(Meetings.name).wav" && meetings.runs == 1 && queue.items.count == 2)
    }

    @Test func aFileListedBeforeItWasOpenedAsAMeetingTakesTheSavedTextAndLeavesItAlone() async throws {
        let meetings = Meetings()
        try meetings.record()
        let (first, store) = meetings.app()
        _ = try await meetings.open(first, store)
        try await meetings.makeNotes(first, store)
        let bytes = try Data(contentsOf: meetings.textFile)

        let (queue, other) = meetings.app()
        queue.add([meetings.recording])
        await pollUntil { queue.items.first?.model.state == .finished }
        await meetings.settle(other)
        #expect(try Data(contentsOf: meetings.textFile) == bytes)
        await queue.openMeeting(meetings.recording)
        #expect(queue.items.count == 1 && queue.shown?.isMeeting == true && queue.shown?.model.notes != nil)
        #expect(queue.shown?.model.speakerTurns.count == 2 && meetings.runs == 2)
    }

    @Test func deleteAsksThenRemovesTheAudioTheTextAndTheRow() async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, store) = meetings.app()
        _ = try await meetings.open(queue, store)

        FileTranscriptionPanels.deleteMeeting(queue: queue) { $0(false) }
        await meetings.settle(store)
        #expect(queue.items.count == 1 && meetings.hasRecording && meetings.hasText)

        FileTranscriptionPanels.deleteMeeting(queue: queue) { $0(true) }
        await pollUntil { queue.items.isEmpty }
        #expect(!meetings.hasRecording && !meetings.hasText)
    }

    @Test func aRecordingThatCantBeRemovedKeepsItsTextAndRowAndSaysSo() async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, store) = meetings.app()
        _ = try await meetings.open(queue, store)
        let item = try #require(queue.shown)
        try setPermissions(0o500, meetings.archive.directory)
        defer { try? setPermissions(0o700, meetings.archive.directory) }

        await queue.deleteMeeting(item.id)

        #expect(meetings.hasRecording && meetings.hasText && queue.items.count == 1)
        #expect(queue.shown?.note == FileTranscriptionQueue.deleteFailedNote)
    }

    @Test func onlyAMeetingCanBeDeleted() async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, _) = meetings.app()
        queue.add([meetings.recording])
        let item = try #require(queue.items.first)
        #expect(!queue.canDeleteMeeting(item))
        FileTranscriptionPanels.deleteMeeting(queue: queue) { _ in Issue.record("A plain file asked to delete") }
        await queue.deleteMeeting(item.id)
        #expect(meetings.hasRecording && queue.items.count == 1)
    }

    @Test func theDeleteQuestionCancelsByDefault() throws {
        let alert = FileTranscriptionPanels.deleteMeetingAlert()
        #expect(alert.messageText == "Delete this meeting?")
        #expect(alert.informativeText == "This removes the recording, transcript and notes from this Mac. You can\u{2019}t undo it.")
        #expect(alert.buttons.map(\.title) == ["Cancel", "Delete"])
        #expect(alert.buttons[0].keyEquivalent == "\r" && alert.buttons[1].keyEquivalent.isEmpty)
        #expect(alert.buttons[1].hasDestructiveAction)
    }

    @Test func removeAndClearFinishedLeaveTheDiskAlone() async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, store) = meetings.app()
        _ = try await meetings.open(queue, store)
        queue.remove(try #require(queue.shown).id)
        _ = try await meetings.open(queue, store)
        FileTranscriptionPanels.clearFinished(queue: queue) { _, _ in Issue.record("A saved meeting was asked about") }
        await meetings.settle(store)
        #expect(queue.items.isEmpty && meetings.hasRecording && meetings.hasText)
    }

    @Test(arguments: [false, true])
    func aDamagedOrNewerFileIsIgnoredAndNeverWrittenOver(isNewer: Bool) async throws {
        let meetings = Meetings()
        try meetings.record()
        var newer = text("From a later version.")
        newer.version = MeetingText.currentVersion + 1
        let bytes = isNewer ? try JSONEncoder().encode(newer) : Data("{\"version\":1,".utf8)
        try FileManager.default.createDirectory(at: meetings.textFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: meetings.textFile)
        let (queue, store) = meetings.app()
        #expect(await store.load(id: Meetings.name) == nil)

        let model = try await meetings.open(queue, store)
        try await meetings.makeNotes(queue, store)

        #expect(meetings.runs == 1 && model.plainText == "Low. High." && model.notes != nil)
        #expect(try Data(contentsOf: meetings.textFile) == bytes)
        #expect(model.isUnsaved && queue.quitLosses.unsaved == 1)
    }

    @Test func aMissingRecordingIsNeitherListedNorReadNorWrittenFor() async throws {
        let meetings = Meetings()
        try meetings.record()
        let store = meetings.store
        #expect(await save(text("Kept."), id: Meetings.name, in: store))
        try FileManager.default.removeItem(at: meetings.recording)
        #expect(await store.load(id: Meetings.name) == nil)
        #expect(await save(text("Later."), id: Meetings.name, in: store) == false)
        #expect(try String(decoding: Data(contentsOf: meetings.textFile), as: UTF8.self).contains("Kept."))
        #expect(await save(text("Never."), id: "Meeting 2026-12-29 at 12.00.00", in: store) == false)
    }

    @Test func anIdCantReachOutsideItsFolder() async throws {
        let meetings = Meetings()
        try meetings.record()
        let store = meetings.store
        let outside = meetings.support.appendingPathComponent("meetings/outside.wav")
        try Data([1]).write(to: outside)
        for id in ["../outside", "..", ".", "", "a/b", "/tmp/a", ".hidden", "a\0b"] {
            #expect(await save(text("x"), id: id, in: store) == false, "\(id)")
            #expect(await store.load(id: id) == nil, "\(id)")
            #expect(throws: CocoaError.self, "\(id)") { try store.delete(id: id) }
        }
        #expect(FileManager.default.fileExists(atPath: outside.path) && meetings.hasRecording)
        #expect(!FileManager.default.fileExists(atPath: meetings.support.appendingPathComponent("meetings/text").path))

        #expect(store.id(for: meetings.recording) == Meetings.name)
        #expect(store.id(for: outside) == nil)
        #expect(store.id(for: meetings.archive.directory.appendingPathComponent("../outside.wav")) == nil)
        #expect(store.id(for: meetings.archive.directory.appendingPathComponent("sub/a.wav")) == nil)
        #expect(store.id(for: meetings.archive.partialURL(for: "a")) == nil)
        #expect(store.id(for: URL(string: "https://example.com/a.wav")!) == nil)
    }

    @Test func twoHundredMeetingsListTheTenNewestFromTheirNames() throws {
        let meetings = Meetings()
        let directory = meetings.archive.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let start = try #require(MeetingRecorder.start(ofID: Meetings.name)?.date)
        var names = (0..<197).map { MeetingRecorder.defaultID(for: start.addingTimeInterval(Double($0) * 3_600)) }
        let last = MeetingRecorder.defaultID(for: start.addingTimeInterval(197 * 3_600))
        names += [last, "\(last) 2", "\(last) 10"]
        // Unreadable, so nothing here can be read to sort them.
        for name in names {
            #expect(FileManager.default.createFile(atPath: directory.appendingPathComponent("\(name).wav").path, contents: nil))
            try setPermissions(0, directory.appendingPathComponent("\(name).wav"))
        }
        for other in ["Renamed.wav", "Meeting 2027-01-01 at 09.00.00.partial.wav", "Meeting 2027-01-01 at 09.00.00.txt"] {
            #expect(FileManager.default.createFile(atPath: directory.appendingPathComponent(other).path, contents: nil))
        }
        let recorder = MeetingRecorder(
            source: FakeMeetingSource(), screen: ScreenInterruptionObserver(state: FakeScreenState()), archive: meetings.archive)
        let meeting = MeetingController(recorder: recorder, screen: ScreenInterruptionObserver(state: FakeScreenState()), archive: meetings.archive)

        let newest = meeting.newestRecordings()

        #expect(newest.map { $0.url.deletingPathExtension().lastPathComponent } == Array(names.reversed().prefix(10)))
        #expect(newest.map(\.startedAt) == newest.map(\.startedAt).sorted(by: >))

        var opened: [URL] = []
        meeting.openRecording = { opened.append($0) }
        let section = MeetingMenuSection(meeting: meeting)
        section.refresh()
        let submenu = try #require(section.items[1].submenu)
        #expect(submenu.items.count == 12 && submenu.items[10].isSeparatorItem && submenu.items[11].title == "Show Meeting Recordings")
        #expect(submenu.items.prefix(10).map(\.title) == newest.map { MeetingMenuSection.title(for: $0.startedAt) })
        submenu.performActionForItem(at: 0)
        #expect(opened == [newest[0].url])
    }

    @Test func aMenuTitleIsTheDateAndTimeAsTheUserWritesThem() throws {
        let zone = try #require(TimeZone(identifier: "America/New_York"))
        let date = try #require(MeetingRecorder.start(ofID: Meetings.name, timeZone: zone)?.date)
        let american = MeetingMenuSection.title(for: date, locale: Locale(identifier: "en_US"), timeZone: zone)
        let german = MeetingMenuSection.title(for: date, locale: Locale(identifier: "de_DE"), timeZone: zone)
        #expect(american.contains("Dec 29, 2026") && american.contains("11:05"))
        #expect(german.contains("29.12.2026") && german.contains("11:05"))
        #expect(MeetingRecorder.start(ofID: "Meeting 2026-12-29 at 11.05.23 2")?.number == 2)
        #expect(MeetingRecorder.start(ofID: "Meeting 2026-12-29 at 11.05.23 final") == nil)
        #expect(MeetingRecorder.start(ofID: "Standup") == nil)
    }

    @Test func pausedHistoryWritesNothingAndKeepsWhatIsThere() async throws {
        let meetings = Meetings()
        try meetings.record()
        HistoryPauseSetting.set(true, in: meetings.defaults)
        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        try await meetings.makeNotes(queue, store)
        #expect(!FileManager.default.fileExists(atPath: meetings.textFile.deletingLastPathComponent().path))
        #expect(meetings.hasRecording && model.isUnsaved && queue.quitLosses.unsaved == 1)

        // What was made while paused stays unwritten after the pause ends.
        HistoryPauseSetting.set(false, in: meetings.defaults)
        try await meetings.makeNotes(queue, store)
        #expect(!meetings.hasText && model.isUnsaved)

        // So it is transcribed again, and saved this time.
        let (again, second) = meetings.app()
        _ = try await meetings.open(again, second)
        #expect(meetings.runs == 2 && meetings.hasText)
        let bytes = try Data(contentsOf: meetings.textFile)

        HistoryPauseSetting.set(true, in: meetings.defaults)
        let (paused, third) = meetings.app()
        let reopened = try await meetings.open(paused, third)
        #expect(meetings.runs == 2 && reopened.plainText == "Low. High.")
        try await meetings.makeNotes(paused, third)
        #expect(reopened.notes != nil && reopened.isUnsaved)
        #expect(try Data(contentsOf: meetings.textFile) == bytes)
    }

    @Test func theTranscriptThenTheNotesLandInOrder() async throws {
        let meetings = Meetings()
        try meetings.record()
        let store = meetings.store
        let notes = MeetingNotes(summary: "Both.", actionItems: [])
        store.queue.suspend()
        store.save(text("First."), id: Meetings.name)
        store.save(text("First.", notes: notes), id: Meetings.name)
        store.queue.resume()
        #expect(await store.load(id: Meetings.name) == text("First.", notes: notes))
    }

    @Test func aSaveAfterADeleteWritesNothing() async throws {
        let meetings = Meetings()
        try meetings.record()
        let store = meetings.store
        #expect(await save(text("Kept."), id: Meetings.name, in: store))
        try store.delete(id: Meetings.name)
        #expect(await save(text("Late."), id: Meetings.name, in: store) == false)
        #expect(!meetings.hasText && !meetings.hasRecording)
    }

    @Test func clearHistoryRemovesTheTextWithASaveInFlightAndNoneComesBack() async throws {
        let meetings = Meetings()
        try meetings.record()
        let other = "Meeting 2026-12-29 at 12.00.00"
        try meetings.record(other)
        let store = meetings.store
        #expect(await save(text("Older."), id: other, in: store))
        let history = try TranscriptStore(url: TestScratch.folder("meeting-keep-history").appendingPathComponent("mouthtype.sqlite"))
        let home = HomeLogModel(store: history, observing: false)
        home.meetingStore = store
        // Still queued when the clear gets to the meetings.
        home.meetingRecovery = {
            store.queue.suspend()
            store.save(text("In flight."), id: Meetings.name)
            Task.detached {
                try? await Task.sleep(for: .milliseconds(100))
                store.queue.resume()
            }
        }

        #expect(await home.clearHistory())
        #expect(await save(text("Late."), id: Meetings.name, in: store) == false)

        let directory = meetings.textFile.deletingLastPathComponent()
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        #expect(meetings.archive.listedFileNames() == [])
    }

    @Test func textThatCantBeRemovedFailsTheClear() async throws {
        let meetings = Meetings()
        try meetings.record()
        let store = meetings.store
        #expect(await save(text("Kept."), id: Meetings.name, in: store))
        try setPermissions(0o500, meetings.textFile.deletingLastPathComponent())
        defer { try? setPermissions(0o700, meetings.textFile.deletingLastPathComponent()) }
        let history = try TranscriptStore(url: TestScratch.folder("meeting-keep-history").appendingPathComponent("mouthtype.sqlite"))
        let home = HomeLogModel(store: history, observing: false)
        home.meetingStore = store

        #expect(await home.clearHistory() == false)
        #expect(home.clearError != nil && meetings.hasText)
    }

    @Test func quitStopsWarningOnceTheTextIsOnDisk() async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, store) = meetings.app()
        store.queue.suspend()
        queue.add([meetings.recording], identifyingSpeakers: true)
        await pollUntil { queue.items.first?.model.state == .finished }
        // Finished but not yet written.
        #expect(queue.quitLosses.unsaved == 1)
        store.queue.resume()
        await pollUntil { queue.quitLosses.unsaved == 0 }
        #expect(meetings.hasText)
    }

    @Test func quitStillWarnsWhenTheSaveFailed() async throws {
        let meetings = Meetings()
        try meetings.record()
        // A file where the text folder should be.
        try Data().write(to: meetings.textFile.deletingLastPathComponent())
        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        #expect(model.isUnsaved && queue.quitLosses.unsaved == 1)
    }

    @Test func theAppWiresTheMeetingTextToTheWindow() async throws {
        let meetings = Meetings()
        try meetings.record()
        let recorder = MeetingRecorder(
            source: FakeMeetingSource(), screen: ScreenInterruptionObserver(state: FakeScreenState()), archive: meetings.archive)
        let meeting = MeetingController(recorder: recorder, screen: ScreenInterruptionObserver(state: FakeScreenState()), archive: meetings.archive)
        #expect(await save(text("Wired."), id: Meetings.name, in: meeting.textStore))
        let delegate = AppDelegate.forTesting()
        delegate.micCapture = MicCapture(
            capture: AudioCapture(
                input: KeepInput(),
                resolveInput: { CaptureInputSelection(device: InputDevice(sampleRate: 48_000, channels: 1, id: 1), followsDefault: false) }))
        delegate.attach(meeting)

        await delegate.fileTranscriptionQueue.openMeeting(meetings.recording)

        #expect(delegate.fileTranscriptionQueue.shown?.model.text == "Wired.")
        withExtendedLifetime(delegate) {}
    }
}
