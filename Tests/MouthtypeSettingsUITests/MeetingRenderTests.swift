import AppKit
import MouthtypeCore
import MouthtypeTestSupport
import SwiftUI
import Testing
@testable import MouthtypeMac

private struct MeetingDecoder: AudioFileDecoding {
    func decode(_ url: URL, limits: AudioFileLimits) async throws -> DecodedAudioFile {
        DecodedAudioFile(samples: [0.1], durationSeconds: 7_140)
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

    @Test func consentRenders() throws {
        // The test process has no bundle, so it is given the icon the app's alerts show.
        let packaged = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("packaging/AppIcon.icns")
        let icon = try #require(NSImage(contentsOf: packaged))
        for dark in [false, true] {
            let alert = MeetingConsent.alert()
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
            try SettingsRender.save(bitmap, name: "meeting-consent-\(dark ? "dark" : "light")")
        }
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
        #expect(rows.map(\.title).starts(with: ["Transcribe File\u{2026}", "Stop Meeting Recording", "Show Meeting Recordings", "Scratchpad"]))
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
}
