import Foundation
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

    /// Safari and an unknown sender are browsers, Terminal isn't.
    func router(_ recorder: Recorder) -> AutomationRouter {
        AutomationRouter(actions: recorder.actions, isEnabled: { true }, isBrowser: { $0 != .app(bundleID: "com.apple.Terminal") })
    }

    @Test func transcriptVerbsAreRefusedFromBrowsersAndUnknownSenders() {
        for verb in ["copy-last", "paste-last"] {
            let command: AutomationCommand = verb == "copy-last" ? .copyLast : .pasteLast
            for sender in [safari, AutomationSender.unknown] {
                let recorder = Recorder()
                #expect(router(recorder).handle(url("mouthtype://\(verb)"), sender: sender) == .refusedFromBrowser(command))
                #expect(recorder.calls.isEmpty, "\(verb) ran for \(sender)")
            }
            let recorder = Recorder()
            #expect(router(recorder).handle(url("mouthtype://\(verb)"), sender: terminal) == .performed(command))
            #expect(recorder.calls == [verb])
        }
    }

    @Test func otherVerbsIgnoreTheSender() {
        for verb in ["start", "stop", "toggle", "cancel", "open"] {
            for sender in [safari, AutomationSender.unknown, terminal] {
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

    @Test func senderResolvesFromPid() {
        let lookup: (pid_t) -> String? = { $0 == 42 ? "com.apple.Terminal" : ($0 == 43 ? "" : nil) }
        #expect(AutomationSenderResolver.resolve(pid: 42, bundleID: lookup) == terminal)
        #expect(AutomationSenderResolver.resolve(pid: 43, bundleID: lookup) == .unknown)
        #expect(AutomationSenderResolver.resolve(pid: 44, bundleID: lookup) == .unknown)
        #expect(AutomationSenderResolver.resolve(pid: 0, bundleID: lookup) == .unknown)
        #expect(AutomationSenderResolver.resolve(pid: nil, bundleID: lookup) == .unknown)
        #expect(AutomationSenderResolver.resolve(event: nil) == .unknown)
    }

    @Test func browserDetectionUsesHandlersAndTheKnownList() {
        let detector = BrowserDetector(defaultHandler: { "org.example.Default" }, registeredHandlers: { ["org.example.Other"] })
        #expect(detector.isBrowser(.app(bundleID: "org.example.Default")))
        #expect(detector.isBrowser(.app(bundleID: "org.example.Other")))
        #expect(detector.isBrowser(.app(bundleID: "com.google.Chrome")))
        #expect(detector.isBrowser(.app(bundleID: "company.thebrowser.Browser")))
        #expect(detector.isBrowser(.unknown))
        #expect(!detector.isBrowser(terminal))
        let none = BrowserDetector(defaultHandler: { nil }, registeredHandlers: { [] })
        #expect(!none.isBrowser(.app(bundleID: "com.raycast.macos")))
        #expect(none.isBrowser(safari))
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
        let suite = "AutomationRouterTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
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
        let suite = "AutomationOpen-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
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
