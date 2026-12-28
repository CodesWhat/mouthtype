import Foundation
import MouthtypeTestSupport
import Testing
import os

@testable import MouthtypeCore
@testable import MouthtypeMac

private let kinds: [SyncKind] = [.appRule, .siteRule, .contextStyle, .contextMember]
private let slack = "com.tinyspeck.slackmacgap"
private let messages = "com.apple.MobileSMS"
private let teams = ["com.microsoft.teams2", "com.microsoft.teams"]
/// One more than instructions are cut to.
private let tooLong = String(repeating: "x", count: CleanupInstructions.maxLength + 1)

private func app(_ bundleID: String) -> SyncID { SyncID(.appRule, bundleID) }
private func site(_ domain: String) -> SyncID { SyncID(.siteRule, domain) }
private func context(_ id: StyleContextID) -> SyncID { SyncID(.contextStyle, id.rawValue) }
private func member(_ key: String) -> SyncID { SyncID(.contextMember, key) }

@MainActor private func styles(_ mac: Mac) -> AppCleanupStyles {
    (try? AppCleanupStyles.load(mac.defaults)) ?? AppCleanupStyles()
}

/// What dictation would do in each app and on each site.
@MainActor private func resolved(_ mac: Mac) -> [String] {
    let styles = styles(mac)
    let apps = [slack, messages, "com.apple.mail", "com.google.Chrome", "ru.keepcoder.Telegram", "test.one", "test.two"] + teams
    let hosts: [String?] = [nil, "linkedin.com", "mail.google.com", "example.com", "docs.example.com", "test.example"]
    return apps.flatMap { app in
        hosts.map { host in
            let tone = styles.resolve(bundleID: app, websiteHost: host, fallback: StyleOptions())
            let level = styles.resolveLevel(bundleID: app, websiteHost: host)
            let notes = styles.resolveInstructions(bundleID: app, websiteHost: host)
            return "\(app) \(host ?? "") \(tone) \(String(describing: level)) \(String(describing: notes))"
        }
    }
}

@MainActor private func builtIn(_ name: String, in context: StyleContextID) throws -> StyleMember {
    try #require(StyleContexts.builtIns(context).first { $0.name == name })
}

/// The two saved documents, byte for byte.
@MainActor private func saved(_ mac: Mac) -> [Data?] {
    [mac.defaults.data(forKey: AppCleanupStyles.preferenceKey), mac.defaults.data(forKey: StyleContexts.preferenceKey)]
}

@MainActor private func save(_ json: String, _ key: String, on mac: Mac) {
    mac.defaults.set(Data(json.utf8), forKey: key)
    mac.model.reloadAppStyles()
}

/// Keeps the order of what's saved.
private final class Recorder: UserDefaults {
    var keys: [String] = []

    override func set(_ value: Any?, forKey key: String) {
        keys.append(key)
        super.set(value, forKey: key)
    }
}

/// An edit made on the Style page.
enum StyleEdit: CaseIterable, Sendable {
    case rule, context
}

@MainActor private func make(_ edit: StyleEdit, on mac: Mac) {
    switch edit {
    case .rule: mac.model.setAppStyle(bundleID: "test.new", appName: "New", tone: .casual)
    case .context: mac.model.setContextLevel(.email, .medium)
    }
    #expect(mac.model.appStylesError == nil)
}

/// What `sharingEverything` set up, and what was saved on top of it.
@MainActor private func expectEverythingAnd(_ edit: StyleEdit, on macs: [Mac]) {
    for mac in macs {
        let styles = styles(mac)
        #expect(Set(styles.entries.map(\.bundleID)) == (edit == .rule ? ["test.one", "test.new"] : ["test.one"]))
        #expect(styles.websites.map(\.domain).contains("example.com"))
        #expect(styles.contexts.level(.work) == .off && styles.contexts.level(.email) == (edit == .context ? .medium : nil))
        #expect(styles.contexts.context(bundleID: slack) == nil && styles.contexts.context(host: "test.example") == .work)
    }
}

struct RuleParts: Sendable {
    var tone: StylePreset?
    var level: CleanupLevel?
    var notes: String?
}

@MainActor @Suite(.serialized) struct StyleSyncTests {
    private let cloud = Cloud()
    private let clock = Clock()

    private func mac() throws -> Mac { try Mac(cloud, clock) }

    private func styleRecords() async -> [SyncID: SyncRecord] { await cloud.records.filter { kinds.contains($0.key.kind) } }

    private func value(_ id: SyncID) async -> String? {
        await cloud.records[id]?.value.map { String(decoding: $0.bytes, as: UTF8.self) }
    }

    /// Nothing more is applied or sent, and every Mac resolves the same.
    private func expectSettled(_ macs: Mac...) async throws {
        let records = await cloud.records, sends = await cloud.sends
        for mac in macs {
            let before = saved(mac)
            #expect(try await mac.sync() == SyncReport())
            #expect(saved(mac) == before)
        }
        #expect(await cloud.records == records)
        #expect(await cloud.sends == sends)
        for mac in macs { #expect(resolved(mac) == resolved(macs[0])) }
    }

    @Test func everyKindIsAddedChangedAndDeletedBothWays() async throws {
        let a = try mac(), b = try mac()
        try await syncAll(a, b)
        #expect(await styleRecords().isEmpty)
        for (from, to) in [(a, b), (b, a)] {
            let model = from.model
            model.setAppStyle(bundleID: "test.one", appName: "One", tone: .formal)
            model.addWebsiteRule(domain: "example.com", tone: .casual, level: .medium)
            model.setContextTone(.email, .veryCasual)
            model.setContextLevel(.work, .off)
            model.addContextApp(.work, bundleID: "test.two", appName: "Two")
            model.addContextSite(.personal, domain: "test.example")
            model.removeContextMember(try builtIn("Slack", in: .work), from: .work)
            try await syncAll(from, to)
            var there = styles(to)
            #expect(there.entries.map(\.bundleID) == ["test.one"] && there.websites.map(\.domain) == ["example.com"])
            #expect(there.contexts == styles(from).contexts && there.contexts.context(bundleID: slack) == nil)
            #expect(await value(member("removed:work:key:\(slack)")) == "{}")
            #expect(await value(member("app:test.two")) == "{\"appName\":\"Two\",\"context\":\"work\"}")
            #expect(await value(app("test.one")) == "{\"appName\":\"One\",\"capitalisation\":\"sentence\",\"endingPunctuation\":\"keep\"}")
            try await expectSettled(from, to)

            model.setAppCleanupLevel(bundleID: "test.one", appName: "One", level: .light)
            model.setWebsiteStyle(domain: "example.com", tone: .excited)
            model.setContextTone(.email, .casual)
            model.setContextLevel(.work, .light)
            try await syncAll(from, to)
            there = styles(to)
            #expect(there == styles(from))
            try await expectSettled(from, to)

            model.removeAppStyle(bundleID: "test.one")
            model.removeWebsiteStyle(domain: "example.com")
            model.setContextTone(.email, .formal)
            model.setContextLevel(.work, nil)
            model.removeContextMember(StyleMember(kind: .app, name: "Two", keys: ["test.two"], isBuiltIn: false), from: .work)
            model.removeContextMember(StyleMember(kind: .site, name: "test.example", keys: ["test.example"], isBuiltIn: false), from: .personal)
            model.updateAppStyles { $0.contexts.addApp(.work, bundleID: slack, appName: "Slack") }
            try await syncAll(from, to)
            there = styles(to)
            #expect(there.entries.isEmpty && there.websites.isEmpty && there.contexts.isDefault)
            #expect(await value(context(.email)) == "{}")
            #expect(await styleRecords()[member("removed:work:key:\(slack)")]?.value == nil)
            try await expectSettled(from, to)
        }
    }

    @Test func threeMacsSettle() async throws {
        let a = try mac(), b = try mac(), c = try mac()
        a.model.setAppStyle(bundleID: "test.one", appName: "One", tone: .formal)
        b.model.addContextApp(.email, bundleID: "test.two", appName: "Two")
        c.model.addWebsiteRule(domain: "example.com", tone: .casual, level: nil)
        try await syncAll(a, b, c)
        #expect(styles(a) == styles(b) && styles(b) == styles(c))
        #expect(styles(a).entries.count == 1 && styles(a).websites.count == 1)
        try await expectSettled(a, b, c)
    }

    @Test func theLaterOfTwoEditsIsKept() async throws {
        let a = try mac(), b = try mac()
        a.model.setAppStyle(bundleID: "test.one", appName: "One", tone: .formal)
        try await syncAll(a, b)
        a.model.setAppStyle(bundleID: "test.one", appName: "One", tone: .casual)
        try await a.runner.notice()
        b.model.setAppStyle(bundleID: "test.one", appName: "One", tone: .excited)
        try await syncAll(b, a)
        #expect(styles(a).entries.first?.style == StylePreset.excited.options)
        try await expectSettled(a, b)
    }

    @Test(arguments: [true, false]) func anEditBeatsADelete(_ isDeleteFirst: Bool) async throws {
        let a = try mac(), b = try mac()
        a.model.setAppStyle(bundleID: "test.one", appName: "One", tone: .formal)
        a.model.addContextSite(.work, domain: "test.example")
        try await syncAll(a, b)
        a.model.removeAppStyle(bundleID: "test.one")
        b.model.setAppCleanupLevel(bundleID: "test.one", appName: "One", level: .medium)
        try await syncAll(isDeleteFirst ? a : b, isDeleteFirst ? b : a)
        #expect(styles(a).entries.first?.level == .medium)
        try await expectSettled(a, b)
    }

    @Test func oneAppPutInTwoContextsEndsInOne() async throws {
        let a = try mac(), b = try mac()
        try await syncAll(a, b)
        a.model.addContextApp(.work, bundleID: "test.one", appName: "One")
        a.model.addContextApp(.work, bundleID: messages, appName: "Messages")
        try await a.runner.notice()
        b.model.addContextApp(.email, bundleID: "test.one", appName: "One")
        b.model.addContextApp(.email, bundleID: messages, appName: "Messages")
        try await syncAll(a, b)
        for mac in [a, b] {
            let contexts = styles(mac).contexts
            #expect(contexts.context(bundleID: "test.one") == .email && contexts.context(bundleID: messages) == .email)
            #expect(contexts.members(.work).allSatisfy { !$0.keys.contains("test.one") && !$0.keys.contains(messages) })
        }
        try await expectSettled(a, b)
    }

    @Test func aBuiltInWithTwoIDsLosesOneOnEachMac() async throws {
        let a = try mac(), b = try mac()
        try await syncAll(a, b)
        let both = try builtIn("Microsoft Teams", in: .work)
        a.model.removeContextMember(both, bundleIDs: [teams[0]], from: .work)
        b.model.removeContextMember(both, bundleIDs: [teams[1]], from: .work)
        try await syncAll(a, b)
        for mac in [a, b] { #expect(teams.allSatisfy { styles(mac).contexts.context(bundleID: $0) == nil }) }
        try await expectSettled(a, b)
        // With both gone the app holds one mark for the whole of it, so putting it back brings both.
        #expect(styles(a).contexts.config(.work).removed == ["app:\(teams[0])"])
        a.model.updateAppStyles { $0.contexts.addApp(.work, bundleID: teams[0], appName: "Microsoft Teams") }
        try await syncAll(a, b)
        #expect(teams.allSatisfy { styles(b).contexts.context(bundleID: $0) == .work })
        try await expectSettled(a, b)
    }

    @Test(arguments: [
        ("cleanupAppStyles", "not json"),
        ("cleanupAppStyles", "{\"version\":2,\"entries\":[]}"),
        ("cleanupAppStyles", "{\"version\":1,\"entries\":[],\"order\":1}"),
        ("cleanupAppStyles", "{\"version\":1,\"entries\":[{\"bundleID\":\"test.one\",\"appName\":\"One\",\"cleanupLevel\":\"heavy\"}]}"),
        ("cleanupAppStyles", "{\"version\":1,\"entries\":[{\"bundleID\":\"test.one\",\"appName\":\"One\",\"cleanupLevel\":\"off\",\"emoji\":true}]}"),
        ("cleanupAppStyles", "{\"version\":1,\"entries\":[],\"websites\":[{\"domain\":\"example.com\",\"cleanupLevel\":\"off\",\"emoji\":true}]}"),
        ("styleContexts", "not json"),
        ("styleContexts", "{\"version\":2,\"contexts\":{}}"),
        ("styleContexts", "{\"version\":1,\"contexts\":{},\"order\":1}"),
        ("styleContexts", "{\"version\":1,\"contexts\":{\"games\":{\"removed\":[],\"apps\":[],\"sites\":[]}}}"),
        ("styleContexts", "{\"version\":1,\"contexts\":{\"work\":{\"tone\":\"loud\",\"removed\":[],\"apps\":[],\"sites\":[]}}}"),
        ("styleContexts", "{\"version\":1,\"contexts\":{\"work\":{\"level\":\"heavy\",\"removed\":[],\"apps\":[],\"sites\":[]}}}"),
        ("styleContexts", "{\"version\":1,\"contexts\":{\"work\":{\"emoji\":true,\"removed\":[],\"apps\":[],\"sites\":[]}}}"),
        ("styleContexts", "{\"version\":1,\"contexts\":{\"work\":{\"removed\":[],\"apps\":[{\"bundleID\":\"a.b\",\"appName\":\"B\",\"icon\":1}],\"sites\":[]}}}"),
        ("styleContexts", "{\"version\":1,\"contexts\":{\"other\":{\"removed\":[],\"apps\":[],\"sites\":[\"example.com\"]}}}"),
        ("cleanupAppStyles", "{\"version\":1,\"entries\":[{\"bundleID\":\"test.one\",\"appName\":\"One\",\"instructions\":\"\(tooLong)\"}]}"),
        ("cleanupAppStyles", "{\"version\":1,\"entries\":[],\"websites\":[{\"domain\":\"example.com\",\"instructions\":\"\(tooLong)\"}]}"),
        ("cleanupAppStyles", "{\"version\":1,\"entries\":[{\"bundleID\":\"test.one\",\"appName\":\"One\",\"instructions\":\" x \"}]}"),
        ("cleanupAppStyles", "{\"version\":1,\"entries\":[{\"bundleID\":\"test.one\",\"appName\":\"One\",\"cleanupLevel\":\"off\",\"instructions\":\" \"}]}"),
        ("cleanupAppStyles", "{\"version\":1,\"entries\":[],\"websites\":[{\"domain\":\"Example.com\",\"cleanupLevel\":\"off\"}]}"),
        (
            "cleanupAppStyles",
            "{\"version\":1,\"entries\":[{\"bundleID\":\"test.one\",\"appName\":\"One\",\"cleanupLevel\":\"off\"},{\"bundleID\":\"test.one\",\"appName\":\"One\",\"cleanupLevel\":\"off\"}]}"
        ),
        ("styleContexts", "{\"version\":1,\"contexts\":{\"work\":{\"removed\":[],\"apps\":[],\"sites\":[\"Example.com\"]}}}"),
    ])
    func damagedRulesOrContextsLeaveAllFourKindsAlone(_ key: String, _ json: String) async throws {
        let a = try mac(), b = try mac()
        a.model.setAppStyle(bundleID: "test.one", appName: "One", tone: .formal)
        a.model.addContextSite(.work, domain: "test.example")
        a.model.setContextLevel(.email, .off)
        try await syncAll(a, b)
        let records = await styleRecords()
        save(json, key, on: a)
        a.model.setFillers(false)
        b.model.setAppStyle(bundleID: "test.two", appName: "Two", tone: .casual)
        try await b.sync()
        let report = try await a.sync()
        #expect(report.held == Dictionary(uniqueKeysWithValues: kinds.map { ($0, SyncHold.unreadable) }))
        #expect(a.defaults.data(forKey: key) == Data(json.utf8))
        #expect(a.memory?.entries.filter { kinds.contains($0.key.kind) }.allSatisfy { $0.value.record.value != nil } == true)
        #expect(await styleRecords().filter { records[$0.key] != nil } == records)
        try await b.sync()
        #expect(!CleanupSettings.load(b.defaults).fillers)
    }

    @Test func contextsWithNoRulesDocumentAreRead() async throws {
        let a = try mac()
        save("{\"version\":1,\"contexts\":{\"work\":{\"level\":\"off\",\"removed\":[],\"apps\":[],\"sites\":[]}}}", StyleContexts.preferenceKey, on: a)
        try await a.sync()
        #expect(await value(context(.work)) == "{\"level\":\"off\"}")
    }

    @Test(arguments: [
        (SyncID(.appRule, "test.new"), "{\"appName\":\"New\",\"cleanupLevel\":\"off\",\"emoji\":true}"),
        (SyncID(.appRule, "test.new"), "{\"appName\":\"New\",\"level\":\"heavy\"}"),
        (SyncID(.appRule, "test.new"), "{\"appName\":\"New\",\"level\":\"off\",\"excited\":true}"),
        (SyncID(.appRule, "test.new"), "{\"appName\":\"New\",\"level\":\"off\",\"instructions\":\"<b>\"}"),
        (SyncID(.siteRule, "Example.com"), "{\"level\":\"off\"}"),
        (SyncID(.siteRule, "example.com"), "{\"appName\":\"New\",\"level\":\"off\"}"),
        (SyncID(.contextStyle, "games"), "{\"level\":\"off\"}"),
        (SyncID(.contextStyle, "work"), "{\"tone\":\"loud\"}"),
        (SyncID(.contextStyle, "other"), "{\"tone\":\"formal\"}"),
        (SyncID(.contextMember, "app:test.new"), "{\"appName\":\"New\",\"context\":\"other\"}"),
        (SyncID(.contextMember, "app:test.new"), "{\"context\":\"work\"}"),
        (SyncID(.contextMember, "site:test.example"), "{\"context\":\"games\"}"),
        (SyncID(.contextMember, "site:Test.example"), "{\"context\":\"work\"}"),
        (SyncID(.contextMember, "removed:games:app:test.new"), "{}"),
        (SyncID(.contextMember, "window:test.new"), "{}"),
    ])
    func aRecordThisVersionCantKeepIsLeftOutAndStays(_ id: SyncID, _ json: String) async throws {
        let a = try mac()
        try await a.sync()
        await cloud.put(newer(json), at: id)
        await cloud.put(newer("{\"appName\":\"Good\",\"level\":\"off\"}"), at: app("test.good"))
        for _ in 0..<2 {
            let report = try await a.sync()
            #expect(report.refused == [id])
        }
        #expect(styles(a).entries.map(\.bundleID) == ["test.good"] && styles(a).contexts.isDefault)
        #expect(await value(id) == json)
    }

    @Test func aDeleteForAContextStyleChangesNothing() {
        var styles = AppCleanupStyles()
        styles.contexts.setTone(.work, .formal)
        styles.contexts.setLevel(.work, .off)
        #expect(StyleSync.applying([SyncWrite(id: context(.work), value: nil)], to: styles) == styles)
    }

    @Test func instructionsLevelsAndExcitedArrive() async throws {
        let a = try mac(), b = try mac()
        a.model.setAppInstructions(bundleIDs: ["test.one"], appName: "Caf\u{65}\u{301}", instructions: "Sign off with Cafe\u{301}")
        a.model.setWebsiteCleanupLevel(domain: "example.com", level: .medium)
        a.model.setWebsiteStyle(domain: "test.example", tone: .excited)
        a.model.setWebsiteInstructions(domain: "example.com", instructions: "Keep it Cafe\u{301}")
        try await syncAll(a, b)
        let expected = "{\"appName\":\"Caf\u{E9}\",\"instructions\":\"Sign off with Caf\u{E9}\"}"
        #expect(await cloud.records[app("test.one")]?.value?.bytes == Data(expected.utf8))
        let website = "{\"instructions\":\"Keep it Caf\u{E9}\",\"level\":\"medium\"}"
        #expect(await cloud.records[site("example.com")]?.value?.bytes == Data(website.utf8))
        #expect(styles(b).websiteRule(domain: "example.com")?.instructions == "Keep it Caf\u{E9}")
        #expect(styles(b).resolveInstructions(bundleID: "com.google.Chrome", websiteHost: "example.com") == "Keep it Caf\u{E9}")
        #expect(styles(b).websiteRule(domain: "test.example")?.style?.excited == true)
        try await expectSettled(a, b)
    }

    /// An app bundle whose display name is empty is added with that name.
    @Test func anAppWithAnEmptyNameArrives() async throws {
        let a = try mac(), b = try mac()
        let contents = TestScratch.folder("style-sync").appending(path: "Empty.app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": "test.empty", "CFBundleDisplayName": ""]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appending(path: "Info.plist"))
        a.model.addApplication(at: contents.deletingLastPathComponent(), to: .work)
        #expect(styles(a).contexts.config(.work).apps == [StyleContextConfig.AddedApp(bundleID: "test.empty", appName: "")])
        try await syncAll(a, b)
        #expect(await value(member("app:test.empty")) == "{\"appName\":\"\",\"context\":\"work\"}")
        #expect(styles(b).contexts == styles(a).contexts)
        try await expectSettled(a, b)
    }

    @Test(arguments: ["Cafe\u{301}", "Caf\u{E9}"]) func eitherAccentSpellingIsRead(_ text: String) async throws {
        let a = try mac()
        // Saved before there were website rules, so with no list of them.
        let json = "{\"version\":1,\"entries\":[{\"bundleID\":\"test.one\",\"appName\":\"\(text)\",\"instructions\":\"\(text)\"}]}"
        save(json, AppCleanupStyles.preferenceKey, on: a)
        #expect(try await a.sync().held.isEmpty)
        let expected = "{\"appName\":\"Caf\u{E9}\",\"instructions\":\"Caf\u{E9}\"}"
        #expect(await cloud.records[app("test.one")]?.value?.bytes == Data(expected.utf8))
    }

    @Test func rulesMadeThroughEverySetterAreRead() async throws {
        let a = try mac(), b = try mac()
        let model = a.model
        let messy = " <Sign\n\toff>  " + String(repeating: "Cafe\u{301} ", count: 120)
        model.setAppStyle(bundleID: " test.one ", appName: " One ", tone: .excited)
        model.setAppCleanupLevel(bundleID: "test.two", appName: "Two", level: .medium)
        model.setAppStyle(bundleIDs: ["test.three", "test.four"], appName: "Three", tone: .formal)
        model.setAppCleanupLevel(bundleIDs: ["test.five", "test.six"], appName: "Five", level: .off)
        model.setAppInstructions(bundleIDs: ["test.one", "test.seven"], appName: "Seven", instructions: messy)
        model.setWebsiteStyle(domain: " Example.COM. ", tone: .casual)
        model.addWebsiteRule(domain: "Add.Example.com", tone: .formal, level: .light)
        model.setWebsiteCleanupLevel(domain: "LEVEL.example.com", level: .medium)
        model.setWebsiteInstructions(domain: "Notes.Example.com", instructions: messy)
        let application = TestScratch.folder("style-sync").appending(path: "Named.app/Contents")
        try FileManager.default.createDirectory(at: application, withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": "test.named", "CFBundleDisplayName": " Named "]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: application.appending(path: "Info.plist"))
        model.addApplication(at: application.deletingLastPathComponent())
        // Adding to a list rewrites a rule on the same app or site.
        model.addContextApp(.work, bundleID: "test.one", appName: "One")
        model.addContextSite(.work, domain: "Notes.Example.com")
        #expect(model.appStylesError == nil)
        #expect(styles(a).entries.count == 8 && styles(a).websites.count == 4)
        #expect(StyleSync.read(a.defaults) == styles(a))
        try await syncAll(a, b)
        #expect(StyleSync.records(styles(b)) == StyleSync.records(styles(a)))
        try await expectSettled(a, b)
    }

    /// Two Macs with an app rule, a site rule, a Work level, Slack taken out of Work and a site added to it.
    private func sharingEverything() async throws -> (Mac, Mac) {
        let a = try mac(), b = try mac()
        a.model.setAppStyle(bundleID: "test.one", appName: "One", tone: .formal)
        a.model.addWebsiteRule(domain: "example.com", tone: .casual, level: nil)
        a.model.setContextLevel(.work, .off)
        a.model.removeContextMember(try builtIn("Slack", in: .work), from: .work)
        a.model.addContextSite(.work, domain: "test.example")
        try await syncAll(a, b)
        return (a, b)
    }

    private func expectEverything(_ a: Mac, _ b: Mac, _ before: AppCleanupStyles) async throws {
        try await syncAll(a, b)
        #expect(styles(a) == before && styles(b) == before)
        #expect(await styleRecords().values.allSatisfy { $0.value != nil })
        try await expectSettled(a, b)
    }

    @Test(arguments: [["cleanupAppStyles"], ["styleContexts"], ["cleanupAppStyles", "styleContexts"]])
    func aLostDocumentIsPutBack(_ keys: [String]) async throws {
        let (a, b) = try await sharingEverything()
        let before = styles(a)
        for key in keys { a.defaults.removeObject(forKey: key) }
        try await a.sync()
        #expect(styles(a) == before)
        try await expectEverything(a, b, before)
    }

    @Test func aLostWebsitesListIsPutBack() async throws {
        let (a, b) = try await sharingEverything()
        let before = styles(a)
        let rule = "{\"bundleID\":\"test.one\",\"appName\":\"One\",\"capitalisation\":\"sentence\",\"endingPunctuation\":\"keep\"}"
        save("{\"version\":1,\"entries\":[\(rule)]}", AppCleanupStyles.preferenceKey, on: a)
        try await a.sync()
        #expect(styles(a) == before)
        try await expectEverything(a, b, before)
    }

    @Test func emptyListsAreDeletes() async throws {
        let (a, b) = try await sharingEverything()
        a.model.removeAppStyle(bundleID: "test.one")
        a.model.removeWebsiteStyle(domain: "example.com")
        a.model.updateAppStyles { $0.contexts = StyleContexts() }
        try await syncAll(a, b)
        #expect(styles(a) == AppCleanupStyles() && styles(b) == AppCleanupStyles())
        try await expectSettled(a, b)
    }

    /// Only a context is planned to be written, so the rules that go wouldn't otherwise be looked at.
    @Test(arguments: ["cleanupAppStyles", "styleContexts"]) func aDocumentLostBetweenThePlanAndTheWriteIsPutBack(_ key: String) async throws {
        let (a, b) = try await sharingEverything()
        if key == "cleanupAppStyles" { a.model.setContextLevel(.email, .medium) } else { a.model.setAppStyle(bundleID: "test.two", appName: "Two", tone: .casual) }
        try await a.sync()
        b.hooks.on(.beforeWrite) { b.defaults.removeObject(forKey: key) }
        try await b.sync()
        #expect(styles(b) == styles(a))
        try await expectEverything(a, b, styles(a))
    }

    @Test func whatCannotAllBePutBackIsLeftAlone() async throws {
        let (a, b) = try await sharingEverything()
        let records = await styleRecords()
        try a.remember(newer("{\"appName\":\"Bad\",\"level\":\"heavy\"}"), at: app("test.bad"))
        a.defaults.removeObject(forKey: AppCleanupStyles.preferenceKey)
        let report = try await a.sync()
        #expect(report.held == Dictionary(uniqueKeysWithValues: kinds.map { ($0, SyncHold.unreadable) }))
        #expect(a.defaults.data(forKey: AppCleanupStyles.preferenceKey) == nil)
        try await b.sync()
        #expect(await styleRecords() == records)
    }

    @Test func aRuleEditLeavesDamagedContextsAsTheyAre() async throws {
        let (a, b) = try await sharingEverything()
        let records = await styleRecords(), shared = styles(b)
        save("not json", StyleContexts.preferenceKey, on: a)
        a.model.setAppStyle(bundleID: "test.one", appName: "One", tone: .casual)
        #expect(a.defaults.data(forKey: StyleContexts.preferenceKey) == Data("not json".utf8))
        let report = try await a.sync()
        #expect(report.held == Dictionary(uniqueKeysWithValues: kinds.map { ($0, SyncHold.unreadable) }))
        try await b.sync()
        #expect(await styleRecords() == records)
        #expect(styles(b) == shared)
    }

    @Test func contextsPutBackToDefaultAreSavedAsEmptyAndTransferAsNone() async throws {
        let a = try mac(), b = try mac()
        a.model.setContextLevel(.work, .off)
        a.model.setContextLevel(.work, nil)
        #expect(a.defaults.data(forKey: StyleContexts.preferenceKey).map { String(decoding: $0, as: UTF8.self) }?.contains("\"contexts\":{}") == true)
        let setting = try #require(PortableSettings.named("style.contexts"))
        #expect(setting.read(a.defaults) == setting.read(b.defaults))
        b.model.setContextLevel(.work, .off)
        let none = try #require(setting.read(a.defaults)), some = try #require(setting.read(b.defaults))
        #expect(setting.apply(some, a.model) == nil && styles(a).contexts.level(.work) == .off)
        #expect(setting.apply(none, a.model) == nil && styles(a).contexts.isDefault)
    }

    @Test func aBuiltInAppLeftPartlyOutOnEachSideKeepsBothChoices() async throws {
        let a = try mac(), b = try mac()
        try await syncAll(a, b)
        let both = try builtIn("Microsoft Teams", in: .work)
        a.model.removeContextMember(both, bundleIDs: [teams[0]], from: .work)
        try await syncAll(a, b)
        a.model.removeContextMember(both, bundleIDs: [teams[1]], from: .work)
        b.model.updateAppStyles { $0.contexts.addApp(.work, bundleID: teams[0], appName: "Microsoft Teams") }
        try await a.runner.notice()
        try await b.runner.notice()
        try await syncAll(a, b)
        for mac in [a, b] {
            #expect(styles(mac).contexts.context(bundleID: teams[0]) == .work && styles(mac).contexts.context(bundleID: teams[1]) == nil)
        }
        try await expectSettled(a, b)
    }

    @Test func contextsWithNoRulesDocumentResolveTheSameOnBothMacs() async throws {
        let a = try mac(), b = try mac()
        save("{\"version\":1,\"contexts\":{\"work\":{\"tone\":\"formal\",\"removed\":[],\"apps\":[],\"sites\":[]}}}", StyleContexts.preferenceKey, on: a)
        try await syncAll(a, b)
        for mac in [a, b] { #expect(styles(mac).resolve(bundleID: slack, fallback: StyleOptions()) == StylePreset.formal.options) }
        try await expectSettled(a, b)
    }

    /// The rule is new to this Mac, so its rules read the same after they're erased.
    @Test func aRuleEditedAfterPreferencesAreErasedBeforeAWriteIsKept() async throws {
        let a = try mac(), b = try mac()
        try await syncAll(a, b)
        a.model.setAppStyle(bundleID: "test.one", appName: "One", tone: .formal)
        try await a.sync()
        b.hooks.on(.beforeWrite) { b.erasePreferences() }
        try await b.sync()
        b.model.setAppStyle(bundleID: "test.one", appName: "One", tone: .excited)
        try await syncAll(b, a)
        for mac in [a, b] { #expect(styles(mac).entries.map(\.style) == [StylePreset.excited.options]) }
        try await expectSettled(a, b)
    }

    /// On its first sync, memory doesn't yet hold what already matches iCloud.
    @Test(arguments: ["cleanupAppStyles", "styleContexts"]) func aDocumentLostDuringAFirstSyncSendsNoDefaults(_ key: String) async throws {
        let a = try mac(), b = try mac()
        for mac in [a, b] {
            mac.model.setAppStyle(bundleID: "test.one", appName: "One", tone: .formal)
            mac.model.setContextLevel(.email, .off)
        }
        a.model.setContextLevel(.work, .medium)
        try await a.sync()
        let records = await styleRecords()
        b.hooks.on(.beforeWrite) { b.defaults.removeObject(forKey: key) }
        try await b.sync()
        try await syncAll(a, b)
        #expect(await styleRecords() == records)
        for mac in [a, b] {
            let styles = styles(mac)
            #expect(styles.entries.map(\.bundleID) == ["test.one"])
            #expect(styles.contexts.level(.email) == .off && styles.contexts.level(.work) == .medium)
        }
        try await expectSettled(a, b)
    }

    @Test func anAppMovedAwayWithOneIDAlreadyOutComesBackTheSameOnBothMacs() async throws {
        let a = try mac(), b = try mac()
        try await syncAll(a, b)
        a.model.removeContextMember(try builtIn("Microsoft Teams", in: .work), bundleIDs: [teams[1]], from: .work)
        a.model.addContextApp(.personal, bundleID: teams[0], appName: "Microsoft Teams")
        try await syncAll(a, b)
        #expect(styles(a).contexts == styles(b).contexts)
        a.model.addContextApp(.work, bundleID: teams[0], appName: "Microsoft Teams")
        try await syncAll(a, b)
        for mac in [a, b] { #expect(teams.allSatisfy { styles(mac).contexts.context(bundleID: $0) == .work }) }
        try await expectSettled(a, b)
    }

    /// One Mac restores Telegram while the other, not yet knowing, has put one of its IDs in Work.
    @Test(arguments: [true, false]) func aRestoreThatArrivesLeavesASiblingListedElsewhereOut(_ isRestoreFirst: Bool) async throws {
        let ids = ["ru.keepcoder.Telegram", "com.tdesktop.Telegram"]
        let a = try mac(), b = try mac()
        try await syncAll(a, b)
        a.model.removeContextMember(try builtIn("Telegram", in: .personal), from: .personal)
        try await syncAll(a, b)
        a.model.addContextApp(.personal, bundleID: ids[1], appName: "Telegram")
        b.model.addContextApp(.work, bundleID: ids[0], appName: "Telegram")
        try await a.runner.notice()
        try await b.runner.notice()
        try await syncAll(isRestoreFirst ? a : b, isRestoreFirst ? b : a)
        try await syncAll(a, b)
        for mac in [a, b] {
            let contexts = styles(mac).contexts
            #expect(contexts.config(.personal).removed == ["key:\(ids[0])"])
            #expect(contexts.context(bundleID: ids[0]) == .work && contexts.context(bundleID: ids[1]) == .personal)
        }
        try await expectSettled(a, b)
    }

    @Test func manyDeletesAreHeld() async throws {
        let a = try mac(), b = try mac()
        for index in 0..<12 { a.model.setAppStyle(bundleID: "test.\(index)", appName: "App \(index)", tone: .formal) }
        try await syncAll(a, b)
        a.model.removeAppStyles(bundleIDs: (0..<12).map { "test.\($0)" })
        let held = try await a.sync().held
        guard case .manyDeletes(let ids) = held[.appRule] else {
            Issue.record("\(held)")
            return
        }
        try await b.sync()
        #expect(ids.count == 12 && styles(b).entries.count == 12)
        _ = try await a.runner.sync(approved: Set(ids))
        try await b.sync()
        #expect(styles(b).entries.isEmpty)
        try await expectSettled(a, b)
    }

    @Test func erasedPreferencesDeleteNothingElsewhere() async throws {
        let a = try mac(), b = try mac()
        a.model.setAppStyle(bundleID: "test.one", appName: "One", tone: .formal)
        a.model.removeContextMember(try builtIn("Slack", in: .work), from: .work)
        a.model.setContextLevel(.email, .off)
        try await syncAll(a, b)
        b.erasePreferences()
        try await syncAll(b, a)
        #expect(styles(a) == styles(b) && styles(a).entries.count == 1 && styles(a).contexts.context(bundleID: slack) == nil)
        #expect(styles(a).contexts.level(.email) == .off)
        try await expectSettled(a, b)
    }

    @Test(arguments: [SyncRunner.Step.savedBeforeWriting, .wrote(.setting), .savedAfterWriting, .sent, .savedAfterSending])
    func aStopAfterAnyStepLosesNothing(_ stop: SyncRunner.Step) async throws {
        let a = try mac(), b = try mac()
        a.model.setAppStyle(bundleID: "test.one", appName: "One", tone: .formal)
        a.model.addContextApp(.work, bundleID: "test.two", appName: "Two")
        a.model.setContextLevel(.email, .off)
        try await syncAll(a, b)
        a.model.removeAppStyle(bundleID: "test.one")
        a.model.setContextLevel(.email, .medium)
        a.model.addContextSite(.work, domain: "test.example")
        try await a.sync()
        b.model.setWebsiteStyle(domain: "example.com", tone: .casual)
        await b.runner.onStep { if $0 == stop { throw Stopped() } }
        await #expect(throws: Stopped.self) { try await b.sync() }
        await b.runner.onStep { _ in }
        try await syncAll(b, a)
        for mac in [a, b] {
            #expect(styles(mac).entries.isEmpty && styles(mac).websites.map(\.domain) == ["example.com"])
            #expect(styles(mac).contexts.level(.email) == .medium)
            #expect(styles(mac).contexts.context(host: "test.example") == .work)
        }
        try await expectSettled(a, b)
    }

    @Test func aChangeBetweenThePlanAndTheWriteIsKept() async throws {
        let a = try mac(), b = try mac()
        a.model.setAppStyle(bundleID: "test.one", appName: "One", tone: .formal)
        try await syncAll(a, b)
        a.model.setAppStyle(bundleID: "test.one", appName: "One", tone: .casual)
        try await a.sync()
        b.hooks.on(.beforeWrite) { b.model.setAppStyle(bundleID: "test.one", appName: "One", tone: .excited) }
        try await syncAll(b, a)
        for mac in [a, b] { #expect(styles(mac).entries.map(\.style) == [StylePreset.excited.options]) }
        try await expectSettled(a, b)
    }

    @Test func nothingIsAppliedWhileADraftIsUnsavedAndAnUnchangedOneGoesOnlyWithAChange() async throws {
        let a = try mac(), b = try mac()
        try await syncAll(a, b)
        a.model.setAppStyle(bundleID: "test.one", appName: "One", tone: .formal)
        try await a.sync()
        b.model.keepInstructions(StyleInstructionsEditor.global, "typing", saved: "")
        #expect(try await b.sync().isPutOff)
        #expect(styles(b).entries.isEmpty && !b.model.instructionDrafts.isEmpty)
        b.model.keepInstructions(StyleInstructionsEditor.global, "x ", saved: "x")
        await cloud.put(newer("{\"appName\":\"New\",\"level\":\"heavy\"}"), at: app("test.one"))
        try await b.sync()
        #expect(!b.model.instructionDrafts.isEmpty)
        try await a.sync()
        b.model.setAppStyle(bundleID: "test.three", appName: "Three", tone: .formal)
        try await a.sync()
        try await b.sync()
        try await a.sync()
        a.model.setAppStyle(bundleID: "test.four", appName: "Four", tone: .formal)
        try await a.sync()
        try await b.sync()
        #expect(b.model.instructionDrafts.isEmpty && b.model.appStyles == styles(b))
    }

    @Test func savedByHandInTwoContextsReadsAsTheFirstAndEndsInOne() async throws {
        let a = try mac(), b = try mac()
        let listed = "{\"removed\":[],\"apps\":[{\"bundleID\":\"test.one\",\"appName\":\"One\"}],\"sites\":[\"test.example\"]}"
        save("{\"version\":1,\"contexts\":{\"email\":\(listed),\"work\":\(listed)}}", StyleContexts.preferenceKey, on: a)
        try await a.sync()
        #expect(await value(member("app:test.one")) == "{\"appName\":\"One\",\"context\":\"work\"}")
        #expect(await value(member("site:test.example")) == "{\"context\":\"work\"}")
        try await b.sync()
        b.model.addContextApp(.personal, bundleID: "test.one", appName: "One")
        try await b.sync()
        try await a.sync()
        let contexts = styles(a).contexts
        #expect(StyleContextID.allCases.filter { contexts.config($0).apps.contains { $0.bundleID == "test.one" } } == [.personal])
    }

    @Test func theLocalOrderIsKeptAndNewOnesGoAtTheEnd() async throws {
        let a = try mac(), b = try mac()
        b.model.addContextSite(.work, domain: "z.example")
        try await syncAll(b, a)
        a.model.addContextSite(.work, domain: "c.example")
        a.model.addContextSite(.work, domain: "b.example")
        try await syncAll(a, b)
        #expect(styles(a).contexts.config(.work).sites == ["z.example", "c.example", "b.example"])
        #expect(styles(b).contexts.config(.work).sites == ["z.example", "b.example", "c.example"])
        try await expectSettled(a, b)
    }

    // MARK: A save after a loss

    @Test(arguments: [["cleanupAppStyles"], ["styleContexts"], ["cleanupAppStyles", "styleContexts"]], StyleEdit.allCases)
    func aSaveOverALostDocumentSendsNoDeletes(_ keys: [String], _ edit: StyleEdit) async throws {
        let (a, b) = try await sharingEverything()
        let c = try mac()
        try await syncAll(c, a, b)
        for key in keys { a.defaults.removeObject(forKey: key) }
        make(edit, on: a)
        try await syncAll(a, b, c)
        expectEverythingAnd(edit, on: [a, b, c])
        #expect(await styleRecords().values.allSatisfy { $0.value != nil })
        #expect(a.defaults.object(forKey: StyleSync.lostKey) == nil)
        try await expectSettled(a, b, c)
    }

    @Test(arguments: ["not json", "{\"version\":2,\"contexts\":{}}"])
    func aSaveOverUnreadableContextsSendsNoDeletes(_ json: String) async throws {
        let (a, b) = try await sharingEverything()
        save(json, StyleContexts.preferenceKey, on: a)
        make(.context, on: a)
        #expect(a.defaults.object(forKey: StyleSync.lostKey) != nil)
        try await syncAll(a, b)
        expectEverythingAnd(.context, on: [a, b])
        #expect(await styleRecords().values.allSatisfy { $0.value != nil })
        try await expectSettled(a, b)
    }

    @Test func unreadableRulesAreNeverSavedOver() async throws {
        let (a, b) = try await sharingEverything()
        let records = await styleRecords()
        save("not json", AppCleanupStyles.preferenceKey, on: a)
        a.model.setAppStyle(bundleID: "test.new", appName: "New", tone: .casual)
        a.model.setContextLevel(.email, .medium)
        #expect(a.model.appStylesError != nil)
        #expect(a.defaults.data(forKey: AppCleanupStyles.preferenceKey) == Data("not json".utf8))
        let report = try await a.sync()
        #expect(report.held == Dictionary(uniqueKeysWithValues: kinds.map { ($0, SyncHold.unreadable) }))
        try await b.sync()
        #expect(await styleRecords() == records)
    }

    @Test func aSaveNotesALossBeforeItWrites() throws {
        let writes = try #require(Recorder(suiteName: TestDefaults.name("style-order")))
        writes.set("1.0.0", forKey: SettingsSync.readKey)
        writes.keys = []
        var styles = AppCleanupStyles()
        styles.contexts.setLevel(.work, .off)
        try styles.save(to: writes)
        #expect(writes.keys == [StyleSync.lostKey, AppCleanupStyles.preferenceKey, StyleSync.lostKey, StyleContexts.preferenceKey])
        writes.keys = []
        try styles.save(to: writes)
        #expect(writes.keys == [AppCleanupStyles.preferenceKey])
    }

    /// The stop comes after the note and before the document it was made for.
    @Test func aNoteWithTheDocumentStillGoneIsPutBack() async throws {
        let (a, b) = try await sharingEverything()
        let before = styles(a)
        a.defaults.removeObject(forKey: StyleContexts.preferenceKey)
        StyleSync.noteLost([.contextStyle, .contextMember], in: a.defaults)
        #expect(a.defaults.object(forKey: StyleSync.lostKey) != nil)
        try await a.sync()
        #expect(a.defaults.object(forKey: StyleSync.lostKey) == nil)
        try await expectEverything(a, b, before)
    }

    @Test func theNoteStaysUntilWhatWasPutBackIsFlushed() async throws {
        let (a, b) = try await sharingEverything()
        let records = await styleRecords()
        a.defaults.removeObject(forKey: StyleContexts.preferenceKey)
        make(.context, on: a)
        a.isFlushing = false
        await #expect(throws: SyncStop.unconfirmed) { try await a.sync() }
        #expect(a.defaults.object(forKey: StyleSync.lostKey) != nil)
        #expect(await styleRecords() == records)
        a.isFlushing = true
        try await syncAll(a, b)
        #expect(a.defaults.object(forKey: StyleSync.lostKey) == nil)
        expectEverythingAnd(.context, on: [a, b])
        try await expectSettled(a, b)
    }

    @Test(arguments: [SyncRunner.Step.savedBeforeWriting, .wrote(.setting), .savedAfterWriting, .sent, .savedAfterSending])
    func aStopWhilePuttingBackSendsNoDeletes(_ stop: SyncRunner.Step) async throws {
        let (a, b) = try await sharingEverything()
        for key in [AppCleanupStyles.preferenceKey, StyleContexts.preferenceKey] { a.defaults.removeObject(forKey: key) }
        make(.context, on: a)
        b.model.addWebsiteRule(domain: "other.example", tone: .casual, level: nil)
        try await b.sync()
        await a.runner.onStep { if $0 == stop { throw Stopped() } }
        await #expect(throws: Stopped.self) { try await a.sync() }
        await a.runner.onStep { _ in }
        try await syncAll(a, b)
        expectEverythingAnd(.context, on: [a, b])
        #expect(await styleRecords().values.allSatisfy { $0.value != nil })
        try await expectSettled(a, b)
    }

    @Test func aLossAndASaveBetweenThePlanAndTheWriteSendNoDeletes() async throws {
        let (a, b) = try await sharingEverything()
        b.model.addWebsiteRule(domain: "other.example", tone: .casual, level: nil)
        try await b.sync()
        a.hooks.on(.beforeWrite) {
            a.defaults.removeObject(forKey: StyleContexts.preferenceKey)
            make(.context, on: a)
        }
        try await syncAll(a, b)
        expectEverythingAnd(.context, on: [a, b])
        #expect(await styleRecords().values.allSatisfy { $0.value != nil })
        try await expectSettled(a, b)
    }

    @Test func theNoteStaysWhileWhatWasLostCannotAllBePutBack() async throws {
        let (a, b) = try await sharingEverything()
        let records = await styleRecords()
        try a.remember(newer("{\"appName\":\"Bad\",\"level\":\"heavy\"}"), at: app("test.bad"))
        a.defaults.removeObject(forKey: AppCleanupStyles.preferenceKey)
        make(.rule, on: a)
        for _ in 0..<2 {
            let report = try await a.sync()
            #expect(report.held == Dictionary(uniqueKeysWithValues: kinds.map { ($0, SyncHold.unreadable) }))
            #expect(a.defaults.object(forKey: StyleSync.lostKey) != nil)
        }
        try await b.sync()
        #expect(await styleRecords() == records)
    }

    @Test func aDeleteAfterWhatWasLostIsBackIsSent() async throws {
        let (a, b) = try await sharingEverything()
        for key in [AppCleanupStyles.preferenceKey, StyleContexts.preferenceKey] { a.defaults.removeObject(forKey: key) }
        make(.context, on: a)
        try await syncAll(a, b)
        a.model.removeAppStyle(bundleID: "test.one")
        a.model.removeContextMember(StyleMember(kind: .site, name: "test.example", keys: ["test.example"], isBuiltIn: false), from: .work)
        try await syncAll(a, b)
        for mac in [a, b] { #expect(styles(mac).entries.isEmpty && styles(mac).contexts.config(.work).sites.isEmpty) }
        #expect(await styleRecords()[app("test.one")]?.value == nil)
        #expect(await styleRecords()[member("site:test.example")]?.value == nil)
        try await expectSettled(a, b)
    }

    @Test func nothingIsNotedForANewMacOrWhenEverythingIsDeleted() async throws {
        let new = try mac()
        make(.context, on: new)
        make(.rule, on: new)
        #expect(new.defaults.object(forKey: StyleSync.lostKey) == nil)
        let (a, b) = try await sharingEverything()
        a.model.removeAppStyle(bundleID: "test.one")
        a.model.removeWebsiteStyle(domain: "example.com")
        a.model.updateAppStyles { $0.contexts = StyleContexts() }
        #expect(a.defaults.object(forKey: StyleSync.lostKey) == nil)
        try await syncAll(a, b)
        #expect(styles(a) == AppCleanupStyles() && styles(b) == AppCleanupStyles())
    }

    /// Sync makes a Mac's first contexts document, and what arrived in it can still be deleted.
    @Test func whatSyncSavesNotesNothing() async throws {
        let a = try mac(), b = try mac()
        try await syncAll(a, b)
        a.model.addContextSite(.work, domain: "test.example")
        try await a.sync()
        try await b.sync()
        #expect(b.defaults.object(forKey: StyleSync.lostKey) == nil)
        b.model.removeContextMember(StyleMember(kind: .site, name: "test.example", keys: ["test.example"], isBuiltIn: false), from: .work)
        try await syncAll(b, a)
        for mac in [a, b] { #expect(styles(mac).contexts.config(.work).sites.isEmpty) }
        try await expectSettled(a, b)
    }

    /// Email's tone and level before the loss, then what was set on the Style page after it.
    @Test(
        arguments: [
            (.veryCasual, nil, nil, .medium),
            (nil, .medium, .veryCasual, nil),
            (.veryCasual, .medium, .casual, .light),
        ] as [(StylePreset?, CleanupLevel?, StylePreset?, CleanupLevel?)])
    func aContextSetAfterALossGetsBackOnlyWhatIsAtTheDefault(
        _ tone: StylePreset?, _ level: CleanupLevel?, _ newTone: StylePreset?, _ newLevel: CleanupLevel?
    ) async throws {
        let a = try mac(), b = try mac()
        func set(_ tone: StylePreset?, _ level: CleanupLevel?) {
            if let tone { a.model.setContextTone(.email, tone) }
            if let level { a.model.setContextLevel(.email, level) }
        }
        set(tone, level)
        try await syncAll(a, b)
        a.defaults.removeObject(forKey: StyleContexts.preferenceKey)
        set(newTone, newLevel)
        // The stop comes after what was put back is saved and before the note is cleared.
        a.isFlushing = false
        await #expect(throws: SyncStop.unconfirmed) { try await a.sync() }
        #expect(a.defaults.object(forKey: StyleSync.lostKey) != nil)
        a.isFlushing = true
        try await syncAll(a, b)
        #expect(a.defaults.object(forKey: StyleSync.lostKey) == nil)
        for mac in [a, b] {
            let contexts = styles(mac).contexts
            #expect(contexts.config(.email).tone == (newTone ?? tone)?.rawValue)
            #expect(contexts.level(.email) == (newLevel ?? level))
        }
        try await expectSettled(a, b)
    }

    /// An app rule and a website rule before the loss, then what was set on them after it.
    @Test(arguments: [
        (RuleParts(tone: .formal, notes: "Be brief."), RuleParts(level: .medium)),
        (RuleParts(level: .medium), RuleParts(tone: .formal)),
        (RuleParts(tone: .excited), RuleParts(tone: .casual)),
        (RuleParts(tone: .formal, level: .medium, notes: "Be brief."), RuleParts(tone: .casual, level: .light, notes: "Be warm.")),
    ])
    func aRuleSetAfterALossGetsBackOnlyWhatIsAtTheDefault(_ had: RuleParts, _ new: RuleParts) async throws {
        let a = try mac(), b = try mac()
        func set(_ parts: RuleParts) {
            if let tone = parts.tone {
                a.model.setAppStyle(bundleID: "test.one", appName: "One", tone: tone)
                a.model.setWebsiteStyle(domain: "example.com", tone: tone)
            }
            if let level = parts.level {
                a.model.setAppCleanupLevel(bundleID: "test.one", appName: "One", level: level)
                a.model.setWebsiteCleanupLevel(domain: "example.com", level: level)
            }
            if let notes = parts.notes {
                a.model.setAppInstructions(bundleIDs: ["test.one"], appName: "One", instructions: notes)
                a.model.setWebsiteInstructions(domain: "example.com", instructions: notes)
            }
        }
        set(had)
        try await syncAll(a, b)
        a.defaults.removeObject(forKey: AppCleanupStyles.preferenceKey)
        set(new)
        a.isFlushing = false
        await #expect(throws: SyncStop.unconfirmed) { try await a.sync() }
        #expect(a.defaults.object(forKey: StyleSync.lostKey) != nil)
        a.isFlushing = true
        try await syncAll(a, b)
        #expect(a.defaults.object(forKey: StyleSync.lostKey) == nil)
        for mac in [a, b] {
            let rule = try #require(styles(mac).entries.first)
            let website = try #require(styles(mac).websiteRule(domain: "example.com"))
            #expect(rule.style == (new.tone ?? had.tone)?.options && website.style == rule.style)
            #expect(rule.level == (new.level ?? had.level) && website.level == rule.level)
            #expect(rule.instructions == (new.notes ?? had.notes) && website.instructions == rule.instructions)
        }
        try await expectSettled(a, b)
    }

    /// Each is a document the app loads with entries missing and saves over, and `read` won't take.
    @Test(
        arguments: [
            ("cleanupAppStyles", "{\"version\":1,\"entries\":[],\"websites\":[],\"folders\":[]}", .rule),
            ("cleanupAppStyles", "{\"version\":1,\"entries\":[],\"websites\":null}", .rule),
            ("styleContexts", "{\"version\":1,\"contexts\":{},\"groups\":{}}", .context),
            ("styleContexts", "{\"version\":1,\"contexts\":[]}", .context),
        ] as [(String, String, StyleEdit)])
    func aSaveOverWhatSyncCantReadSendsNoDeletes(_ key: String, _ json: String, _ edit: StyleEdit) async throws {
        let (a, b) = try await sharingEverything()
        save(json, key, on: a)
        make(edit, on: a)
        // Only the document that couldn't be read is noted.
        let noted = edit == .rule ? ["appRule", "siteRule"] : ["contextMember", "contextStyle"]
        #expect(a.defaults.stringArray(forKey: StyleSync.lostKey) == noted)
        try await syncAll(a, b)
        expectEverythingAnd(edit, on: [a, b])
        #expect(await styleRecords().values.allSatisfy { $0.value != nil })
        #expect(a.defaults.object(forKey: StyleSync.lostKey) == nil)
        a.model.removeAppStyle(bundleID: "test.one")
        a.model.removeContextMember(StyleMember(kind: .site, name: "test.example", keys: ["test.example"], isBuiltIn: false), from: .work)
        #expect(a.defaults.object(forKey: StyleSync.lostKey) == nil)
        try await syncAll(a, b)
        #expect(await styleRecords()[app("test.one")]?.value == nil)
        #expect(await styleRecords()[member("site:test.example")]?.value == nil)
        try await expectSettled(a, b)
    }

    // MARK: A first sync that stopped

    @Test(arguments: [SyncRunner.Step.savedBeforeWriting, .wrote(.setting), .savedAfterWriting, .sent, .savedAfterSending])
    func contextsLostAfterAFirstSyncStoppedSendNoDefaults(_ stop: SyncRunner.Step) async throws {
        let a = try mac(), b = try mac(), c = try mac()
        a.model.setContextLevel(.work, .medium)
        try await a.sync()
        b.model.setContextLevel(.work, .light)
        b.model.setContextLevel(.email, .off)
        await b.runner.onStep { if $0 == stop { throw Stopped() } }
        await #expect(throws: Stopped.self) { try await b.sync() }
        await b.runner.onStep { _ in }
        b.defaults.removeObject(forKey: StyleContexts.preferenceKey)
        try await syncAll(b, a, c)
        for mac in [a, b, c] { #expect(styles(mac).contexts.level(.work) == .medium && styles(mac).contexts.level(.email) == .off) }
        #expect(await value(context(.work)) == "{\"level\":\"medium\"}")
        try await expectSettled(a, b, c)
        // Going back to the default is still sent.
        b.model.setContextLevel(.work, nil)
        try await syncAll(b, a, c)
        for mac in [a, b, c] { #expect(styles(mac).contexts.level(.work) == nil) }
        #expect(await value(context(.work)) == "{}")
        try await expectSettled(a, b, c)
    }

    // MARK: An app with one ID

    @Test(arguments: [true, false]) func aRestoredAppAnotherMacMovedIsInOneContext(_ isRestoreFirst: Bool) async throws {
        let a = try mac(), b = try mac(), c = try mac()
        try await syncAll(a, b, c)
        a.model.removeContextMember(try builtIn("Messages", in: .personal), from: .personal)
        try await syncAll(a, b, c)
        a.model.addContextApp(.personal, bundleID: messages, appName: "Messages")
        b.model.addContextApp(.work, bundleID: messages, appName: "Messages")
        try await a.runner.notice()
        try await b.runner.notice()
        try await syncAll(isRestoreFirst ? a : b, isRestoreFirst ? b : a, c)
        try await syncAll(a, b, c)
        for mac in [a, b, c] {
            let contexts = styles(mac).contexts
            #expect(contexts.context(bundleID: messages) == .work)
            #expect(contexts.members(.personal).allSatisfy { !$0.keys.contains(messages) })
        }
        try await expectSettled(a, b, c)
    }

    @Test(arguments: [SyncRunner.Step.savedBeforeWriting, .wrote(.setting), .savedAfterWriting, .sent, .savedAfterSending])
    func aStopWhileTakingARestoredAppOutStillEndsInOneContext(_ stop: SyncRunner.Step) async throws {
        let a = try mac(), b = try mac()
        try await syncAll(a, b)
        a.model.removeContextMember(try builtIn("Messages", in: .personal), from: .personal)
        try await syncAll(a, b)
        a.model.addContextApp(.personal, bundleID: messages, appName: "Messages")
        b.model.addContextApp(.work, bundleID: messages, appName: "Messages")
        try await a.sync()
        await b.runner.onStep { if $0 == stop { throw Stopped() } }
        await #expect(throws: Stopped.self) { try await b.sync() }
        await b.runner.onStep { _ in }
        try await syncAll(b, a)
        try await syncAll(a, b)
        for mac in [a, b] {
            #expect(styles(mac).contexts.context(bundleID: messages) == .work)
            #expect(styles(mac).contexts.members(.personal).allSatisfy { !$0.keys.contains(messages) })
        }
        try await expectSettled(a, b)
    }

    /// What a restore's save leaves when the app stops before taking the app out again.
    @Test func aStopBetweenTheTwoSavesIsPutRightAfterRelaunch() async throws {
        let a = try mac(), b = try mac()
        try await syncAll(a, b)
        a.model.removeContextMember(try builtIn("Messages", in: .personal), from: .personal)
        try await syncAll(a, b)
        a.model.addContextApp(.personal, bundleID: messages, appName: "Messages")
        b.model.addContextApp(.work, bundleID: messages, appName: "Messages")
        try await a.sync()
        await b.runner.onStep { if $0 == .savedBeforeWriting { throw Stopped() } }
        await #expect(throws: Stopped.self) { try await b.sync() }
        var restored = styles(b)
        var configs = restored.contexts.configs
        configs[.personal]?.removed = []
        restored.contexts.replaceConfigs(configs)
        try restored.save(to: b.defaults, notingLoss: false)
        #expect(styles(b).contexts.members(.personal).contains { $0.keys.contains(messages) })
        b.open(version: "1.0.0")
        try await syncAll(b, a)
        try await syncAll(a, b)
        for mac in [a, b] {
            #expect(styles(mac).contexts.context(bundleID: messages) == .work)
            #expect(styles(mac).contexts.members(.personal).allSatisfy { !$0.keys.contains(messages) })
        }
        for _ in 0..<3 { try await expectSettled(a, b) }
    }

    /// Saved in two contexts already, with nothing arriving. A built-in's other ID stays where it is.
    @Test func anAppSavedInTwoContextsIsTakenOutOfTheBuiltInList() async throws {
        let a = try mac(), b = try mac()
        try await syncAll(a, b)
        let listed = "{\"removed\":[],\"sites\":[],\"apps\":[{\"bundleID\":\"\(messages)\",\"appName\":\"Messages\"},"
        let other = "{\"bundleID\":\"\(teams[0])\",\"appName\":\"Teams\"}]}"
        save("{\"version\":1,\"contexts\":{\"email\":\(listed + other)}}", StyleContexts.preferenceKey, on: a)
        try await syncAll(a, b)
        try await syncAll(a, b)
        for mac in [a, b] {
            let contexts = styles(mac).contexts
            #expect(contexts.config(.personal).removed == ["app:\(messages)"])
            #expect(contexts.config(.work).removed == ["key:\(teams[0])"])
            #expect(contexts.context(bundleID: messages) == .email && contexts.context(bundleID: teams[0]) == .email)
            #expect(contexts.context(bundleID: teams[1]) == .work)
        }
        for _ in 0..<3 { try await expectSettled(a, b) }
    }

    /// Saving then would make the lost rules document whole, and what it held would be sent as deleted.
    @Test func anAppInTwoContextsStaysWhileTheRulesCannotAllBePutBack() async throws {
        let (a, b) = try await sharingEverything()
        let records = await styleRecords()
        try a.remember(newer("{\"appName\":\"Bad\",\"level\":\"heavy\"}"), at: app("test.bad"))
        a.defaults.removeObject(forKey: AppCleanupStyles.preferenceKey)
        var contexts = styles(a).contexts
        var configs = contexts.configs
        configs[.email, default: StyleContextConfig()].apps.append(.init(bundleID: messages, appName: "Messages"))
        contexts.replaceConfigs(configs)
        try contexts.save(to: a.defaults, notingLoss: false)
        let listed = saved(a)
        for _ in 0..<2 { try await a.sync() }
        #expect(saved(a) == listed)
        try await b.sync()
        #expect(await styleRecords() == records)
    }

    @Test func anAppWithOneIDMovedOnPurposeStillMoves() async throws {
        let a = try mac(), b = try mac(), c = try mac()
        try await syncAll(a, b, c)
        for target in [StyleContextID.work, .personal, .email, .personal] {
            a.model.addContextApp(target, bundleID: messages, appName: "Messages")
            try await syncAll(a, b, c)
            for mac in [a, b, c] {
                let contexts = styles(mac).contexts
                let listed = StyleContextID.allCases.filter { contexts.members($0).contains { $0.keys.contains(messages) } }
                #expect(listed == [target])
            }
            try await expectSettled(a, b, c)
        }
    }
}
