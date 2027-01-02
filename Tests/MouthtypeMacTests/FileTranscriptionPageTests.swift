import AppKit
import SwiftUI
import Foundation
import MouthtypeTestSupport
import Testing
import UniformTypeIdentifiers
import MouthtypeCore
@testable import MouthtypeMac

private actor PageGate {
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    func wait() async { entered = true; await withCheckedContinuation { waiter = $0 } }
    func release() { waiter?.resume(); waiter = nil }
}
private struct PageDecoder: AudioFileDecoding {
    func decode(_ url: URL, limits: AudioFileLimits) async throws -> DecodedAudioFile {
        DecodedAudioFile(samples: [0.1], durationSeconds: 1)
    }
}
private struct PageEngine: Transcriber {
    let id = "page", displayName = "Page"
    let gate: PageGate
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> Transcription {
        await gate.wait()
        return Transcription(text: "Finished on another page.", processingSeconds: 0, engineID: id)
    }
}

@MainActor @Suite struct FileTranscriptionPageTests {
    /// The open panel, drop and the decoder the command line and MCP use all take one list.
    @Test(arguments: AudioFileTypes.extensions)
    func thePickerDropAndDecoderAcceptTheSameType(ext: String) async throws {
        let type = try #require(UTType(filenameExtension: ext))
        #expect(FileTranscriptionPanels.contentTypes.contains(type))
        let queue = FileTranscriptionQueue(makeJob: { throw CocoaError(.featureUnsupported) }, copy: { _ in })
        queue.add([URL(fileURLWithPath: "/a/take.\(ext)")])
        // Waiting for the model, not listed as unsupported.
        #expect(queue.items.first?.model.state == .idle)
        // A missing file of a listed type is unreadable, not an unsupported one.
        await #expect(throws: AudioFileError.invalidAudio) {
            try await MacAudioFileDecoder().decode(URL(fileURLWithPath: "/missing/take.\(ext)"), limits: .standard)
        }
    }

    @Test func theWindowAndTheOpenPanelSpeakOfSeveralFiles() {
        #expect(FileTranscriptionView.summary.hasSuffix("up to 2 hours and 4 GB each. Drop files here or choose them. Your originals stay unchanged."))
        #expect(FileTranscriptionPanels.message.hasSuffix("up to 2 hours and 4 GB each. Your originals stay unchanged."))
    }

    @Test func theSpeakersBoxIsOnAndLockedOnlyForAFileThatAlwaysIdentifiesThem() throws {
        let defaults = TestDefaults.make("FileTranscriptionPage-speakers")
        let queue = FileTranscriptionQueue(makeJob: { throw CocoaError(.featureUnsupported) }, defaults: defaults, copy: { _ in })
        let view = FileTranscriptionView(queue: queue, choose: {}, save: {}, saveAll: {}, clearFinished: {})
        queue.add([URL(fileURLWithPath: "/not-opened/meeting.wav")], identifyingSpeakers: true)
        queue.add([URL(fileURLWithPath: "/not-opened/interview.wav")])

        queue.select(queue.items[0].id)
        #expect(view.speakersBox == (true, true, "Always on for meeting recordings."))
        queue.select(queue.items[1].id)
        #expect(view.speakersBox == (false, false, ""))
        #expect(!queue.identifySpeakers && defaults.object(forKey: FileTranscriptionQueue.identifySpeakersKey) == nil)
        queue.setIdentifySpeakers(true)
        #expect(view.speakersBox == (true, false, ""))
    }

    @Test func aLongFileNameStaysOnOneLine() {
        func height(_ name: String) -> CGFloat {
            NSHostingView(rootView: FileTranscriptionName(filename: name).frame(width: 160)).fittingSize.height
        }
        let long = String(repeating: "Quarterly planning call with the whole design group ", count: 6) + ".m4a"
        #expect(height(long) == height("standup.m4a"))
    }

    private func running() async -> (FileTranscriptionQueue, PageGate) {
        let gate = PageGate()
        let queue = FileTranscriptionQueue(makeJob: { AudioFileTranscription(decoder: PageDecoder(), engine: PageEngine(gate: gate)) }, copy: { _ in })
        queue.add([URL(fileURLWithPath: "/audio.wav")])
        for _ in 0..<500 where await !gate.entered { await Task.yield() }
        return (queue, gate)
    }

    private func settings(_ transcribeOpens: @escaping @MainActor () -> Void) -> SettingsModel {
        SettingsModel(defaults: TestDefaults.make("FileTranscriptionPage"), openTranscribeWindow: transcribeOpens)
    }

    @Test func openingTheTranscribeDestinationOpensTheWindowAndLeavesThePageAlone() {
        var opens = 0
        let model = settings { opens += 1 }
        model.page = .style
        model.openSettings(.general)
        #expect(model.open(.transcribeFile))
        #expect(opens == 1 && model.page == .style && model.settingsOpen)
    }

    @Test func switchingPagesAndClosingTheMainWindowLeaveARunGoing() async throws {
        let (queue, gate) = await running()
        let transcription = try #require(queue.items.first?.model)
        let model = settings {}
        #expect(model.select(.style) && model.select(.home))
        let main = SettingsWindow(model: model)
        main.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        #expect(transcription.isBusy && transcription.state == .transcribing)
        await gate.release()
        for _ in 0..<500 where transcription.isBusy { await Task.yield() }
        #expect(transcription.state == .finished && transcription.text == "Finished on another page.")
        main.window?.delegate = nil
    }

    @Test func closingTheTranscribeWindowCancelsARunningTranscription() async throws {
        let (queue, gate) = await running()
        let transcription = try #require(queue.items.first?.model)
        let controller = FileTranscriptionWindow(queue: queue)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        #expect(transcription.state == .cancelling)
        await gate.release()
        for _ in 0..<500 where transcription.isBusy { await Task.yield() }
        #expect(transcription.state == .cancelled)
        controller.window?.delegate = nil
    }

    @Test func theFileListShowsPartOfTheNextRowWheneverThereAreMore() {
        let row = FileTranscriptionList.rowHeight
        func rows(_ count: Int, _ available: CGFloat) -> CGFloat {
            FileTranscriptionList.rowsHeight(count: count, available: available * row) / row
        }
        // Room for everything: no half row and no gap.
        #expect(rows(2, 10) == 2 && rows(4, 10) == 4 && rows(4, 4) == 4)
        // More than four and a half never shows.
        #expect(rows(5, 10) == 4.5 && rows(20, .infinity) == 4.5)
        // A short window ends on half a row, never on a row edge.
        #expect(rows(8, 4) == 3.5 && rows(8, 3) == 2.5 && rows(5, 4.4) == 3.5 && rows(4, 3.9) == 3.5)
        // At the least, a row and a half.
        #expect(rows(2, 0) == 1.5 && rows(8, 1) == 1.5 && rows(2, 1.9) == 1.5)
        #expect(rows(1, 0) == 1)
    }

    @Test func theTranscribeWindowIsItsOwnTitledWindow() {
        let controller = FileTranscriptionWindow(queue: FileTranscriptionQueue(makeJob: { throw CocoaError(.featureUnsupported) }, copy: { _ in }))
        #expect(controller.window?.title == "Transcribe File")
        #expect(controller.window?.styleMask.contains(.closable) == true)
        #expect(controller.window?.contentLayoutRect.size.width == FileTranscriptionView.size.width)
        controller.window?.delegate = nil
    }
}
