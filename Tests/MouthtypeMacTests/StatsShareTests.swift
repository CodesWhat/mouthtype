import AppKit
import Foundation
import MouthtypeTestSupport
import Testing
@testable import MouthtypeCore
@testable import MouthtypeMac

@MainActor @Suite(.serialized) struct StatsShareTests {
    private static let zone = TimeZone(secondsFromGMT: 0)!
    private static let now = Date(timeIntervalSince1970: 1_792_281_600 + 14 * 3_600)  // 2026-10-18 14:00 UTC

    private func makeStore() throws -> (TranscriptStore, URL) {
        let directory = TestScratch.folder("mouthtype-stats-share")
        return (try TranscriptStore(url: directory.appendingPathComponent("mouthtype.sqlite")), directory)
    }

    private func dictate(_ store: TranscriptStore, text: String, app: String, secure: Bool = false) throws {
        let id = try store.begin(
            DictationStart(
                startedAt: Self.now.addingTimeInterval(-600), timeZone: Self.zone,
                target: DictationTarget(appName: app, isSecure: secure ? true : nil)))
        try store.recordCapture(id, CaptureRecord(audioMs: 6_000, voicedMs: 5_000))
        try store.recordInsertion(id, InsertionRecord(finalText: text))
    }

    private func content(_ store: TranscriptStore) throws -> StatsShareContent {
        StatsShareContent(report: try store.statsSnapshot(now: Self.now, timeZone: Self.zone).report)
    }

    private func report(
        words: Int = 1_000, takes: Int = 10, streak: Int = 3, longest: Int = 5, bestWPM: Double? = 180, minutes: Double = 90
    ) -> StatsReport {
        StatsReport(
            wordsToday: 0, wordsThisWeek: 0, wordsAllTime: words, dictationCount: takes, averageWPM: bestWPM, bestWPM: bestWPM,
            currentStreakDays: streak, longestStreakDays: longest, biggestDay: nil, longestDictation: nil, minutesSaved: minutes,
            typingWPM: 40)
    }

    /// The decoded picture as raw RGBA bytes.
    private func pixels(_ data: Data) throws -> Data {
        let image = try #require(NSBitmapImageRep(data: data)?.cgImage)
        let row = image.width * 4
        var bytes = [UInt8](repeating: 0, count: row * image.height)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try #require(
                CGContext(
                    data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: row,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return Data(bytes)
    }

    /// Every chunk of a PNG as its type and body.
    private func chunks(_ data: Data) -> [(type: String, body: Data)] {
        let bytes = [UInt8](data)
        var found: [(type: String, body: Data)] = []
        var at = 8
        while at + 12 <= bytes.count {
            let length = bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
            guard at + 12 + length <= bytes.count else { break }
            found.append((String(decoding: bytes[at + 4..<at + 8], as: UTF8.self), Data(bytes[at + 8..<at + 8 + length])))
            at += 12 + length
        }
        return found
    }

    @Test func differentWordsAppsAndSpellingsMakeTheSamePixels() throws {
        let (first, firstDirectory) = try makeStore()
        let (second, secondDirectory) = try makeStore()
        defer {
            try? FileManager.default.removeItem(at: firstDirectory)
            try? FileManager.default.removeItem(at: secondDirectory)
        }
        // Each picture is made right after its own take, so words kept anywhere between the two would show.
        try dictate(first, text: "alpha bravo charlie delta echo foxtrot", app: "Notes")
        let firstContent = try content(first)
        let one = try #require(StatsShareCard.png(firstContent))
        try dictate(second, text: "Siobhan Kubernetes drydock Xcode Nguyen colour", app: "Slack")
        let secondContent = try content(second)
        let two = try #require(StatsShareCard.png(secondContent))
        #expect(firstContent == secondContent)
        #expect(try pixels(one) == pixels(two))
    }

    @Test func aPasswordFieldTakeChangesNothing() throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try dictate(store, text: "one two three four five six", app: "Notes")
        let before = try content(store)
        let picture = try #require(StatsShareCard.png(before))
        try dictate(store, text: "a long secret passphrase that must never be counted", app: "Passwords", secure: true)
        #expect(try content(store) == before)
        let after = try #require(StatsShareCard.png(try content(store)))
        #expect(try pixels(after) == pixels(picture))
    }

    @Test func thePictureIs1200By630WithNoMetadataAboutThisMac() throws {
        let data = try #require(StatsShareCard.png(StatsShareContent(report: report())))
        let bitmap = try #require(NSBitmapImageRep(data: data))
        #expect(bitmap.pixelsWide == 1_200 && bitmap.pixelsHigh == 630)
        let found = chunks(data)
        #expect(found.first?.type == "IHDR" && found.last?.type == "IEND")
        // Only what draws the picture: no EXIF, text or time chunk.
        #expect(Set(found.map(\.type)).isDisjoint(with: ["eXIf", "tEXt", "zTXt", "iTXt", "tIME"]))
        #expect(Set(found.map(\.type)).isSubset(of: ["IHDR", "sRGB", "gAMA", "cHRM", "pHYs", "sBIT", "IDAT", "IEND"]))
        // Plain sRGB: the standard chunk and no embedded profile, which could name a display.
        #expect(found.contains { $0.type == "sRGB" })
        // Outside the pixel data, nothing names the user, the computer or a folder.
        let extra = String(decoding: found.filter { $0.type != "IDAT" }.reduce(into: Data()) { $0.append($1.body) }, as: UTF8.self)
        for secret in [NSUserName(), NSFullUserName(), ProcessInfo.processInfo.hostName, NSHomeDirectory()] where secret.count > 2 {
            #expect(!extra.contains(secret))
        }
    }

    @Test func theContentHoldsOnlyNumbers() {
        for child in Mirror(reflecting: StatsShareContent(report: report())).children {
            #expect(child.value is Int || child.value is Double || child.value is Int?, "\(child.label ?? "") isn't a number")
        }
    }

    @Test func darkModeAndIncreasedContrastLeaveThePictureAlone() throws {
        let content = StatsShareContent(report: report())
        let app = NSApplication.shared
        let before = app.appearance
        defer { app.appearance = before }
        app.appearance = NSAppearance(named: .aqua)
        let light = try pixels(try #require(StatsShareCard.png(content)))
        for name in [NSAppearance.Name.darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua] {
            app.appearance = NSAppearance(named: name)
            var data: Data?
            app.effectiveAppearance.performAsCurrentDrawingAppearance { data = StatsShareCard.png(content) }
            #expect(try pixels(try #require(data)) == light, "\(name.rawValue)")
        }
        // The system's Increase Contrast switch reaches the app's palette, which the picture must not use.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/MouthtypeMac/Stats/StatsShareCard.swift"), encoding: .utf8)
        #expect(!source.contains("DesignPalette"))
    }

    @Test func emptySmallAndMissingValues() throws {
        let empty = StatsShareContent(report: report(words: 0, takes: 0, streak: 0, longest: 0, bestWPM: nil, minutes: 0))
        #expect(empty.headline() == nil && empty.rows().isEmpty)
        #expect(StatsShareCard.png(empty) != nil)

        let small = StatsShareContent(report: report(words: 1, takes: 1, streak: 1, longest: 1, bestWPM: nil, minutes: 0.2))
        #expect(small.headline()?.value == "1" && small.headline()?.caption == "word")
        #expect(small.rows().map(\.label) == ["Take", "Streak", "Longest streak"])
        #expect(small.rows().map(\.value) == ["1", "1 day", "1 day"])

        let full = StatsShareContent(report: report())
        #expect(full.headline()?.value == "2 hours" && full.headline()?.caption == "you didn’t have to type")
        #expect(full.rows().map(\.label) == ["Words", "Takes", "Streak", "Longest streak", "Fastest speaking"])
        #expect(full.rows().map(\.value) == [StatsFormat.number(1_000), "10", "3 days", "5 days", "180 WPM"])
        #expect(full.spoken().hasPrefix("Mouthtype stats. On this Mac. 2 hours you didn’t have to type. Words: "))
    }

    @Test func hugeValuesStillRender() throws {
        let huge = StatsShareContent(
            report: report(words: .max, takes: .max, streak: 1_000_000, longest: 1_000_000, bestWPM: 999, minutes: 1e15))
        #expect(huge.rows().first?.value == StatsFormat.number(.max))
        let data = try #require(StatsShareCard.png(huge))
        let bitmap = try #require(NSBitmapImageRep(data: data))
        #expect(bitmap.pixelsWide == 1_200 && bitmap.pixelsHigh == 630)
    }

    /// The test runner has no bundle icon, so it can't show a Dark or Tinted one. This holds the card to the bundled art.
    @Test func theIconIsTheBundledArt() throws {
        #expect(SidebarMark.art != nil)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/MouthtypeMac/Stats/StatsShareCard.swift"), encoding: .utf8)
        #expect(source.contains("SidebarMark.art"))
        #expect(!source.contains("SidebarMark.image") && !source.contains("applicationIconImage"))
    }

    /// A model whose panel answers at once with `url`.
    private func saving(to url: URL) -> StatsPictureModel {
        let model = StatsPictureModel(content: StatsShareContent(report: report()))
        model.choose = { _, answer in
            answer(url)
            return {}
        }
        return model
    }

    @Test func saveWritesTheFileAndNothingElse() async throws {
        let directory = TestScratch.folder("mouthtype-stats-save")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(StatsPictureModel.fileName)
        let model = saving(to: url)
        var saved = false
        model.save { saved = true }
        await model.writing?.value
        #expect(saved && model.error == nil && !model.isSaving)
        #expect(NSBitmapImageRep(data: try Data(contentsOf: url))?.pixelsWide == 1_200)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["Mouthtype stats.png"])
    }

    @Test func aFailedWriteKeepsTheOldFileAndSaysSo() async throws {
        let directory = TestScratch.folder("mouthtype-stats-locked")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(StatsPictureModel.fileName)
        try Data("old".utf8).write(to: url)
        // A read-only folder, so the real atomic write fails.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let model = saving(to: url)
        var saved = false
        model.save { saved = true }
        await model.writing?.value
        #expect(!saved && !model.isSaving)
        #expect(model.error?.hasPrefix("Couldn’t save the picture:") == true)
        #expect(try Data(contentsOf: url) == Data("old".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["Mouthtype stats.png"])
    }

    @Test func aSecondSaveDoesNothingWhileThePanelIsOpenOrTheFileIsBeingWritten() async {
        let model = StatsPictureModel(content: StatsShareContent(report: report()))
        var answers: [(URL?) -> Void] = []
        let writes = TestCell(0)
        let gate = DispatchSemaphore(value: 0)
        model.render = { _ in Data() }
        model.choose = { _, answer in
            answers.append(answer)
            return {}
        }
        model.write = { _, _ in
            writes.value += 1
            _ = gate.wait(timeout: .now() + 10)
        }
        model.save {}
        model.save {}
        #expect(answers.count == 1 && model.isSaving)
        answers.first?(URL(fileURLWithPath: "/unused"))
        model.save {}
        #expect(answers.count == 1 && model.isSaving)
        gate.signal()
        await model.writing?.value
        #expect(writes.value == 1 && !model.isSaving)
    }

    @Test func aHeldWriteLeavesTheMainActorFree() async {
        let model = saving(to: URL(fileURLWithPath: "/unused"))
        let started = TestCell(false)
        let onMain = TestCell(true)
        let timedOut = TestCell(false)
        let gate = DispatchSemaphore(value: 0)
        model.render = { _ in Data() }
        model.write = { _, _ in
            onMain.value = Thread.isMainThread
            started.value = true
            timedOut.value = gate.wait(timeout: .now() + 10) == .timedOut
        }
        var saved = false
        model.save { saved = true }
        // Getting here and polling while the write is held is the main actor running.
        await pollUntil { started.value }
        #expect(model.isSaving && !saved)
        gate.signal()
        await model.writing?.value
        #expect(!onMain.value && !timedOut.value && saved)
    }

    @Test func aPreviewClosedBeforeTheAnswerClosesThePanelAndWritesNothing() {
        let model = StatsPictureModel(content: StatsShareContent(report: report()))
        var answer: ((URL?) -> Void)?
        var closed = 0
        model.render = { _ in Data() }
        model.choose = { _, reply in
            answer = reply
            return { closed += 1 }
        }
        model.save {}
        model.close()
        #expect(closed == 1 && !model.isSaving)
        answer?(URL(fileURLWithPath: "/unused"))
        #expect(model.writing == nil && model.error == nil)
    }

    @Test func aPreviewClosedDuringTheWriteHearsNothing() async {
        let model = saving(to: URL(fileURLWithPath: "/unused"))
        let finished = TestCell(false)
        let gate = DispatchSemaphore(value: 0)
        model.render = { _ in Data() }
        model.write = { _, _ in
            _ = gate.wait(timeout: .now() + 10)
            finished.value = true
            throw CocoaError(.fileWriteNoPermission)
        }
        var saved = false
        model.save { saved = true }
        model.close()
        gate.signal()
        await model.writing?.value
        #expect(finished.value && !saved && model.error == nil)
    }

    @Test func aFailedRenderOpensNoPanelAndACancelledPanelWritesNothing() {
        let model = StatsPictureModel(content: StatsShareContent(report: report()))
        var panels = 0
        model.choose = { _, answer in
            panels += 1
            answer(nil)
            return {}
        }
        model.render = { _ in nil }
        model.save {}
        #expect(model.error == StatsPictureModel.renderFailure && panels == 0 && !model.isSaving)
        model.render = { _ in Data() }
        model.save {}
        #expect(model.error == nil && panels == 1 && model.writing == nil && !model.isSaving)
    }
}
