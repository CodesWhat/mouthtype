import AppKit
import MouthtypeCore
import MouthtypeTestSupport
import SwiftUI
import Testing
@testable import MouthtypeMac

@MainActor @Suite(.serialized) struct FileTranscriptionRenderTests {
    private func queue(gate: RenderGate? = nil, canBegin: @escaping @MainActor () -> Bool = { true }, copy: @escaping @MainActor (String) -> Void = { _ in })
        -> FileTranscriptionQueue
    {
        FileTranscriptionQueue(
            makeJob: { AudioFileTranscription(decoder: RenderFileDecoder(gate: gate), engine: RenderFileEngine()) }, canBegin: canBegin,
            defaults: TestDefaults.make("file-render"), copy: copy)
    }

    private func urls(_ names: [String]) -> [URL] { names.map { URL(fileURLWithPath: "/not-opened/\($0)") } }

    private func until(_ condition: () async -> Bool) async {
        for _ in 0..<3000 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("Condition never held")
    }

    @Test func oneFileRendersEmptyBusyDoneAndFailedInLightAndDark() async throws {
        let gate = RenderGate(holding: ["standup.m4a"])
        let queue = queue(gate: gate)

        try renderBoth(queue, name: "one-empty")

        queue.add(urls(["standup.m4a"]))
        await until { await gate.entered == 1 }
        try renderBoth(queue, name: "one-busy")

        await gate.release("standup.m4a")
        await until { !queue.isBusy }
        #expect(queue.shown?.model.text == RenderFileEngine.text)
        try renderBoth(queue, name: "one-done")

        let failing = self.queue()
        failing.add(urls(["broken.wav"]))
        await until { !failing.isBusy }
        #expect(failing.shown?.model.state == .failed)
        try renderBoth(failing, name: "one-failed")

        let waiting = self.queue(canBegin: { false })
        waiting.add(urls(["standup.m4a"]))
        #expect(waiting.pauseReason != nil)
        try renderBoth(waiting, name: "one-waiting")
    }

    @Test func fourFilesMidRunRender() async throws {
        let gate = RenderGate(holding: ["interview.m4a"])
        let queue = queue(gate: gate)
        queue.add(urls(["standup.m4a", "interview.m4a", "budget review.mp4", "voice memo.ogg"]))
        await until { await gate.entered == 2 }
        try renderBoth(queue, name: "four-running")
        // A finished row picked while another file runs.
        queue.select(queue.items[0].id)
        try renderBoth(queue, name: "four-running-picked")
        queue.cancel()
        await gate.release("interview.m4a")
        await until { !queue.isBusy }
    }

    @Test func eightFilesWithAFailureRender() async throws {
        let queue = queue()
        queue.add(
            urls([
                "standup.m4a", "interview.m4a", "broken.wav", "budget review.mp4", "voice memo.ogg", "podcast.mp3", "lecture.flac", "clip.webm",
            ]))
        await until { !queue.isBusy }
        queue.select(queue.items[2].id)
        #expect(queue.items[2].canRetry)
        try renderBoth(queue, name: "eight-with-failure")
    }

    @Test func aPausedQueueRenders() async throws {
        let gate = RenderGate(holding: ["interview.m4a"])
        let queue = queue(gate: gate)
        queue.add(urls(["standup.m4a", "interview.m4a", "budget review.mp4", "voice memo.ogg"]))
        await until { await gate.entered == 2 }
        queue.pause()
        try renderBoth(queue, name: "paused-finishing")
        await gate.release("interview.m4a")
        await until { !queue.isBusy }
        #expect(queue.canResume)
        try renderBoth(queue, name: "paused")
        queue.select(queue.items[2].id)
        try renderBoth(queue, name: "paused-waiting-row")
    }

    @Test func theMinimumWindowHoldsLongNames() async throws {
        let long = "Quarterly planning call with the whole design and engineering group, second half, recorded on the laptop"
        let gate = RenderGate(holding: ["\(long) 2.m4a"])
        let queue = queue(gate: gate)
        queue.add(urls(["\(long) 1.m4a", "\(long) 2.m4a", "\(long) 3.mp4", "\(long) 4.ogg", "\(long) 5.wav"]))
        await until { await gate.entered == 2 }
        try renderBoth(queue, name: "minimum-long-running", size: FileTranscriptionView.minimumSize)
        queue.select(queue.items[0].id)
        try renderBoth(queue, name: "minimum-long-picked", size: FileTranscriptionView.minimumSize)
        queue.cancel()
        await gate.release("\(long) 2.m4a")
        await until { !queue.isBusy }
        try renderBoth(queue, name: "minimum-long-cancelled", size: FileTranscriptionView.minimumSize)

        let single = self.queue()
        single.add(urls(["\(long).m4a"]))
        await until { !single.isBusy }
        try renderBoth(single, name: "minimum-one-long", size: FileTranscriptionView.minimumSize)

        let failed = self.queue()
        failed.add(urls(["broken.wav"]))
        await until { !failed.isBusy }
        try renderBoth(failed, name: "minimum-one-failed", size: FileTranscriptionView.minimumSize)
    }

    /// The most the bottom row and the card ever hold at once: four buttons with a pause reason, then a model download.
    @Test func theMinimumWindowHoldsSaveAllAPauseReasonAndADownload() async throws {
        @MainActor final class Permit { var mayBegin = true }
        let permit = Permit()
        let paused = queue(canBegin: { permit.mayBegin })
        paused.add(urls(["standup.m4a", "interview.m4a"]))
        await until { !paused.isBusy }
        permit.mayBegin = false
        paused.add(urls(["budget review.mp4", "voice memo.ogg", "podcast.mp3"]))
        #expect(paused.pauseReason != nil && paused.readyItems.count == 2)
        try renderBoth(paused, name: "minimum-paused-save-all", size: FileTranscriptionView.minimumSize)

        let speakers = RenderSpeakers()
        let downloading = FileTranscriptionQueue(
            makeJob: { AudioFileTranscription(decoder: RenderFileDecoder(), engine: RenderFileEngine()) }, makeSpeakerDiarizer: { speakers },
            defaults: TestDefaults.make("file-render"), copy: { _ in })
        downloading.setIdentifySpeakers(true)
        downloading.add(urls(["standup.m4a", "interview.m4a", "budget review.mp4", "voice memo.ogg"]))
        await until { downloading.shown?.model.state == .downloadingSpeakerModel }
        try renderBoth(downloading, name: "minimum-downloading", size: FileTranscriptionView.minimumSize)
        try renderBoth(downloading, name: "four-downloading")
        downloading.cancel()
        await speakers.gate.release("speakers")
        await until { !downloading.isBusy }
    }

    /// The only window with three buttons on the card: a single waiting file that can be resumed, swapped or removed.
    @Test func aSingleWaitingFileRendersWithRemove() throws {
        let long = "Quarterly planning call with the whole design and engineering group, second half, recorded on the laptop.m4a"
        for (name, file, size) in [("one-paused", "standup.m4a", FileTranscriptionView.size), ("minimum-one-paused", long, FileTranscriptionView.minimumSize)] {
            let queue = queue(canBegin: { false })
            queue.add(urls([file]))
            #expect(queue.canResume && queue.items.count == 1)
            try renderBoth(queue, name: name, size: size)
        }
    }

    @Test func aDoneFileOfferingRunAgainRenders() async throws {
        let long = "Quarterly planning call with the whole design and engineering group, second half, recorded on the laptop.m4a"
        for (name, file, size) in [("one-run-again", "standup.m4a", FileTranscriptionView.size), ("minimum-run-again", long, FileTranscriptionView.minimumSize)] {
            let queue = queue()
            queue.add(urls([file]))
            await until { !queue.isBusy }
            queue.setIdentifySpeakers(true)
            #expect(queue.items.first.map(queue.canRunAgain) == true)
            try renderBoth(queue, name: name, size: size)
        }
    }

    @Test func aFailedSecondRunOverAKeptTranscriptRenders() async throws {
        let gate = RenderGate(holding: [])
        let queue = queue(gate: gate)
        queue.add(urls(["standup.m4a", "interview.m4a"]))
        await until { !queue.isBusy }
        queue.setIdentifySpeakers(true)
        await gate.breakFiles()
        queue.retry(queue.items[0].id)
        await until { !queue.isBusy }
        queue.select(queue.items[0].id)
        #expect(queue.items[0].model.state == .failed && queue.items[0].model.text == RenderFileEngine.text)
        try renderBoth(queue, name: "kept-failed")
        try renderBoth(queue, name: "minimum-kept-failed", size: FileTranscriptionView.minimumSize)
    }

    @Test func renderingNeverCopiesOrOpensAFile() async throws {
        var copies = 0
        let queue = queue(copy: { _ in copies += 1 })
        queue.add(urls(["recording.wav", "second.wav"]))
        await until { !queue.isBusy }
        try renderBoth(queue, name: "no-side-effects")
        #expect(copies == 0)
    }

    /// The sheet can't draw offscreen, so this draws the alert's own window.
    @Test func theClearQuestionRenders() throws {
        for dark in [false, true] {
            let alert = FileTranscriptionPanels.clearAlert(unsaved: 2)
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
            try SettingsRender.save(bitmap, name: "clear-question-\(dark ? "dark" : "light")")
        }
    }

    @Test func durationReadsAsMinutesAndSeconds() {
        #expect(FileTranscriptionView.durationText(252) == "4 min 12 s")
        #expect(FileTranscriptionView.durationText(42.4) == "42 s")
    }

    private func renderBoth(_ queue: FileTranscriptionQueue, name: String, size: NSSize = FileTranscriptionView.size) throws {
        for dark in [false, true] {
            let view = FileTranscriptionView(queue: queue, choose: {}, save: {}, saveAll: {}, clearFinished: {}, remove: { _ in })
            let bitmap = try SettingsRender.render(view, dark: dark, size: size)
            #expect(bitmap.pixelsWide >= Int(size.width) && bitmap.pixelsHigh >= Int(size.height))
            try SettingsRender.save(bitmap, name: "\(name)-\(dark ? "dark" : "light")")
        }
    }
}

private actor RenderGate {
    private(set) var entered = 0
    private var held: Set<String>
    private var waiters: [String: CheckedContinuation<Void, Never>] = [:]
    init(holding: Set<String>) { held = holding }
    private(set) var broken = false
    /// Later decodes fail.
    func breakFiles() { broken = true }
    func pass(_ name: String) async {
        entered += 1
        guard held.contains(name) else { return }
        await withCheckedContinuation { waiters[name] = $0 }
    }
    func release(_ name: String) {
        held.remove(name)
        waiters.removeValue(forKey: name)?.resume()
    }
}
/// Stops partway through the speaker model download.
private struct RenderSpeakers: SpeakerDiarizing {
    let gate = RenderGate(holding: ["speakers"])
    func prepare(report: @escaping @Sendable (EnginePreparation) async -> Void) async throws {
        await report(.progress(ModelDownloadProgress(fraction: 0.4, knownTotalBytes: 22_000_000)))
        await gate.pass("speakers")
    }
    func spans(in samples: [Float]) async throws -> [SpeakerSpan] { [] }
}
private struct RenderFileDecoder: AudioFileDecoding {
    var gate: RenderGate?
    func decode(_ url: URL, limits: AudioFileLimits) async throws -> DecodedAudioFile {
        await gate?.pass(url.lastPathComponent)
        let broken = await gate?.broken == true
        if broken || url.lastPathComponent == "broken.wav" { throw AudioFileError.invalidAudio }
        return DecodedAudioFile(samples: [0.1], durationSeconds: 252)
    }
}
private struct RenderFileEngine: Transcriber {
    let id = "render", displayName = "Render only"
    static let text = Array(repeating: "Émilie shared the draft. 世界 👋", count: 70).joined(separator: "\n")
    func prepare() async throws { Issue.record("No model preparation in render tests") }
    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(text: Self.text, processingSeconds: 0, engineID: id)
    }
}
