import Foundation
import MouthtypeTestSupport
import Testing
import MouthtypeCore
@testable import MouthtypeMac

@MainActor
@Suite struct AutomationRouterTests {
    /// Records which action fired, by name, so a test can assert exactly one fired.
    @MainActor final class Recorder {
        var calls: [String] = []
        var actions: AutomationActions {
            AutomationActions(
                startDictation: { self.calls.append("start") },
                stopDictation: { self.calls.append("stop") },
                toggleDictation: { self.calls.append("toggle") },
                cancelDictation: { self.calls.append("cancel") },
                copyLast: { self.calls.append("copy-last") },
                pasteLast: { self.calls.append("paste-last") },
                open: { self.calls.append("open:\($0.rawValue)") }
            )
        }
    }

    func url(_ text: String) -> URL { URL(string: text)! }

    let terminal = AutomationSender.app(bundleID: "com.apple.Terminal")
    let safari = AutomationSender.app(bundleID: "com.apple.Safari")

    /// Safari is a browser, nothing else is.
    func router(_ recorder: Recorder) -> AutomationRouter {
        AutomationRouter(actions: recorder.actions, isEnabled: { true }, isBrowser: { $0 == .app(bundleID: "com.apple.Safari") })
    }

    @Test func gatedVerbsAreRefusedFromBrowsersOnly() {
        let gated: [(String, AutomationCommand)] = [
            ("start", .start), ("toggle", .toggle), ("copy-last", .copyLast), ("paste-last", .pasteLast),
        ]
        for (verb, command) in gated {
            let recorder = Recorder()
            #expect(router(recorder).handle(url("mouthtype://\(verb)"), sender: safari) == .refusedFromBrowser(command))
            #expect(recorder.calls.isEmpty, "\(verb) ran from a browser")
            for sender in [terminal, AutomationSender.noApp, AutomationSender.unknown] {
                let recorder = Recorder()
                #expect(router(recorder).handle(url("mouthtype://\(verb)"), sender: sender) == .performed(command))
                #expect(recorder.calls == [verb])
            }
        }
    }

    @Test func stopCancelAndOpenIgnoreTheSender() {
        for verb in ["stop", "cancel", "open"] {
            for sender in [safari, AutomationSender.unknown, AutomationSender.noApp, terminal] {
                let recorder = Recorder()
                guard case .performed = router(recorder).handle(url("mouthtype://\(verb)"), sender: sender) else {
                    Issue.record("\(verb) from \(sender) was not performed")
                    continue
                }
                #expect(recorder.calls.count == 1)
            }
        }
    }

    @Test func disabledWinsOverBrowserRefusal() {
        let recorder = Recorder()
        let router = AutomationRouter(actions: recorder.actions, isEnabled: { false }, isBrowser: { _ in true })
        #expect(router.handle(url("mouthtype://paste-last"), sender: safari) == .disabled(.pasteLast))
    }

    @Test func senderResolvesToTheOutermostApp() {
        let paths: [pid_t: String] = [
            1: "/usr/bin/open",
            2: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            3: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/1/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper",
            4: "/Applications/Plain.app/Contents/MacOS/Plain",
        ]
        let ids = ["/Applications/Google Chrome.app": "com.google.Chrome"]
        func resolve(_ pid: pid_t?) -> AutomationSender {
            AutomationSenderResolver.resolve(pid: pid, executablePath: { paths[$0] }, bundleID: { ids[$0] })
        }
        #expect(resolve(1) == .noApp)
        #expect(resolve(2) == .app(bundleID: "com.google.Chrome"))
        #expect(resolve(3) == .app(bundleID: "com.google.Chrome"))
        #expect(resolve(4) == .noApp)
        #expect(resolve(9) == .unknown)
        #expect(resolve(0) == .unknown)
        #expect(resolve(nil) == .unknown)
        #expect(AutomationSenderResolver.resolve(event: nil) == .unknown)
    }

    @Test func senderSkipsAParentFolderNamedAppAndKeepsTheOutermostBundle() {
        let paths: [pid_t: String] = [
            1: "/Users/x/Tools.app/Google Chrome.app/Contents/MacOS/Google Chrome",
            2: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/1/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper",
            3: "/Users/x/Tools.app/Plain",
        ]
        let ids = [
            "/Users/x/Tools.app/Google Chrome.app": "com.google.Chrome",
            "/Applications/Google Chrome.app": "com.google.Chrome",
            "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/1/Helpers/Google Chrome Helper.app": "com.google.Chrome.helper",
        ]
        func resolve(_ pid: pid_t) -> AutomationSender {
            AutomationSenderResolver.resolve(pid: pid, executablePath: { paths[$0] }, bundleID: { ids[$0] })
        }
        #expect(resolve(1) == .app(bundleID: "com.google.Chrome"))
        #expect(resolve(2) == .app(bundleID: "com.google.Chrome"))
        #expect(resolve(3) == .noApp)
    }

    @Test func browserWebAppsCountAsBrowsers() {
        let detector = BrowserDetector(defaultHandler: { "org.example.Default" })
        #expect(detector.isBrowser(.app(bundleID: "com.apple.Safari.WebApp.3F2B8C1A-0000-4000-8000-123456789ABC")))
        #expect(detector.isBrowser(.app(bundleID: "com.apple.Safari.WebApp")))
        #expect(detector.isBrowser(.app(bundleID: "com.microsoft.edgemac.Canary.app.x")))
        #expect(detector.isBrowser(.app(bundleID: "com.google.Chrome.app.abcdef")))
        #expect(detector.isBrowser(.app(bundleID: "com.microsoft.edgemac.app.x")))
        #expect(detector.isBrowser(.app(bundleID: "com.brave.Browser.app.x")))
        #expect(detector.isBrowser(.app(bundleID: "COM.GOOGLE.CHROME.APP.abc")))
        #expect(detector.isBrowser(.app(bundleID: "org.example.Default.app.shim")))
        #expect(!detector.isBrowser(.app(bundleID: "com.google.Chromeish")))
        #expect(!detector.isBrowser(.app(bundleID: "com.google.Chromeish.app.x")))
        #expect(!detector.isBrowser(.app(bundleID: "com.apple.SafariFoo")))
        #expect(!detector.isBrowser(.app(bundleID: "org.example.Defaultish.app.x")))
        #expect(!BrowserDetector(defaultHandler: { nil }).isBrowser(.app(bundleID: ".app.x")))
    }

    @Test func browserDetectionUsesTheDefaultHandlerAndTheKnownList() {
        let detector = BrowserDetector(defaultHandler: { "org.example.Default" })
        #expect(detector.isBrowser(.app(bundleID: "org.example.Default")))
        #expect(detector.isBrowser(.app(bundleID: "com.google.Chrome")))
        #expect(detector.isBrowser(.app(bundleID: "company.thebrowser.Browser")))
        #expect(!detector.isBrowser(.app(bundleID: "com.raycast.macos")))
        #expect(!detector.isBrowser(terminal))
        #expect(!detector.isBrowser(.noApp))
        #expect(!detector.isBrowser(.unknown))
        #expect(!BrowserDetector(defaultHandler: { nil }).isBrowser(.unknown))
    }

    @Test func parsesEveryVerb() {
        let expected: [String: AutomationCommand] = [
            "start": .start, "stop": .stop, "toggle": .toggle, "cancel": .cancel,
            "copy-last": .copyLast, "paste-last": .pasteLast, "open": .open(.settings),
        ]
        #expect(Set(expected.keys) == Set(AutomationCommand.verbs))
        for (verb, command) in expected {
            #expect(AutomationURL.parse(url("mouthtype://\(verb)")) == .success(command))
            #expect(command.verb == verb)
        }
    }

    @Test func everyVerbReachesExactlyOneAction() {
        for verb in AutomationCommand.verbs {
            let recorder = Recorder()
            let router = AutomationRouter(actions: recorder.actions, isEnabled: { true }, isBrowser: { _ in false })
            let outcome = router.handle(url("mouthtype://\(verb)"), sender: terminal)
            guard case .performed = outcome else {
                Issue.record("\(verb) was not performed")
                continue
            }
            #expect(recorder.calls.count == 1, "\(verb): \(recorder.calls)")
        }
        // And no two verbs share an action.
        var seen = Set<String>()
        for verb in AutomationCommand.verbs {
            let recorder = Recorder()
            AutomationRouter(actions: recorder.actions, isEnabled: { true }, isBrowser: { _ in false }).handle(url("mouthtype://\(verb)"), sender: terminal)
            let name = recorder.calls[0].split(separator: ":").first.map(String.init) ?? ""
            #expect(seen.insert(name).inserted, "\(verb) shares an action")
        }
    }

    @Test func openTakesAPageByName() {
        for page in AutomationPage.allCases {
            #expect(AutomationURL.parse(url("mouthtype://open?page=\(page.rawValue)")) == .success(.open(page)))
        }
        #expect(AutomationURL.parse(url("mouthtype://open?page=Appearance")) == .success(.open(.appearance)))
        for (name, page) in [("dictionary", AutomationPage.spellings), ("transforms", .phrases), ("Style", .writing), ("health", .diagnostics)] {
            #expect(AutomationURL.parse(url("mouthtype://open?page=\(name)")) == .success(.open(page)))
        }
        #expect(AutomationURL.parse(url("mouthtype://open?page=nope")) == .failure(.unknownPage("nope")))
    }

    @Test func rejectsUnknownAndMalformedURLs() {
        #expect(AutomationURL.parse(url("mouthtype://format-disk")) == .failure(.unknownVerb("format-disk")))
        #expect(AutomationURL.parse(url("mouthtype://")) == .failure(.unknownVerb("")))
        #expect(AutomationURL.parse(url("mouthtype://start/extra")) == .failure(.unexpectedPath))
        #expect(AutomationURL.parse(url("https://start")) == .failure(.wrongScheme))
    }

    @Test func rejectedURLsHaveNoSideEffects() {
        let recorder = Recorder()
        let router = AutomationRouter(actions: recorder.actions, isEnabled: { true })
        #expect(router.handle(url("mouthtype://reboot"), sender: terminal) == .rejected(.unknownVerb("reboot")))
        #expect(router.handle(url("mouthtype://open?page=nope"), sender: terminal) == .rejected(.unknownPage("nope")))
        #expect(recorder.calls.isEmpty)
    }

    @Test func recordingAndInsertingVerbsNeedTheOptIn() {
        let recorder = Recorder()
        let router = AutomationRouter(actions: recorder.actions, isEnabled: { false })
        for verb in ["start", "stop", "toggle", "cancel", "copy-last", "paste-last"] {
            guard case .disabled = router.handle(url("mouthtype://\(verb)"), sender: terminal) else {
                Issue.record("\(verb) ran while disabled")
                continue
            }
        }
        #expect(recorder.calls.isEmpty)
        #expect(router.handle(url("mouthtype://open?page=general"), sender: terminal) == .performed(.open(.general)))
        #expect(recorder.calls == ["open:general"])
    }

    @Test func optInComesFromDefaults() {
        let suite = TestDefaults.name("AutomationRouterTests")
        let defaults = TestDefaults.suite(suite)!
        let recorder = Recorder()
        let router = AutomationRouter(actions: recorder.actions, defaults: defaults)
        #expect(router.handle(url("mouthtype://toggle"), sender: terminal) == .disabled(.toggle))
        defaults.set(true, forKey: AutomationRouter.enabledKey)
        #expect(router.handle(url("mouthtype://toggle"), sender: terminal) == .performed(.toggle))
        #expect(recorder.calls == ["toggle"])
    }

    @Test func everyOpenPageRoutesToItsNewHome() {
        let expected: [AutomationPage: SettingsDestination?] = [
            .home: .page(.home), .settings: nil, .stats: .page(.stats), .records: .page(.stats), .spellings: .page(.dictionary),
            .phrases: .page(.transforms), .transcribe: .transcribeFile, .general: .settings(.general), .microphone: .settings(.microphone), .writing: .page(.style),
            .appearance: .page(.appearance), .diagnostics: .settings(.health),
        ]
        #expect(Set(expected.keys) == Set(AutomationPage.allCases))
        for (page, target) in expected {
            #expect(page.destination == target)
        }
    }

    @Test func openByURLGoesThroughSelectSoADraftStillAsks() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-automation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = TestDefaults.name("AutomationOpen")
        let defaults = try #require(TestDefaults.suite(suite))
        defer { try? FileManager.default.removeItem(at: dir) }
        let vocabulary = FileVocabulary(url: dir.appendingPathComponent("dictionary.json"))
        let spellings = SpellingEditor(store: vocabulary)
        var transcribeOpens = 0
        let model = SettingsModel(
            defaults: defaults, spellings: spellings,
            spellingSuggestions: SpellingSuggestionsModel(vocabulary: vocabulary, dismissedURL: dir.appendingPathComponent("dismissed.json")),
            phrases: PhraseEditor(store: FilePhrases(url: dir.appendingPathComponent("phrases.json"))),
            openTranscribeWindow: { transcribeOpens += 1 })
        var asked = 0
        let answer = TestCell(false)
        model.confirmDiscard = { _, _ in
            asked += 1; return answer.value
        }
        let router = AutomationRouter(
            actions: AutomationActions(
                startDictation: {}, stopDictation: {}, toggleDictation: {}, cancelDictation: {}, copyLast: {}, pasteLast: {},
                open: { if let destination = $0.destination { model.open(destination) } }
            ), isEnabled: { false })

        model.page = .dictionary
        spellings.newSpelling()
        spellings.heardInput = "mouth type"
        #expect(router.handle(url("mouthtype://open?page=appearance"), sender: terminal) == .performed(.open(.appearance)))
        #expect(model.page == .dictionary && spellings.isDirty && asked == 1)

        answer.value = true
        router.handle(url("mouthtype://open?page=writing"), sender: terminal)
        #expect(model.page == .style && !spellings.isDirty && asked == 2)

        router.handle(url("mouthtype://open?page=home"), sender: terminal)
        #expect(model.page == .home && asked == 2)

        router.handle(url("mouthtype://open?page=diagnostics"), sender: terminal)
        #expect(model.page == .home && model.settingsOpen && model.modalPage == .health)
        router.handle(url("mouthtype://open?page=records"), sender: terminal)
        #expect(model.page == .stats && !model.settingsOpen)
        router.handle(url("mouthtype://open?page=transcribe"), sender: terminal)
        #expect(model.page == .stats && !model.settingsOpen && transcribeOpens == 1)
    }
}
