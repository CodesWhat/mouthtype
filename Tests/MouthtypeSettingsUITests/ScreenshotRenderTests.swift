import AppKit
import MouthtypeCore
import MouthtypeTestSupport
import SwiftUI
import Testing

@testable import MouthtypeMac

/// The pictures of the app for the README and the website: the real views over made-up data in temporary stores, framed as Mac
/// windows. Runs only from `scripts/render-screenshots.sh`, which sets where they go and the version under the sidebar.
@MainActor @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["MOUTHTYPE_SCREENSHOTS"] != nil))
struct ScreenshotRenderTests {
    private static let size = NSSize(width: 1_350, height: 850)
    /// The transparent edge around the window, which holds its shadow.
    private static let margin: CGFloat = 40
    private static let scale: CGFloat = 2
    private static let radius: CGFloat = 16
    /// Letter tiles stand in for the icons of whichever apps this Mac has installed.
    private static let noApps = AppIconResolver { _ in nil }

    @Test func renderTheSet() async throws {
        let environment = ProcessInfo.processInfo.environment
        let directory = URL(fileURLWithPath: try #require(environment["MOUTHTYPE_SCREENSHOTS"]), isDirectory: true)
        let version = try #require(environment["MOUTHTYPE_SCREENSHOTS_VERSION"])
        try #require(version.first?.isNumber == true, "the version must be a number such as 1.2.0, not \(version)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        FontRegistry.registerBundledFonts()
        // The same pictures on any Mac: US English times and numbers whatever this Mac is set to. It lives only in this test
        // process.
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain(
            arguments.merging(["AppleLocale": "en_US", "AppleICUForce12HourTime": true, "AppleICUForce24HourTime": false]) { $1 },
            forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }
        let afternoon = try at(15, 22).formatted(date: .omitted, time: .shortened)
        try #require(afternoon.hasPrefix("3:22") && afternoon.hasSuffix("PM"), "times are not in US English: \(afternoon)")

        let scratch = TestScratch.folder("screenshots")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let defaults = TestDefaults.make("Screenshots")
        let home = try await homeLog(in: scratch)
        let stats = try await statsModel(home.store, today: home.today, defaults: defaults)
        let words = try dictionary(in: scratch)
        let transforms = try transforms(in: scratch)
        var styles = AppCleanupStyles()
        try styles.set(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack", style: StylePreset.formal.options)
        try styles.save(to: defaults)
        let microphone = MicrophoneSettingsModel(defaults: defaults, devices: { [] }, defaultInput: { nil })
        let model = SettingsModel(
            defaults: defaults, microphone: microphone, home: home.model, stats: stats, spellings: words.editor,
            spellingSuggestions: words.suggestions, phrases: transforms.phrases, customTransforms: transforms.custom)
        // A fixed list, so the Style page doesn't change with what this Mac has installed.
        let installed = Set(StyleContexts.builtIns(.work).compactMap(\.keys.first))
        model.appInstalled = { installed.contains($0) }
        model.refresh()

        let diagnostics = SettingsDiagnostics()
        diagnostics.engineStatus = "Parakeet TDT v3 ready"
        diagnostics.microphoneStatus = .authorized
        diagnostics.accessibilityGranted = true
        diagnostics.hotkeyHealth = .listening
        let actions = SettingsActions(cleaner: ScreenshotCleaner(), diagnostics: diagnostics)
        let setup = try await setupSpeed(diagnostics: diagnostics, defaults: defaults)

        let pages: [(String, SettingsPage, StyleTab)] = [
            ("home", .home, .context(.personal)), ("stats", .stats, .context(.personal)),
            ("dictionary", .dictionary, .context(.personal)), ("transforms", .transforms, .context(.personal)),
            ("style", .style, .context(.work)), ("appearance", .appearance, .context(.personal)),
        ]
        for dark in [false, true] {
            let theme = dark ? "dark" : "light"
            // The numbers and the list alone, where the whole window would be too small to read on a phone.
            let narrow = try phoneCrop(home.model, stats: stats)
            let fitting = NSHostingView(rootView: narrow).fittingSize
            try save(
                try card(try await draw(narrow, dark: dark, size: fitting), dark: dark), to: directory, name: "home-phone-\(theme)")
            var homeWindow: CGImage?
            for (name, page, tab) in pages {
                model.page = page
                let view = SettingsView(
                    model: model, actions: actions, solid: true, favicons: SettingsRender.favicons, appIcons: Self.noApps, version: version, styleTab: tab)
                let shot = try await draw(view, dark: dark, size: Self.size)
                if page == .home { homeWindow = shot }
                try save(try window(shot, dark: dark), to: directory, name: "\(name)-\(theme)")
            }
            model.page = .home
            model.modalPage = .general
            let modal = try await draw(SettingsModalView(model: model, actions: actions, version: version), dark: dark, size: SettingsModalView.size)
            try save(try window(try #require(homeWindow), dark: dark, sheet: modal), to: directory, name: "settings-\(theme)")
            let speed = try await draw(SetupView(model: setup, actions: SetupActions()), dark: dark, size: Self.size)
            try save(try window(speed, dark: dark), to: directory, name: "setup-speed-\(theme)")
        }
    }

    // MARK: Sample data

    /// Today at the given time, so the rows read "Today" and the same times on every run.
    private func at(_ hour: Int, _ minute: Int, daysAgo: Int = 0) throws -> Date {
        let today = try #require(Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date()))
        return try #require(Calendar.current.date(byAdding: .day, value: -daysAgo, to: today))
    }

    private struct Take {
        var at: Date
        var text: String
        var app: String
    }

    private func homeLog(in directory: URL) async throws -> (model: HomeLogModel, store: TranscriptStore, today: [Take]) {
        let store = try TranscriptStore(url: directory.appendingPathComponent("takes.sqlite"))
        let takes: [(Date, String, String)] = [
            (try at(15, 22), "Can you move the review to Thursday afternoon? I have the planning call until two.", "Slack"),
            (
                try at(15, 14),
                "Remember to send Priya the updated agenda before the end of the day, and loop in Sean on the build status so nobody is surprised tomorrow morning when the release notes go out.",
                "Mail"
            ),
            (try at(14, 57), "Pick up oat milk, the good bread, and those batteries.", "Notes"),
            (try at(13, 40), "Running ten minutes late, save me a seat by the window.", "Messages"),
            (try at(11, 5), "Add a test for the empty list before we merge, then tag me for review.", "Slack"),
            (try at(17, 48, daysAgo: 1), "Thanks for the notes. I'll have the second draft to you on Friday.", "Mail"),
        ]
        let today = takes.filter { Calendar.current.isDateInToday($0.0) }.map { Take(at: $0.0, text: $0.1, app: $0.2) }
        for (started, text, app) in takes {
            let id = try store.begin(DictationStart(startedAt: started, target: DictationTarget(appName: app)))
            try store.recordInsertion(id, InsertionRecord(finalText: text))
        }
        let model = HomeLogModel(store: store, copy: { _ in }, observing: false)
        await model.loadText()
        return (model, store, today)
    }

    /// The numbers on Home and Stats, over fixed October dates. Today's words and tape are the takes Home lists, at the same
    /// times of day.
    private func statsModel(_ store: TranscriptStore, today: [Take], defaults: UserDefaults) async throws -> StatsModel {
        var snapshot = StatsPagesRenderTests.snapshot
        snapshot.report.wordsThisWeek = 5_539
        snapshot.report.wordsAllTime = 11_296
        snapshot.report.dictationCount = 49
        snapshot.report.currentStreakDays = 10
        snapshot.report.longestStreakDays = 10
        snapshot.report.averageWPM = 158
        snapshot.report.bestWPM = 202
        snapshot.report.typingWPM = 40
        snapshot.report.minutesSaved = 71
        snapshot.report.speakingMinutes = 71
        let days = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 30, 45, 35, 55, 40, 30, 0, 0, 45, 60, 40, 70, 35, 55, 65, 80, 100, 30]
        snapshot.daily = days.enumerated().map { DailyWords(day: String(format: "2026-10-%02d", $0.offset % 28 + 1), words: $0.element) }
        var hours = [Int](repeating: 0, count: 24)
        // The 1 AM words are the late take behind the Night Owl trophy below.
        (hours[1], hours[9], hours[12], hours[13], hours[15]) = (24, 96, 100, 17, 92)
        snapshot.hourlyWords = hours
        snapshot.todayTakes = today.sorted { $0.at < $1.at }.map { take in
            let time = Calendar.current.dateComponents([.hour, .minute], from: take.at)
            let seconds = (time.hour ?? 0) * 3_600 + (time.minute ?? 0) * 60
            let words = TextMetrics.spokenWordCount(take.text)
            // 380 ms a word is the 158 words a minute shown above.
            return TodayTake(
                startedAt: Date(timeIntervalSince1970: StatsPagesRenderTests.midnight + Double(seconds)), secondsIntoDay: seconds,
                words: words, durationMs: words * 380, appName: take.app)
        }
        snapshot.report.wordsToday = snapshot.todayTakes.reduce(0) { $0 + $1.words }
        snapshot.records = ArcadeRecords(
            wpm: Record(value: 202, setOn: "2026-10-12"), biggestDay: Record(value: 1_900, setOn: "2026-10-12"),
            longestStreak: Record(value: 10, setOn: "2026-10-04"),
            longestDictation: Record(value: LongestDictation(words: 640, durationMs: 190_000, day: "2026-10-12"), setOn: "2026-10-12"))

        // Off while the numbers load. The Home takes are dated on the real today, and a trophy pass over their store would put
        // that date on a trophy. The one below, over October facts only, is then the first.
        defaults.set(false, forKey: AchievementStore.enabledKey)
        let stats = StatsModel(store: store, observing: false, defaults: defaults)
        let fixed = snapshot
        // Half past three, after the last take.
        let instant = Date(timeIntervalSince1970: StatsPagesRenderTests.midnight + 15.5 * 3_600)
        let zone = StatsPagesRenderTests.zone
        stats.fetch = { _, _, _ in fixed }
        stats.now = { instant }
        stats.timeZoneProvider = { zone }
        await stats.load()
        stats.achievements.setEnabled(true)
        var extras = AchievementExtras()
        extras.days = (0..<10).map {
            AchievementExtras.Day(
                day: String(format: "2026-10-%02d", $0 + 1), takes: 5, words: 1_100 + $0 * 40, timedWords: 1_100, timedMs: 400_000)
        }
        // The four apps in the Home list.
        extras.distinctApps = 4
        extras.thirdAppDay = "2026-09-30"
        extras.nightOwlDay = "2026-10-16"
        let found = extras
        await stats.achievements.refresh(snapshot: fixed, now: instant, timeZone: zone) { found }
        let earned = stats.achievements.entries.compactMap { entry in
            if case .earned(let day) = entry.state { day } else { nil }
        }
        try #require(!earned.isEmpty && earned.allSatisfy { $0 >= "2026-09" && $0 <= "2026-10-18" }, "a trophy has another date: \(earned)")
        let hasNewTrophy = stats.achievements.entries.contains(where: \.isNew)
        try #require(!hasNewTrophy, "a trophy would be tagged New")
        return stats
    }

    private func dictionary(in directory: URL) throws -> (editor: SpellingEditor, suggestions: SpellingSuggestionsModel) {
        let store = FileVocabulary(url: directory.appendingPathComponent("dictionary.json"))
        for (heard, written) in [
            ("priya", "Priya"), ("pre ya", "Priya"), ("mouth type", "Mouthtype"), ("mouse type", "Mouthtype"), ("tahoe", "Tahoe"),
            ("new win", "Nguyen"), ("shawn", "Sean"), ("omar key", "Omarchy"), ("hyper land", "Hyprland"),
        ] {
            try store.save(heard: heard, written: written)
        }
        let editor = SpellingEditor(store: store)
        editor.toggleStar(try #require(editor.words.first { $0.written == "Mouthtype" }))
        let suggestions = SpellingSuggestionsModel(vocabulary: store, dismissedURL: directory.appendingPathComponent("dismissed.json"))
        return (editor, suggestions)
    }

    private func transforms(in directory: URL) throws -> (phrases: PhraseEditor, custom: CustomTransformEditor) {
        let store = FilePhrases(url: directory.appendingPathComponent("phrases.json"))
        for phrase in [
            Snippet(trigger: "my work email", expansion: "priya@example.com"),
            Snippet(trigger: "sign off", expansion: "Thanks,\nPriya"),
            Snippet(trigger: "meeting link", expansion: "https://meet.example.com/weekly-review"),
            Snippet(trigger: "standup", expansion: "Yesterday, today, blocked:"),
            Snippet(trigger: "out of office", expansion: "I'm away until Monday and will reply then."),
        ] {
            try store.save(original: nil, phrase: phrase)
        }
        let customs = CustomTransformStore(url: directory.appendingPathComponent("custom-transforms.json"))
        try customs.save(name: "Bullet list", instruction: "Turn this into a bullet list.")
        try customs.save(name: "Spanish", instruction: "Translate to Spanish.")
        try customs.save(name: "Status update", instruction: "Rewrite as three short lines: done, next, blocked.")
        return (PhraseEditor(store: store), CustomTransformEditor(store: customs))
    }

    /// Setup after a test take of 22 words in 8.7 seconds.
    private func setupSpeed(diagnostics: SettingsDiagnostics, defaults: UserDefaults) async throws -> SetupModel {
        let take = SetupTestTake(
            capture: ScreenshotCapture(), engine: ScreenshotTakeEngine(), readLevel: { -20 }, language: { .english },
            sleep: { _ in await Task.yield() })
        let engine = EngineHost(makeEngine: { _ in ScreenshotEngine() })
        await engine.load()
        let model = SetupModel(diagnostics: diagnostics, engine: engine, testTake: take, defaults: defaults)
        _ = try await model.microphone.prepare { true }
        model.walk(to: .testTake)
        take.start()
        #expect(await awaitCondition { !take.isBusy })
        model.advance()
        try #require(model.step == .speed)
        return model
    }

    // MARK: Drawing

    /// Home's numbers card above the first of its takes, cut off after the text so the row buttons and empty space go.
    private func phoneCrop(_ home: HomeLogModel, stats: StatsModel) throws -> some View {
        let numbers = try #require(HomeStats(snapshot: stats.snapshot))
        let takes = Array(home.takes.prefix(4))
        // 400 pt wide shows at nearly full size on a 390 pt phone. A row keeps 196 pt right of its text for its buttons.
        let width: CGFloat = 368
        return VStack(alignment: .leading, spacing: 16) {
            // The panel keeps the width it has beside the list, so its ground is carried across.
            HomeStatsPanel(card: .numbers(numbers))
                .frame(width: width, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(DesignPalette.soft))
            VStack(alignment: .leading, spacing: 0) {
                Text("Today").font(DesignFont.sans(13, .semibold)).padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 4)
                ForEach(Array(takes.enumerated()), id: \.element.id) { index, take in
                    HomeTakeRow(take: take, model: home, separated: index > 0).frame(width: width + 184)
                }
            }
            .padding(.bottom, 6)
            .frame(width: width, alignment: .leading)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(DesignPalette.hair2))
        }
        .padding(16)
        .foregroundStyle(DesignPalette.ink)
        .background(DesignPalette.panel)
    }

    /// `content` drawn at 2x in a window that is never put on screen.
    private func draw<Content: View>(_ content: Content, dark: Bool, size: NSSize) async throws -> CGImage {
        let view = NSHostingView(
            rootView: content.frame(width: size.width, height: size.height)
                .environment(\.siteFavicons, SettingsRender.favicons)
                .environment(\.appIcons, Self.noApps)
                .environment(\.colorScheme, dark ? .dark : .light))
        let window = RetinaWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = view
        view.setFrameSize(size)
        view.layoutSubtreeIfNeeded()
        // App icons and the numbers arrive on a later turn.
        try await Task.sleep(for: .milliseconds(500))
        view.layoutSubtreeIfNeeded()
        let empty = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width * Self.scale), pixelsHigh: Int(size.height * Self.scale),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                bitsPerPixel: 0))
        let bitmap = try #require(empty.retagging(with: .sRGB))
        bitmap.size = size
        view.cacheDisplay(in: view.bounds, to: bitmap)
        #expect(!window.isVisible)
        window.close()
        return try #require(bitmap.cgImage)
    }

    /// The content with a window's corners, shadow, edge and traffic lights on a transparent ground. A `sheet` sits centred over
    /// the dimmed window, as the Settings sheet does, which AppKit can't draw offscreen.
    private func window(_ content: CGImage, dark: Bool, sheet: CGImage? = nil) throws -> CGImage {
        let context = try canvas(NSSize(width: Self.size.width + 2 * Self.margin, height: Self.size.height + 2 * Self.margin))
        let frame = CGRect(origin: CGPoint(x: Self.margin, y: Self.margin), size: Self.size)
        panel(context, content, in: frame, dark: dark, shadow: 0.3)
        // Buttons are laid out from the top left; this context starts at the bottom left.
        let colours: [(CGFloat, CGFloat, CGFloat)] = [(1.0, 0.373, 0.341), (0.996, 0.737, 0.180), (0.157, 0.784, 0.251)]
        let diameter = trafficLightDiameter()
        for (light, colour) in zip(SettingsNSWindow.trafficLightCentres, colours) {
            let dot = CGRect(
                x: frame.minX + light.centre.x - diameter / 2, y: frame.maxY - light.centre.y - diameter / 2, width: diameter,
                height: diameter)
            context.setFillColor(CGColor(srgbRed: colour.0, green: colour.1, blue: colour.2, alpha: 1))
            context.fillEllipse(in: dot)
            context.setStrokeColor(CGColor(gray: 0, alpha: 0.15))
            context.setLineWidth(0.5)
            context.strokeEllipse(in: dot.insetBy(dx: 0.25, dy: 0.25))
        }
        if let sheet {
            context.saveGState()
            context.addPath(rounded(frame))
            context.clip()
            context.setFillColor(CGColor(gray: 0, alpha: dark ? 0.45 : 0.22))
            context.fill(frame)
            context.restoreGState()
            let size = SettingsModalView.size
            let place = CGRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2, width: size.width, height: size.height)
            panel(context, sheet, in: place, dark: dark, shadow: 0.35)
        }
        return try #require(context.makeImage())
    }

    /// A piece of the window on its own, with the same corners and edge. No shadow: on a phone it has no room around it.
    private func card(_ content: CGImage, dark: Bool) throws -> CGImage {
        let width = CGFloat(content.width) / Self.scale + 2, height = CGFloat(content.height) / Self.scale + 2
        let context = try canvas(NSSize(width: width, height: height))
        panel(context, content, in: CGRect(x: 1, y: 1, width: width - 2, height: height - 2), dark: dark, shadow: 0)
        return try #require(context.makeImage())
    }

    private func canvas(_ size: NSSize) throws -> CGContext {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            CGContext(
                data: nil, width: Int(size.width * Self.scale), height: Int(size.height * Self.scale), bitsPerComponent: 8,
                bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: Self.scale, y: Self.scale)
        return context
    }

    private func rounded(_ rect: CGRect) -> CGPath {
        CGPath(roundedRect: rect, cornerWidth: Self.radius, cornerHeight: Self.radius, transform: nil)
    }

    private func panel(_ context: CGContext, _ image: CGImage, in rect: CGRect, dark: Bool, shadow: CGFloat) {
        context.saveGState()
        // Shadow offset and blur are in pixels, not points.
        context.setShadow(
            offset: CGSize(width: 0, height: -10 * Self.scale), blur: 28 * Self.scale, color: CGColor(gray: 0, alpha: shadow))
        context.addPath(rounded(rect))
        context.setFillColor(CGColor(gray: dark ? 0.1 : 0.95, alpha: 1))
        context.fillPath()
        context.restoreGState()
        context.saveGState()
        context.addPath(rounded(rect))
        context.clip()
        context.draw(image, in: rect)
        context.restoreGState()
        context.addPath(rounded(rect.insetBy(dx: 0.25, dy: 0.25)))
        context.setStrokeColor(dark ? CGColor(gray: 1, alpha: 0.18) : CGColor(gray: 0, alpha: 0.14))
        context.setLineWidth(0.5)
        context.strokePath()
    }

    /// The size this macOS draws its own buttons at, read from a window that is never shown.
    private func trafficLightDiameter() -> CGFloat {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        return window.standardWindowButton(.closeButton)?.frame.width ?? 12
    }

    private func save(_ image: CGImage, to directory: URL, name: String) throws {
        let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try data.write(to: directory.appendingPathComponent(name + ".png"))
    }
}

private final class RetinaWindow: NSWindow {
    override var backingScaleFactor: CGFloat { 2 }
}

@MainActor private final class ScreenshotCleaner: CleanupModelManaging {
    var state = CleanerState.ready(loadSeconds: 1)
    let modelName = "Fast cleanup"
    let downloadSizeMB = 600
    func startDownload() {}
    func cancelDownload() {}
    nonisolated func recordingStarted() {}
    func readiness(waitingUpTo limit: Duration) async -> SmartCleanerInfo? { nil }
    func run(_ request: SmartCleanupRequest) async -> SmartCleanupResult { fatalError("Rendering does not run cleanup") }
}

private struct ScreenshotEngine: Transcriber {
    let id = "parakeet-tdt-v3"
    let displayName = "Screenshots only"
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> Transcription { Transcription(text: "", processingSeconds: 0, engineID: id) }
}

@MainActor private final class ScreenshotCapture: DictationCapturing {
    var onInterrupted: (@MainActor () -> Void)?
    func start(keyDownAtNanos: UInt64) async throws {}
    func stop() async throws -> CapturedAudio {
        CapturedAudio(
            samples: (0..<8_700 * 16).map { 0.3 * sin(Float($0) * 0.2) }, sampleRate: 16_000, deviceUID: nil, deviceName: "Desk Mic",
            deviceTransport: "usb", firstSampleMs: 0, firstNonzeroMs: nil, captureStartMs: 0, audioMs: 8_700)
    }
    func cancel() async {}
}

@MainActor private final class ScreenshotTakeEngine: DictationEngine {
    var readiness: EngineReadiness { .ready }
    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(
            text: "Send the new mockups to Sean before Friday and ask whether the settings window still needs a wider margin on the left side.",
            processingSeconds: 0.1, engineID: "parakeet-tdt-v3")
    }
}
