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
    /// Holds the run here until released. It doesn't hear a cancel, as an engine mid-step doesn't.
    var gate: DownloadGate?
    var fails = false
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> Transcription {
        await gate?.wait()
        if fails { throw AudioFileError.invalidAudio }
        return Transcription(
            text: "Low. High.",
            words: [WordTiming(word: "Low.", start: 0.2, end: 0.8, confidence: 1), WordTiming(word: "High.", start: 1.2, end: 1.8, confidence: 1)],
            processingSeconds: 0, engineID: id)
    }
}

private struct KeepSpeakers: SpeakerDiarizing {
    var fails = false
    func prepare(report: @escaping @Sendable (EnginePreparation) async -> Void) async throws { await report(.cached) }
    func spans(in samples: [Float]) async throws -> [SpeakerSpan] {
        if fails { throw CocoaError(.featureUnsupported) }
        return [SpeakerSpan(speaker: "a", start: 0, end: 1), SpeakerSpan(speaker: "b", start: 1, end: 2)]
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
    var gate: DownloadGate?
    var engineFails = false
    var speakersFail = false
    /// False stands for a queue that can't reach the store yet, the one way left to run a meeting's file as a plain one.
    var storeIsThere = true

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
                return AudioFileTranscription(decoder: KeepDecoder(), engine: KeepEngine(gate: gate, fails: engineFails))
            },
            makeSpeakerDiarizer: { [unowned self] in KeepSpeakers(fails: speakersFail) }, defaults: defaults, notesModel: notes, languageDetector: EnglishNotes(),
            meetingStore: { [unowned self] in storeIsThere ? store : nil }, copy: { _ in })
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

    /// Makes the recording on disk differ from what the last run started on.
    func changeRecording() throws {
        let file = try FileHandle(forWritingTo: recording)
        try file.seekToEnd()
        try file.write(contentsOf: Data([0, 0]))
        try file.close()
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

/// What Save in the "Name speakers" sheet does, then waits out the write.
@MainActor private func name(
    _ names: [Int: String], _ queue: FileTranscriptionQueue, _ store: MeetingTextStore, in meetings: Meetings
) async throws {
    let item = try #require(queue.shown)
    let naming = try #require(queue.speakerNaming(item.id))
    naming.names.merge(names) { $1 }
    #expect(queue.apply(naming))
    await meetings.settle(store)
}

@MainActor private func exports(_ model: FileTranscriptionModel) throws -> [String] {
    try TranscriptFormat.allCases.map { try model.export(as: $0) }
}

/// The replace questions a queue asked, and where each answer goes.
@MainActor private final class Asked {
    var hasNotes: [Bool] = []
    var hasNames: [Bool] = []
    var answers: [@MainActor (Bool) -> Void] = []

    init(_ queue: FileTranscriptionQueue) {
        queue.askToReplace = { [unowned self] _, notes, names, answer in
            hasNotes.append(notes)
            hasNames.append(names)
            answers.append(answer)
        }
    }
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

    @Test func openingASavedMeetingStopsAPlainRunOfItAndShowsWhatWasSaved() async throws {
        let meetings = Meetings()
        try meetings.record()
        let notes = MeetingNotes(summary: "Both.", actionItems: ["Speaker 2 sends it."])
        let (queue, store) = meetings.app()
        #expect(await save(text("Kept.", notes: notes), id: Meetings.name, in: store))
        let bytes = try Data(contentsOf: meetings.textFile)
        let gate = DownloadGate()
        meetings.gate = gate
        meetings.storeIsThere = false
        queue.setIdentifySpeakers(true)
        queue.add([meetings.recording])
        let model = try #require(queue.items.first?.model)
        #expect(model.isBusy && queue.items.first?.isMeeting == false)

        meetings.storeIsThere = true
        await queue.openMeeting(meetings.recording)
        // Shown at once, while the run it cancelled still holds the engine.
        #expect(model.text == "Kept." && model.notes == notes && model.state == .cancelling && queue.isBusy)
        #expect(queue.items.count == 1 && queue.shown?.isMeeting == true)

        await gate.release()
        await pollUntil { model.state == .finished }
        await meetings.settle(store)
        #expect(model.text == "Kept." && model.notes == notes && !model.isUnsaved && !queue.isBusy && meetings.runs == 1)
        #expect(try Data(contentsOf: meetings.textFile) == bytes)
    }

    @Test func aRunThatBeganAsAPlainFileIsNeverSavedOverAMeetingsText() async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, store) = meetings.app()
        #expect(await save(text("Kept."), id: Meetings.name, in: store))
        let bytes = try Data(contentsOf: meetings.textFile)
        let gate = DownloadGate()
        meetings.gate = gate
        meetings.storeIsThere = false
        queue.setIdentifySpeakers(true)
        queue.add([meetings.recording])
        meetings.storeIsThere = true
        // Listed as a meeting mid-run, without anything being opened.
        queue.add([meetings.recording], identifyingSpeakers: true)
        await gate.release()
        let model = try #require(queue.items.first?.model)
        await pollUntil { model.state == .finished }
        await meetings.settle(store)
        #expect(model.plainText == "Low. High." && model.isUnsaved)
        try await meetings.makeNotes(queue, store)
        #expect(model.notes != nil && model.isUnsaved)
        #expect(try Data(contentsOf: meetings.textFile) == bytes)
    }

    @Test func aRecordingFromTheMeetingsFolderChosenOrDroppedOpensAsAMeeting() async throws {
        let meetings = Meetings()
        try meetings.record()
        let older = "Meeting 2026-10-01 at 09.00.00"
        try meetings.record(older)
        let elsewhere = meetings.support.appendingPathComponent("interview.wav")
        try FileManager.default.copyItem(at: meetings.recording, to: elsewhere)
        let (queue, store) = meetings.app()
        #expect(await save(text("Kept."), id: Meetings.name, in: store))

        #expect(queue.add([meetings.recording]))
        await pollUntil { queue.items.count == 1 }
        let saved = try #require(queue.items.first)
        #expect(saved.isMeeting && saved.model.text == "Kept." && queue.canDeleteMeeting(saved) && meetings.runs == 0)

        queue.add([meetings.archive.url(for: older), elsewhere])
        await pollUntil { queue.items.count == 3 && queue.items.allSatisfy { $0.model.state == .finished } }
        await meetings.settle(store)
        let transcribed = try #require(queue.items.first { $0.model.filename == "\(older).wav" })
        #expect(transcribed.isMeeting && queue.canDeleteMeeting(transcribed) && transcribed.model.text.hasPrefix("Speaker 1:"))
        #expect(await store.load(id: older)?.transcript == "Low. High.")
        let other = try #require(queue.items.first { $0.model.filename == "interview.wav" })
        #expect(!other.isMeeting && !queue.canDeleteMeeting(other) && other.model.text == "Low. High.")

        // Chosen again, it is neither listed twice nor run again.
        queue.add([meetings.recording])
        await meetings.settle(store)
        #expect(queue.items.count == 3 && meetings.runs == 2)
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
        let elsewhere = meetings.support.appendingPathComponent("interview.wav")
        try FileManager.default.copyItem(at: meetings.recording, to: elsewhere)
        let (queue, _) = meetings.app()
        queue.add([elsewhere])
        let item = try #require(queue.items.first)
        #expect(!queue.canDeleteMeeting(item))
        FileTranscriptionPanels.deleteMeeting(queue: queue) { _ in Issue.record("A plain file asked to delete") }
        await queue.deleteMeeting(item.id)
        #expect(FileManager.default.fileExists(atPath: elsewhere.path) && queue.items.count == 1)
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
    func clearFinishedKeepsAMeetingMakingNotes(startAfterQuestion: Bool) async throws {
        let meetings = Meetings()
        try meetings.record()
        let (original, originalStore) = meetings.app()
        _ = try await meetings.open(original, originalStore)

        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        let meeting = try #require(queue.shown?.id)
        try #require(!model.isUnsaved && meetings.runs == 1)
        queue.add([URL(fileURLWithPath: "/not-opened/other.wav")])
        await pollUntil { queue.items.last?.model.isUnsaved == true && !queue.isBusy }

        let reply = DownloadGate()
        meetings.notes.reply = { _ in
            await reply.wait()
            return FakeNotesModel.notes("Done.")
        }
        if !startAfterQuestion { queue.makeNotes(meeting) }
        var confirm: (@MainActor (Bool) -> Void)?
        #expect(queue.canClearFinished)
        FileTranscriptionPanels.clearFinished(queue: queue) { count, answer in
            #expect(count == 1)
            confirm = answer
        }
        if startAfterQuestion { queue.makeNotes(meeting) }
        #expect(model.isMakingNotes)
        confirm?(true)
        #expect(queue.items.map(\.id) == [meeting] && model.isMakingNotes && !queue.canClearFinished)

        await reply.release()
        await pollUntil { !model.isMakingNotes }
        await meetings.settle(store)
        #expect(model.notes?.summary == "Done." && queue.canClearFinished)
        #expect(await store.load(id: Meetings.name)?.notes?.summary == "Done.")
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

        let snapshot = meeting.archiveSnapshot()
        let newest = snapshot.recent

        #expect(snapshot.hasRecordings)
        #expect(newest.map { $0.url.deletingPathExtension().lastPathComponent } == Array(names.reversed().prefix(10)))
        #expect(newest.map(\.startedAt) == newest.map(\.startedAt).sorted(by: >))

        var opened: [URL] = []
        meeting.openRecording = { opened.append($0) }
        let section = MeetingMenuSection(meeting: meeting)
        section.refresh()
        let submenu = try #require(section.items[1].submenu)
        #expect(submenu.items.count == 12 && submenu.items[10].isSeparatorItem && submenu.items[11].title == "Show Meeting Recordings")
        let format = MeetingMenuSection.titleFormat()
        #expect(submenu.items.prefix(10).map(\.title) == newest.map { format.string(from: $0.startedAt) })
        submenu.performActionForItem(at: 0)
        #expect(opened == [newest[0].url])
    }

    @Test(arguments: ["Meeting 2026-12-29 at 11.05.23.partial.wav", "Renamed.wav"])
    func aRecordingWithoutARecentRowStillOpensTheArchive(_ name: String) throws {
        let meetings = Meetings()
        let directory = meetings.archive.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(name)
        try Data().write(to: file)
        let screen = ScreenInterruptionObserver(state: FakeScreenState())
        let recorder = MeetingRecorder(source: FakeMeetingSource(), screen: screen, archive: meetings.archive)
        let meeting = MeetingController(recorder: recorder, screen: screen, archive: meetings.archive)
        var opened: [URL] = []
        meeting.openFolder = { opened.append($0) }

        let section = MeetingMenuSection(meeting: meeting)
        let item = section.items[1]
        let submenu = try #require(item.submenu)
        #expect(!item.isHidden)
        #expect(submenu.items.map(\.title) == ["Show Meeting Recordings"])
        submenu.performActionForItem(at: 0)
        #expect(opened == [directory])

        try FileManager.default.removeItem(at: file)
        section.refresh()
        #expect(item.isHidden)
    }

    @Test func aMenuTitleIsTheDateAndTimeAsTheUserWritesThem() throws {
        let zone = try #require(TimeZone(identifier: "America/New_York"))
        let date = try #require(MeetingRecorder.start(ofID: Meetings.name, timeZone: zone)?.date)
        let american = MeetingMenuSection.titleFormat(locale: Locale(identifier: "en_US"), timeZone: zone).string(from: date)
        let german = MeetingMenuSection.titleFormat(locale: Locale(identifier: "de_DE"), timeZone: zone).string(from: date)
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

    /// History was paused before or during the run. It is back on by the time the run ends.
    @Test(arguments: ["recording", "start", "during"])
    func aRunAffectedByHistoryPauseIsNotSavedButALaterOneIs(pausedAt: String) async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, store) = meetings.app()
        let gate = DownloadGate()
        meetings.gate = gate
        HistoryPauseSetting.set(pausedAt == "start", in: meetings.defaults)
        queue.add([meetings.recording], identifyingSpeakers: true, historyPaused: pausedAt == "recording")
        let model = try #require(queue.items.first?.model)
        if pausedAt == "during" {
            let settings = SettingsModel(defaults: meetings.defaults)
            settings.onHistoryPaused = queue.historyDidPause
            settings.setHistoryPaused(true)
            settings.setHistoryPaused(false)
        }
        HistoryPauseSetting.set(false, in: meetings.defaults)
        await gate.release()
        await pollUntil { model.state == .finished }
        await meetings.settle(store)
        #expect(model.plainText == "Low. High." && model.isUnsaved && !meetings.hasText)

        meetings.gate = nil
        try meetings.changeRecording()
        queue.add([meetings.recording])
        await pollUntil { meetings.runs == 2 && model.state == .finished }
        await meetings.settle(store)
        #expect(meetings.hasText && !model.isUnsaved)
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
        let (queue, store) = meetings.app()
        #expect(await save(text("Kept."), id: Meetings.name, in: store))
        await queue.openMeeting(meetings.recording)
        try setPermissions(0o500, meetings.textFile.deletingLastPathComponent())
        defer { try? setPermissions(0o700, meetings.textFile.deletingLastPathComponent()) }
        let history = try TranscriptStore(url: TestScratch.folder("meeting-keep-history").appendingPathComponent("mouthtype.sqlite"))
        let home = HomeLogModel(store: history, observing: false)
        home.meetingStore = store
        home.afterClear = { queue.clearMeetings() }

        #expect(await home.clearHistory() == false)
        #expect(home.clearError != nil && meetings.hasText && queue.items.count == 1)
    }

    @Test func clearHistoryTakesMeetingsOffTheListAndNothingBringsThemBack() async throws {
        let meetings = Meetings()
        try meetings.record()
        let running = "Meeting 2026-12-29 at 12.00.00"
        let opening = "Meeting 2026-12-29 at 13.00.00"
        try meetings.record(running)
        try meetings.record(opening)
        let plain = meetings.support.appendingPathComponent("interview.wav")
        try FileManager.default.copyItem(at: meetings.recording, to: plain)
        let (queue, store) = meetings.app()
        #expect(await save(text("Kept."), id: Meetings.name, in: store))
        #expect(await save(text("Opening."), id: opening, in: store))
        queue.add([plain])
        await pollUntil { queue.items.first?.model.state == .finished }

        // One with notes under way, one transcribing and one still being read from disk.
        await queue.openMeeting(meetings.recording)
        let noted = try #require(queue.shown)
        meetings.notes.reply = { _ in
            try await Task.sleep(for: .seconds(60))
            return ""
        }
        queue.makeNotes(noted.id)
        await pollUntil { meetings.notes.prompts.count == 1 }
        let gate = DownloadGate()
        meetings.gate = gate
        queue.add([meetings.archive.url(for: running)], identifyingSpeakers: true)
        let transcribing = try #require(queue.items.last?.model)
        #expect(transcribing.isBusy)
        store.queue.suspend()
        let open = Task { _ = await queue.openMeeting(meetings.archive.url(for: opening)) }
        for _ in 0..<50 { await Task.yield() }

        queue.clearMeetings()

        #expect(queue.items.map(\.model.filename) == ["interview.wav"])
        #expect(!noted.model.isMakingNotes && transcribing.state == .cancelling)
        store.queue.resume()
        await open.value
        await gate.release()
        await pollUntil { !queue.isBusy && meetings.notes.releases == meetings.notes.holds }
        await meetings.settle(store)
        #expect(queue.items.map(\.model.filename) == ["interview.wav"] && queue.shown?.model.text == "Low. High.")
        #expect(await store.load(id: running) == nil)
    }

    @Test func theAppTakesMeetingsOffTheListAfterAClear() async throws {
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
        #expect(delegate.fileTranscriptionQueue.items.count == 1)

        delegate.settingsWindow.model.home.afterClear()

        #expect(delegate.fileTranscriptionQueue.items.isEmpty)
        withExtendedLifetime(delegate) {}
    }

    @Test func clearHistoryLeavesWhatIsntOursInTheTextFolder() async throws {
        let meetings = Meetings()
        try meetings.record()
        try meetings.record("Standup")
        let store = meetings.store
        #expect(await save(text("Kept."), id: Meetings.name, in: store))
        #expect(await save(text("Renamed."), id: "Standup", in: store))
        let folder = meetings.textFile.deletingLastPathComponent()
        // A renamed recording deleted in Finder: nothing but what the file holds says whose it is.
        try meetings.record("Retro")
        #expect(await save(text("Orphaned."), id: "Retro", in: store))
        try FileManager.default.removeItem(at: meetings.archive.url(for: "Retro"))
        let words = try Data(contentsOf: folder.appendingPathComponent("Retro.json"))
        // Its recording was deleted in Finder.
        try Data("{}".utf8).write(to: folder.appendingPathComponent("Meeting 2026-10-01 at 09.00.00 2.json"))
        let others = ["budget.json", "Meeting 2026-10-01 at 09.00.00.txt", "Meeting notes.json", ".DS_Store"]
        for name in others { try Data("mine".utf8).write(to: folder.appendingPathComponent(name)) }
        // JSON that isn't a saved text, and a saved text that isn't a JSON file.
        try Data(#"{"version":1,"transcript":"Mine."}"#.utf8).write(to: folder.appendingPathComponent("settings.json"))
        try words.write(to: folder.appendingPathComponent("Retro copy.txt"))
        let subfolder = folder.appendingPathComponent("Meeting 2026-10-02 at 09.00.00.json", isDirectory: true)
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: subfolder.appendingPathComponent("inside.json"))

        try store.removeAll()

        #expect(
            Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
                == Set(others + ["settings.json", "Retro copy.txt", subfolder.lastPathComponent]))
        #expect(FileManager.default.fileExists(atPath: subfolder.appendingPathComponent("inside.json").path))
        #expect(meetings.archive.listedFileNames() == [])
    }

    @Test func whyARecordingStoppedIsSavedAndShownAgain() async throws {
        let meetings = Meetings()
        try meetings.record()
        let note = "The recording stopped at the 1:59 limit."
        let (queue, store) = meetings.app()
        queue.add([meetings.recording], identifyingSpeakers: true, note: note)
        await pollUntil { queue.items.first?.model.state == .finished }
        await meetings.settle(store)
        #expect(await store.load(id: Meetings.name)?.note == note)

        let (again, second) = meetings.app()
        await again.openMeeting(meetings.recording)
        let reopened = try #require(again.shown)
        #expect(reopened.note == note)

        // A delete that fails says so on the row, and notes made then keep why the recording stopped.
        try setPermissions(0o500, meetings.archive.directory)
        await again.deleteMeeting(reopened.id)
        try setPermissions(0o700, meetings.archive.directory)
        #expect(again.shown?.note == FileTranscriptionQueue.deleteFailedNote)
        try await meetings.makeNotes(again, second)
        let kept = await second.load(id: Meetings.name)
        #expect(kept?.note == note && kept?.notes != nil)
    }

    @Test func theRecordingQuestionSaysSoWhenHistoryIsPaused() {
        let usual = MeetingConsent.alert(historyPaused: false)
        let paused = MeetingConsent.alert(historyPaused: true)
        #expect(usual.informativeText == MeetingConsent.warning + "\n\nThe recording and its transcript stay on this Mac until you delete them.")
        #expect(
            paused.informativeText == MeetingConsent.warning
                + "\n\nThe recording stays on this Mac until you delete it. History is paused, so its transcript won\u{2019}t be saved.")
        #expect(paused.messageText == usual.messageText && paused.buttons.map(\.title) == ["Cancel", "Record"])
        #expect(paused.buttons.map(\.keyEquivalent) == usual.buttons.map(\.keyEquivalent))
    }

    /// Byte for byte the shape the first version to keep meetings wrote, with and without what it left out.
    @Test(arguments: [false, true])
    func aFileWrittenByTheFirstVersionToKeepMeetingsStillOpens(isFull: Bool) async throws {
        let meetings = Meetings()
        try meetings.record()
        let words = #"{"word":"Low.","start":0.2,"end":0.8,"confidence":1},{"word":"High.","start":1.2,"end":1.8,"confidence":1}"#
        let turns =
            #"{"speaker":1,"words":[{"word":"Low.","start":0.2,"end":0.8,"confidence":1}]},"#
            + #"{"speaker":2,"words":[{"word":"High.","start":1.2,"end":1.8,"confidence":1}]}"#
        let json =
            isFull
            ? #"{"version":1,"transcript":"Low. High.","words":[\#(words)],"speakerTurns":[\#(turns)],"speakerStepFailed":false,"#
                + #""duration":3,"notes":{"summary":"Both.","actionItems":["Speaker 2 sends it."]}}"#
            : #"{"version":1,"transcript":"Low. High.","words":[],"speakerTurns":[],"speakerNotice":"No speakers.","speakerStepFailed":true}"#
        try FileManager.default.createDirectory(at: meetings.textFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: meetings.textFile)
        let (queue, _) = meetings.app()

        await queue.openMeeting(meetings.recording)

        let item = try #require(queue.shown)
        #expect(meetings.runs == 0 && item.note == nil && item.model.state == .finished && item.model.plainText == "Low. High.")
        #expect(item.model.text == (isFull ? "Speaker 1: Low.\n\nSpeaker 2: High." : "Low. High."))
        #expect(item.model.notes == (isFull ? MeetingNotes(summary: "Both.", actionItems: ["Speaker 2 sends it."]) : nil))
        #expect(item.model.speakerNotice == (isFull ? nil : "No speakers.") && item.model.duration == (isFull ? 3 : nil))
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

    @Test func namesAreSavedAsTheyAreSetChangedAndCleared() async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        func saved() async -> [String?]? { await meetings.store.load(id: Meetings.name)?.speakerTurns.map(\.name) }

        try await name([1: "Ana", 2: "Bo"], queue, store, in: meetings)
        #expect(await saved() == ["Ana", "Bo"])
        #expect(!model.isUnsaved && queue.quitLosses == FileTranscriptionQueue.QuitLosses())
        try await name([1: "Cy", 2: ""], queue, store, in: meetings)
        #expect(await saved() == ["Cy", nil])
        #expect(!model.isUnsaved)
    }

    @Test func aReopenedMeetingCarriesItsNamesIntoTheSheetTheExportsAndTheNotes() async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, store) = meetings.app()
        _ = try await meetings.open(queue, store)
        try await name([1: "Ana", 2: "Bo"], queue, store, in: meetings)

        let (again, second) = meetings.app()
        let model = try await meetings.open(again, second)
        #expect(meetings.runs == 1 && !model.isUnsaved && model.text == "Ana: Low.\n\nBo: High.")
        #expect(model.speakers.map(\.name) == ["Ana", "Bo"])
        for export in try exports(model) { #expect(export.contains("Ana") && export.contains("Bo") && !export.contains("Speaker ")) }

        meetings.notes.reply = { _ in FakeNotesModel.notes("Call.", items: ["Bo sends it."]) }
        try await meetings.makeNotes(again, second)
        #expect(meetings.notes.prompts.last?.user.contains("Ana: Low.\n\nBo: High.") == true)
        let notes = try #require(model.notes)
        #expect(notes.actionItems == ["Bo sends it."])

        // A rename leaves the notes as they are, until they are made again.
        try await name([1: "Cy"], again, second, in: meetings)
        #expect(model.notes == notes && !model.isUnsaved)
        #expect(await meetings.store.load(id: Meetings.name)?.notes == notes)
        try await meetings.makeNotes(again, second)
        #expect(meetings.notes.prompts.last?.user.contains("Cy: Low.") == true)

        let (third, thirdStore) = meetings.app()
        let reopened = try await meetings.open(third, thirdStore)
        #expect(try exports(reopened) == exports(model))
        #expect(try reopened.export(as: .text).contains("Bo sends it."))
    }

    @Test func aNameReadFromDiskIsCleanedAsATypedOneIs() async throws {
        let meetings = Meetings()
        try meetings.record()
        let json =
            #"{"version":1,"transcript":"Low.","words":[],"speakerStepFailed":false,"speakerTurns":["#
            + #"{"speaker":1,"name":"<i>Ana\n-->","words":[{"word":"Low.","start":0.2,"end":0.8,"confidence":1}]}]}"#
        try FileManager.default.createDirectory(at: meetings.textFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: meetings.textFile)
        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        let clean = try #require(SpeakerName.clean("<i>Ana\n-->"))
        #expect(!clean.contains("<") && model.speakerTurns.map(\.name) == [clean] && model.text == "\(clean): Low.")
    }

    @Test func aNameThatCantBeWrittenStaysUnsaved() async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        let bytes = try Data(contentsOf: meetings.textFile)
        let folder = meetings.textFile.deletingLastPathComponent()
        try setPermissions(0o500, folder)
        defer { try? setPermissions(0o700, folder) }
        try await name([1: "Ana"], queue, store, in: meetings)
        #expect(model.isUnsaved && queue.quitLosses.unsaved == 1)
        #expect(try Data(contentsOf: meetings.textFile) == bytes)
    }

    @Test func pausedHistoryWritesNoNames() async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        let bytes = try Data(contentsOf: meetings.textFile)
        HistoryPauseSetting.set(true, in: meetings.defaults)
        try await name([1: "Ana"], queue, store, in: meetings)
        #expect(model.isUnsaved && queue.quitLosses.unsaved == 1)
        #expect(try Data(contentsOf: meetings.textFile) == bytes)
    }

    @Test func aNameSavedAfterADeleteBringsNothingBack() async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        // Deleted on disk, with the row not gone yet.
        try store.delete(id: Meetings.name)
        try await name([1: "Ana"], queue, store, in: meetings)
        #expect(!meetings.hasText && !meetings.hasRecording && model.isUnsaved)
    }

    @Test func addingAListedMeetingAgainPicksItAndStartsNothing() async throws {
        let meetings = Meetings()
        meetings.speakersFail = true
        try meetings.record()
        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        try await meetings.makeNotes(queue, store)
        let notes = try #require(model.notes)
        let item = try #require(queue.shown)
        // The speaker step failed, so it could be run again, and its notes are saved.
        #expect(queue.canRunAgain(item) && !model.isUnsaved)
        queue.add([URL(fileURLWithPath: "/not-opened/other.txt")])

        for identifyingSpeakers in [false, true] {
            queue.select(queue.items[1].id)
            queue.add([meetings.recording], identifyingSpeakers: identifyingSpeakers)
            #expect(queue.shown?.id == item.id && !queue.isBusy && model.state == .finished)
        }
        await meetings.settle(store)
        #expect(meetings.runs == 1 && model.notes == notes)

        // One that changed on disk is transcribed again.
        try meetings.changeRecording()
        queue.add([meetings.recording])
        await pollUntil { model.state == .finished && meetings.runs == 2 }
    }

    @Test(arguments: ["run again", "add"])
    func aRunThatWouldReplaceSavedNotesAsksFirst(how: String) async throws {
        let meetings = Meetings()
        meetings.speakersFail = true
        try meetings.record()
        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        try await meetings.makeNotes(queue, store)
        let notes = try #require(model.notes)
        let id = try #require(queue.shown).id
        #expect(!model.isUnsaved)
        let asked = Asked(queue)
        func ask() throws {
            if how == "add" {
                try meetings.changeRecording()
                queue.add([meetings.recording])
            } else {
                queue.retry(id)
            }
        }

        try ask()
        try #require(asked.answers.count == 1)
        #expect(asked.hasNotes == [true] && model.state == .finished && meetings.runs == 1)
        asked.answers[0](false)
        #expect(model.state == .finished && model.notes == notes && meetings.runs == 1)

        try ask()
        try #require(asked.answers.count == 2)
        asked.answers[1](true)
        await pollUntil { model.state == .finished && meetings.runs == 2 }
        #expect(model.notes == nil)
    }

    @Test func notesCantBeMadeWhileAMeetingWaitsForAnotherRun() async throws {
        let meetings = Meetings()
        meetings.speakersFail = true
        try meetings.record()
        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        let item = try #require(queue.shown)
        #expect(queue.canMakeNotes(item))
        // Another file holds the engine, so the meeting's second run waits.
        let run = DownloadGate()
        meetings.gate = run
        queue.add([URL(fileURLWithPath: "/not-opened/other.wav")])
        queue.retry(item.id)

        #expect(model.state == .idle && model.hasResult && !queue.canMakeNotes(item))
        queue.makeNotes(item.id)
        #expect(!model.isMakingNotes && meetings.notes.holds == 0)

        await run.release()
        await pollUntil { model.state == .finished && !queue.isBusy }
        #expect(queue.canMakeNotes(item))
    }

    @Test func aRunAskedForWhileNotesAreMadeAsksFirstAndYesLetsThemGoOn() async throws {
        let meetings = Meetings()
        meetings.speakersFail = true
        try meetings.record()
        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        let id = try #require(queue.shown).id
        let reply = DownloadGate()
        meetings.notes.reply = { _ in
            await reply.wait()
            return FakeNotesModel.notes("Late.")
        }
        queue.makeNotes(id)
        await pollUntil { meetings.notes.prompts.count == 1 }
        let asked = Asked(queue)

        queue.retry(id)
        try #require(asked.answers.count == 1)
        #expect(asked.hasNotes == [true] && model.isMakingNotes && meetings.runs == 1)
        asked.answers[0](false)
        #expect(model.isMakingNotes && model.state == .finished && meetings.runs == 1)

        queue.retry(id)
        try #require(asked.answers.count == 2)
        let run = DownloadGate()
        meetings.gate = run
        asked.answers[1](true)
        #expect(model.isBusy && model.isMakingNotes && meetings.runs == 2)

        await reply.release()
        await pollUntil { !model.isMakingNotes }
        #expect(model.isBusy && model.notes?.summary == "Late.")
        queue.cancel()
        await run.release()
        await pollUntil { !model.isBusy }
        await meetings.settle(store)
        #expect(model.state == .cancelled && model.notes?.summary == "Late." && !model.isUnsaved)
        #expect(await store.load(id: Meetings.name)?.notes?.summary == "Late.")
    }

    @Test func notesThatFinishWhileTheMeetingWaitsAreSavedUntilTheNewTranscript() async throws {
        let meetings = Meetings()
        meetings.speakersFail = true
        try meetings.record()
        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        let id = try #require(queue.shown).id
        let reply = DownloadGate()
        meetings.notes.reply = { _ in
            await reply.wait()
            return FakeNotesModel.notes("Late.")
        }
        queue.makeNotes(id)
        await pollUntil { meetings.notes.prompts.count == 1 }
        // Another file holds the engine, so the meeting's second run waits.
        let run = DownloadGate()
        meetings.gate = run
        queue.add([URL(fileURLWithPath: "/not-opened/other.wav")])
        let asked = Asked(queue)
        queue.retry(id)
        try #require(asked.answers.count == 1)
        asked.answers[0](true)
        #expect(model.state == .idle && model.isMakingNotes)

        await reply.release()
        await pollUntil { !model.isMakingNotes }
        await meetings.settle(store)
        #expect(model.state == .idle && model.notes?.summary == "Late." && !model.isUnsaved)
        #expect(await store.load(id: Meetings.name)?.notes?.summary == "Late.")

        await run.release()
        await pollUntil { model.state == .finished && !queue.isBusy }
        await meetings.settle(store)
        #expect(model.notes == nil)
        #expect(await store.load(id: Meetings.name)?.notes == nil)
    }

    @Test func notesStillGoingWhenTheSecondRunSucceedsAreDropped() async throws {
        let meetings = Meetings()
        meetings.speakersFail = true
        try meetings.record()
        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        let id = try #require(queue.shown).id
        let reply = DownloadGate()
        meetings.notes.reply = { _ in
            await reply.wait()
            return FakeNotesModel.notes("Late.")
        }
        queue.makeNotes(id)
        await pollUntil { meetings.notes.prompts.count == 1 }
        let asked = Asked(queue)
        queue.retry(id)
        try #require(asked.answers.count == 1)
        asked.answers[0](true)
        await pollUntil { model.state == .finished && meetings.runs == 2 }
        #expect(!model.isMakingNotes && model.notesMessage == nil)

        await reply.release()
        await pollUntil { meetings.notes.releases == meetings.notes.holds }
        await meetings.settle(store)
        #expect(model.notes == nil)
        #expect(await store.load(id: Meetings.name)?.notes == nil)
    }

    @Test(arguments: ["start", "during", "end"])
    func notesMadeWhileHistoryIsPausedAreNotSaved(pausedAt: String) async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        let bytes = try Data(contentsOf: meetings.textFile)
        let reply = DownloadGate()
        meetings.notes.reply = { _ in
            await reply.wait()
            return FakeNotesModel.notes("Private.")
        }
        HistoryPauseSetting.set(pausedAt == "start", in: meetings.defaults)
        queue.makeNotes(try #require(queue.shown).id)
        await pollUntil { meetings.notes.prompts.count == 1 }
        if pausedAt == "during" {
            let settings = SettingsModel(defaults: meetings.defaults)
            settings.onHistoryPaused = queue.historyDidPause
            settings.setHistoryPaused(true)
            settings.setHistoryPaused(false)
        }
        HistoryPauseSetting.set(pausedAt == "end", in: meetings.defaults)
        await reply.release()
        await pollUntil { !model.isMakingNotes }
        await meetings.settle(store)

        #expect(model.notes?.summary == "Private." && model.isUnsaved)
        #expect(try Data(contentsOf: meetings.textFile) == bytes)
    }

    @Test func aSavedMeetingWhoseRecordingIsEditedIsTranscribedWhenAddedAgain() async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, store) = meetings.app()
        #expect(await save(text("Kept."), id: Meetings.name, in: store))
        let model = try await meetings.open(queue, store)
        queue.add([meetings.recording])
        #expect(meetings.runs == 0 && model.text == "Kept.")

        try meetings.changeRecording()
        queue.add([meetings.recording])
        await pollUntil { model.state == .finished && meetings.runs == 1 }
        #expect(model.plainText == "Low. High.")
    }

    @Test(arguments: [false, true])
    func droppingAnEditedRecordingAsksBeforeReplacingItsNames(draft: Bool) async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        let id = try #require(queue.shown).id
        if draft {
            let naming = try #require(queue.speakerNaming(id))
            naming.names[1] = "Ana"
            queue.openNaming = naming
        } else {
            try await name([1: "Ana"], queue, store, in: meetings)
        }
        #expect(!model.isUnsaved)
        let saved = try Data(contentsOf: meetings.textFile)
        let asked = Asked(queue)
        try meetings.changeRecording()

        queue.add([meetings.recording])
        #expect(asked.hasNotes == [false] && asked.hasNames == [true])
        let cancel = try #require(asked.answers.first)
        cancel(false)
        #expect(meetings.runs == 1 && model.state == .finished)
        #expect(try Data(contentsOf: meetings.textFile) == saved)
        #expect(draft ? queue.openNaming?.names[1] == "Ana" : model.text.contains("Ana"))

        queue.add([meetings.recording])
        queue.openNaming = nil
        #expect(asked.hasNames == [true, true])
        let replace = try #require(asked.answers.last)
        replace(true)
        await pollUntil { model.state == .finished && meetings.runs == 2 }
        await meetings.settle(store)
        #expect(!model.hasSpeakerNames && model.plainText == "Low. High.")
    }

    @Test func anOlderSaveThatFailedSaysNothingOnceANewerOneIsAskedFor() async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        let id = try #require(queue.shown).id
        let folder = meetings.textFile.deletingLastPathComponent()
        func rename(_ name: String) throws {
            let naming = try #require(queue.speakerNaming(id))
            naming.names[1] = name
            #expect(queue.apply(naming))
        }
        try setPermissions(0o500, folder)
        defer { try? setPermissions(0o700, folder) }
        // The first save fails, and the store is held there before it gets to the second.
        let failed = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0)
        store.queue.suspend()
        try rename("Ana")
        store.queue.async {
            failed.signal()
            goOn.wait()
        }
        try rename("Bo")
        store.queue.resume()
        // Latched, as the poll asks again once it holds.
        var hasFailed = false
        await pollUntil {
            hasFailed = hasFailed || failed.wait(timeout: .now()) == .success
            return hasFailed
        }
        try await Task.sleep(for: .milliseconds(100))

        #expect(queue.shown?.note == nil && model.isUnsaved)

        try setPermissions(0o700, folder)
        goOn.signal()
        await meetings.settle(store)
        #expect(queue.shown?.note == nil && !model.isUnsaved)
    }

    @Test(arguments: ["nothing", "close", "clear"])
    func aPickedMeetingBringsUpTheWindowUnlessItWasClosed(meanwhile: String) async throws {
        let meetings = Meetings()
        try meetings.record()
        let recorder = MeetingRecorder(
            source: FakeMeetingSource(), screen: ScreenInterruptionObserver(state: FakeScreenState()), archive: meetings.archive)
        let meeting = MeetingController(recorder: recorder, screen: ScreenInterruptionObserver(state: FakeScreenState()), archive: meetings.archive)
        #expect(await save(text("Kept."), id: Meetings.name, in: meeting.textStore))
        let delegate = AppDelegate.forTesting()
        delegate.micCapture = MicCapture(
            capture: AudioCapture(
                input: KeepInput(),
                resolveInput: { CaptureInputSelection(device: InputDevice(sampleRate: 48_000, channels: 1, id: 1), followsDefault: false) }))
        delegate.attach(meeting)
        var shown = 0
        delegate.showOpenedMeeting = { shown += 1 }
        let queue = delegate.fileTranscriptionQueue
        let window = FileTranscriptionWindow(queue: queue)
        meeting.textStore.queue.suspend()
        meeting.openRecording(meetings.recording)
        for _ in 0..<50 { await Task.yield() }

        if meanwhile == "close" { window.windowWillClose(Notification(name: .init("close"))) }
        if meanwhile == "clear" { queue.clearMeetings() }
        window.window?.delegate = nil
        meeting.textStore.queue.resume()
        await meetings.settle(meeting.textStore)

        #expect(shown == (meanwhile == "close" ? 0 : 1))
        #expect(queue.items.count == (meanwhile == "nothing" ? 1 : 0))
        withExtendedLifetime(delegate) {}
    }

    @Test func aQuestionStillCountsWhenTheNotesFinishUnderIt() async throws {
        let meetings = Meetings()
        meetings.speakersFail = true
        try meetings.record()
        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        let id = try #require(queue.shown).id
        let reply = DownloadGate()
        meetings.notes.reply = { _ in
            await reply.wait()
            return FakeNotesModel.notes("Late.")
        }
        queue.makeNotes(id)
        await pollUntil { meetings.notes.prompts.count == 1 }
        let asked = Asked(queue)
        queue.retry(id)
        try #require(asked.answers.count == 1)

        await reply.release()
        await pollUntil { !model.isMakingNotes }
        await meetings.settle(store)
        #expect(model.notes != nil && model.state == .finished && meetings.runs == 1)
        // Still the one question for this file.
        queue.retry(id)
        #expect(asked.answers.count == 1)

        asked.answers[0](true)
        await pollUntil { model.state == .finished && meetings.runs == 2 }
        #expect(meetings.runs == 2 && model.notes == nil)
    }

    @Test func theQuestionAboutNotesDoesntSayTheTranscriptIsUnsaved() {
        let one = FileTranscriptionPanels.replaceAlert(["talk.wav"], hasNotes: true)
        #expect(one.messageText == "Replace 1 transcript and its notes?")
        #expect(one.informativeText == "Running talk.wav again replaces the transcript, including any notes and speaker names.")
        let two = FileTranscriptionPanels.replaceAlert(["a.wav", "b.wav"], hasNotes: true)
        #expect(two.messageText == "Replace 2 transcripts and their notes?")
        #expect(two.informativeText == "Running a.wav, b.wav again replaces the transcripts, including any notes and speaker names.")
        #expect(one.buttons.map(\.title) == ["Cancel", "Run again"])
    }

    @Test func theQuestionAboutSpeakerNamesDoesntSayTheTranscriptIsUnsaved() {
        let alert = FileTranscriptionPanels.replaceAlert(["talk.wav"], hasNames: true)
        #expect(alert.messageText == "Replace 1 transcript and its speaker names?")
        #expect(alert.informativeText == "Running talk.wav again replaces the transcript and speaker names.")
        #expect(alert.buttons.map(\.title) == ["Cancel", "Run again"])
    }

    @Test func namesAndNotesMadeWhilePausedAreNeverSavedLater() async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        let bytes = try Data(contentsOf: meetings.textFile)

        HistoryPauseSetting.set(true, in: meetings.defaults)
        try await name([1: "Ana"], queue, store, in: meetings)
        HistoryPauseSetting.set(false, in: meetings.defaults)
        try await name([2: "Bo"], queue, store, in: meetings)
        try await meetings.makeNotes(queue, store)
        #expect(model.isUnsaved && queue.quitLosses.unsaved == 1)
        #expect(try Data(contentsOf: meetings.textFile) == bytes)

        // A new transcript is saved as usual.
        try meetings.changeRecording()
        queue.add([meetings.recording])
        await pollUntil { model.state == .finished && meetings.runs == 2 && !model.isUnsaved }
        await meetings.settle(store)
        #expect(await store.load(id: Meetings.name)?.speakerTurns.map(\.name) == [nil, nil])

        // And so is what is done to a saved one, until History is paused while notes are made.
        try await name([1: "Cy"], queue, store, in: meetings)
        HistoryPauseSetting.set(true, in: meetings.defaults)
        try await meetings.makeNotes(queue, store)
        HistoryPauseSetting.set(false, in: meetings.defaults)
        try await name([2: "Di"], queue, store, in: meetings)
        let saved = await store.load(id: Meetings.name)
        #expect(saved?.speakerTurns.map(\.name) == ["Cy", nil] && saved?.notes == nil && model.isUnsaved)
    }

    @Test func aSaveThatFailsSaysSoUntilOneWorks() async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        let folder = meetings.textFile.deletingLastPathComponent()
        #expect(queue.shown?.note == nil)
        try setPermissions(0o500, folder)
        defer { try? setPermissions(0o700, folder) }

        try await name([1: "Ana"], queue, store, in: meetings)
        #expect(queue.shown?.note == FileTranscriptionQueue.saveFailedNote && model.isUnsaved)
        #expect(
            FileTranscriptionQueue.saveFailedNote
                == "Mouthtype couldn\u{2019}t save the changes to this meeting. Use Copy or Save to keep them.")
        model.copy()
        #expect(queue.shown?.note == FileTranscriptionQueue.saveFailedNote)

        try setPermissions(0o700, folder)
        try await name([1: "Bo"], queue, store, in: meetings)
        #expect(queue.shown?.note == nil && !model.isUnsaved)
    }

    @Test(arguments: ["cancel", "fail"])
    func notesThatLandDuringARunThatEndsBadlyAreSaved(how: String) async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        let reply = DownloadGate()
        meetings.notes.reply = { _ in
            await reply.wait()
            return FakeNotesModel.notes("Late.")
        }
        queue.makeNotes(try #require(queue.shown).id)
        await pollUntil { meetings.notes.prompts.count == 1 }

        let run = DownloadGate()
        meetings.gate = run
        meetings.engineFails = how == "fail"
        try meetings.changeRecording()
        queue.add([meetings.recording])
        #expect(model.isBusy)
        await reply.release()
        await pollUntil { model.notes != nil }
        await meetings.settle(store)
        #expect(model.isBusy && model.isUnsaved)
        #expect(await store.load(id: Meetings.name)?.notes == nil)

        if how == "cancel" { queue.cancel() }
        await run.release()
        await pollUntil { !model.isBusy }
        await meetings.settle(store)
        #expect(model.state == (how == "fail" ? .failed : .cancelled))
        #expect(await store.load(id: Meetings.name)?.notes?.summary == "Late.")
        #expect(!model.isUnsaved)
    }

    @Test func notesThatFinishLeaveAnOpenNamingSheetAbleToSave() async throws {
        let meetings = Meetings()
        try meetings.record()
        let (queue, store) = meetings.app()
        let model = try await meetings.open(queue, store)
        let id = try #require(queue.shown).id
        let naming = try #require(queue.speakerNaming(id))
        naming.names[1] = "Ana"
        try await meetings.makeNotes(queue, store)
        #expect(model.notes != nil && queue.namingBlocker(naming) == nil)

        // A replace question asked since is still about the transcript once the names are on it.
        let asked = Asked(queue)
        try meetings.changeRecording()
        queue.add([meetings.recording])
        try #require(asked.answers.count == 1)
        #expect(queue.apply(naming))
        await meetings.settle(store)
        let saved = await store.load(id: Meetings.name)
        #expect(saved?.speakerTurns.map(\.name) == ["Ana", nil] && saved?.notes == model.notes)
        asked.answers[0](true)
        await pollUntil { model.state == .finished && meetings.runs == 2 }
    }

    @Test func closingTheWindowDropsMeetingsStillBeingLookedUp() async throws {
        let meetings = Meetings()
        try meetings.record()
        let opening = "Meeting 2026-12-29 at 12.00.00"
        let ended = "Meeting 2026-12-29 at 13.00.00"
        try meetings.record(opening)
        try meetings.record(ended)
        let (queue, store) = meetings.app()
        let window = FileTranscriptionWindow(queue: queue)
        store.queue.suspend()
        // One dropped on the window and one picked from the menu, neither read from disk yet.
        queue.add([meetings.recording])
        let open = Task { _ = await queue.openMeeting(meetings.archive.url(for: opening)) }
        for _ in 0..<50 { await Task.yield() }

        window.windowWillClose(Notification(name: .init("close")))
        window.window?.delegate = nil
        store.queue.resume()
        await open.value
        await meetings.settle(store)
        #expect(queue.items.isEmpty && meetings.runs == 0)

        // A recording that ends with the window closed is still listed and transcribed.
        queue.add([meetings.archive.url(for: ended)], identifyingSpeakers: true, note: "Stopped.")
        await pollUntil { queue.items.first?.model.state == .finished }
        #expect(queue.items.map(\.model.filename) == ["\(ended).wav"] && meetings.runs == 1)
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
