import Foundation
import MouthtypeTestSupport
import Testing
import MouthtypeCore
@testable import MouthtypeMac

@Suite struct StyleContextsTests {
    private func defaults() -> UserDefaults {
        TestDefaults.make("mouthtype.style-contexts.tests")
    }

    private let casual = StylePreset.casual.options
    private let veryCasual = StylePreset.veryCasual.options

    // MARK: Built-ins

    @Test func builtInListsAndTonesMatchTheDesign() {
        let names = { (id: StyleContextID) in StyleContexts.builtIns(id).map(\.name) }
        #expect(names(.personal) == ["Messages", "WhatsApp", "Telegram", "Discord", "Signal"])
        #expect(names(.work) == ["Slack", "Microsoft Teams", "linkedin.com", "teams.microsoft.com"])
        #expect(names(.email) == ["Mail", "Outlook", "mail.google.com", "outlook.office.com"])
        #expect(names(.other).isEmpty)
        let contexts = StyleContexts()
        #expect(contexts.tone(.personal) == .casual && contexts.tone(.work) == .casual && contexts.tone(.email) == .formal)
        #expect(contexts.tone(.other) == nil)
        #expect(contexts.members(.other).isEmpty)
    }

    @Test func builtInBundleIdentifiers() {
        let contexts = StyleContexts()
        let expected: [(String, StyleContextID)] = [
            ("com.apple.MobileSMS", .personal), ("net.whatsapp.WhatsApp", .personal), ("ru.keepcoder.Telegram", .personal), ("com.tdesktop.Telegram", .personal), ("com.microsoft.teams", .work),
            ("com.hnc.Discord", .personal), ("org.whispersystems.signal-desktop", .personal),
            ("com.tinyspeck.slackmacgap", .work), ("com.microsoft.teams2", .work),
            ("com.apple.mail", .email), ("com.microsoft.Outlook", .email),
        ]
        for (bundleID, id) in expected { #expect(contexts.context(bundleID: bundleID) == id) }
        #expect(contexts.context(bundleID: "com.apple.Terminal") == nil)
        #expect(contexts.context(bundleID: nil) == nil)
    }

    // MARK: Resolution

    @Test func unlistedAppsAreOtherAndFollowTheDefaultTone() {
        let styles = AppCleanupStyles()
        #expect(styles.resolve(bundleID: "com.apple.Terminal", fallback: .formal) == .formal)
        #expect(styles.resolve(bundleID: "com.apple.Terminal", fallback: veryCasual) == veryCasual)
        #expect(styles.resolve(bundleID: nil, fallback: casual) == casual)
        #expect(styles.resolveLevel(bundleID: "com.apple.Terminal") == nil)
    }

    @Test func contextTonesApplyToTheirBuiltInApps() {
        let styles = AppCleanupStyles()
        #expect(styles.resolve(bundleID: "com.apple.MobileSMS", fallback: .formal) == casual)
        #expect(styles.resolve(bundleID: "com.tinyspeck.slackmacgap", fallback: .formal) == casual)
        #expect(styles.resolve(bundleID: "com.apple.mail", fallback: veryCasual) == .formal)
    }

    @Test func websiteInAContextBeatsItsBrowser() {
        let styles = AppCleanupStyles()
        #expect(styles.resolve(bundleID: "com.google.Chrome", websiteHost: "mail.google.com", fallback: veryCasual) == .formal)
        #expect(styles.resolve(bundleID: "com.google.Chrome", websiteHost: "www.linkedin.com", fallback: .formal) == casual)
        #expect(styles.resolve(bundleID: "com.google.Chrome", websiteHost: "example.org", fallback: veryCasual) == veryCasual)
        // A website is only read in a browser, so a non-browser app ignores the host.
        #expect(styles.resolve(bundleID: "com.apple.mail", websiteHost: "linkedin.com", fallback: .formal) == .formal)
    }

    @Test func websiteInAContextBeatsTheBrowsersOwnContext() throws {
        var styles = AppCleanupStyles()
        styles.contexts.addApp(.work, bundleID: "com.google.Chrome", appName: "Chrome")
        #expect(styles.resolve(bundleID: "com.google.Chrome", websiteHost: nil, fallback: veryCasual) == casual)
        #expect(styles.resolve(bundleID: "com.google.Chrome", websiteHost: "mail.google.com", fallback: veryCasual) == .formal)
    }

    @Test func userRuleBeatsBuiltInAtTheSameLevel() throws {
        var styles = AppCleanupStyles()
        try styles.set(bundleID: "com.apple.MobileSMS", appName: "Messages", style: veryCasual)
        #expect(styles.resolve(bundleID: "com.apple.MobileSMS", fallback: .formal) == veryCasual)
        try styles.setWebsite(domain: "mail.google.com", style: casual)
        #expect(styles.resolve(bundleID: "com.google.Chrome", websiteHost: "mail.google.com", fallback: .formal) == casual)
    }

    @Test func aBroaderUserWebsiteRuleBeatsAMoreSpecificBuiltIn() throws {
        var styles = AppCleanupStyles()
        try styles.setWebsite(domain: "google.com", style: veryCasual)
        #expect(styles.resolve(bundleID: "com.google.Chrome", websiteHost: "mail.google.com", fallback: .formal) == veryCasual)
        #expect(styles.resolve(bundleID: "com.google.Chrome", websiteHost: "docs.google.com", fallback: .formal) == veryCasual)
    }

    @Test func tonesAndLevelsFallThroughOnTheirOwn() throws {
        var styles = AppCleanupStyles()
        // A rule that only sets a level keeps the context's tone.
        try styles.set(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack", style: nil, level: .basic)
        #expect(styles.resolve(bundleID: "com.tinyspeck.slackmacgap", fallback: .formal) == casual)
        #expect(styles.resolveLevel(bundleID: "com.tinyspeck.slackmacgap") == .basic)
        // A context level reaches its members; a rule's level beats it.
        styles.contexts.setLevel(.work, .medium)
        try styles.set(bundleID: "com.microsoft.teams2", appName: "Teams", style: nil, level: .off)
        #expect(styles.resolveLevel(bundleID: "com.tinyspeck.slackmacgap") == .basic)
        #expect(styles.resolveLevel(bundleID: "com.microsoft.teams2") == .off)
        styles.contexts.addApp(.work, bundleID: "org.example.Chat", appName: "Chat")
        #expect(styles.resolveLevel(bundleID: "org.example.Chat") == .medium)
        #expect(styles.resolveLevel(bundleID: "com.apple.mail") == nil)
    }

    @Test func otherLevelAppliesOnlyToUnlistedApps() {
        var styles = AppCleanupStyles()
        styles.contexts.setLevel(.other, .basic)
        #expect(styles.resolveLevel(bundleID: "com.apple.Terminal") == .basic)
        #expect(styles.resolveLevel(bundleID: nil) == .basic)
        #expect(styles.resolveLevel(bundleID: "com.apple.mail") == nil)
        #expect(styles.resolveLevel(bundleID: "com.google.Chrome", websiteHost: "mail.google.com") == nil)
        #expect(styles.enablesCleanup)
        styles.contexts.setLevel(.other, .off)
        #expect(!styles.enablesCleanup)
    }

    // MARK: Editing

    @Test func addingAnAppMovesItBetweenContexts() {
        var contexts = StyleContexts()
        contexts.addApp(.email, bundleID: "com.tinyspeck.slackmacgap", appName: "Slack")
        #expect(contexts.context(bundleID: "com.tinyspeck.slackmacgap") == .email)
        #expect(!contexts.members(.work).contains { $0.keys.contains("com.tinyspeck.slackmacgap") })
        #expect(
            contexts.members(.email).last?.name == "Slack" && contexts.members(.email).last?.isBuiltIn == true || contexts.members(.email).contains { $0.keys.contains("com.tinyspeck.slackmacgap") })
        // Moving it home restores the built-in entry without a duplicate.
        contexts.addApp(.work, bundleID: "com.tinyspeck.slackmacgap", appName: "Slack")
        #expect(contexts.context(bundleID: "com.tinyspeck.slackmacgap") == .work)
        #expect(contexts.isDefault)
    }

    @Test func removingABuiltInFallsBackToOther() {
        var contexts = StyleContexts()
        let discord = StyleContexts.builtIns(.personal).first { $0.name == "Discord" }!
        contexts.remove(discord, from: .personal)
        #expect(contexts.context(bundleID: "com.hnc.Discord") == nil)
        #expect(!contexts.members(.personal).contains(discord))
    }

    @Test func addedWebsitesAreNormalisedAndValidated() {
        var contexts = StyleContexts()
        let added = contexts.addSite(.personal, domain: " Web.WhatsApp.com. ")
        let rejected = contexts.addSite(.personal, domain: "https://x.com/path")
        #expect(added && !rejected)
        #expect(contexts.context(host: "web.whatsapp.com") == .personal)
        #expect(contexts.members(.personal).last == StyleMember(kind: .site, name: "web.whatsapp.com", keys: ["web.whatsapp.com"], isBuiltIn: false))
        // Moving a built-in site to another context takes it out of the first.
        let moved = contexts.addSite(.personal, domain: "linkedin.com")
        #expect(moved)
        #expect(contexts.context(host: "linkedin.com") == .personal)
        #expect(!contexts.members(.work).contains { $0.name == "linkedin.com" })
    }

    @Test func otherHasNoListAndRejectsMembers() {
        var contexts = StyleContexts()
        contexts.addApp(.other, bundleID: "com.apple.Terminal", appName: "Terminal")
        let other = contexts.addSite(.other, domain: "example.org")
        #expect(!other)
        contexts.setTone(.other, .formal)
        #expect(contexts.isDefault)
    }

    // MARK: Storage and migration

    @Test func contextsRoundTripAndDefaultsStoreNothing() throws {
        let d = defaults()
        var styles = try AppCleanupStyles.load(d)
        try styles.save(to: d)
        #expect(d.object(forKey: StyleContexts.preferenceKey) == nil)
        styles.contexts.setTone(.email, .casual)
        styles.contexts.setLevel(.other, .basic)
        styles.contexts.addApp(.personal, bundleID: "org.example.Chat", appName: "Chat")
        styles.contexts.addSite(.work, domain: "notion.so")
        styles.contexts.remove(StyleContexts.builtIns(.personal)[0], from: .personal)
        try styles.save(to: d)
        let loaded = try AppCleanupStyles.load(d)
        #expect(loaded == styles)
        #expect(loaded.contexts.tone(.email) == .casual && loaded.contexts.level(.other) == .basic)
        // Back to the built-ins leaves an empty document, so a reset can be told from a lost one.
        var reset = loaded
        reset.contexts = StyleContexts()
        try reset.save(to: d)
        let empty = try #require(d.data(forKey: StyleContexts.preferenceKey))
        #expect(String(decoding: empty, as: UTF8.self).contains("\"contexts\":{}"))
        #expect(try AppCleanupStyles.load(d).contexts.isDefault)
    }

    @Test func unreadableContextDataFallsBackToBuiltIns() throws {
        let d = defaults()
        d.set(Data("not json".utf8), forKey: StyleContexts.preferenceKey)
        let styles = try AppCleanupStyles.load(d)
        #expect(styles.contexts.isDefault)
        #expect(styles.resolve(bundleID: "com.apple.MobileSMS", fallback: .formal) == casual)
    }

    @Test func savingRulesLeavesUnchangedContextsAsStored() throws {
        let d = defaults()
        d.set(Data("not json".utf8), forKey: StyleContexts.preferenceKey)
        var styles = try AppCleanupStyles.load(d)
        try styles.set(bundleID: "org.example.Chat", appName: "Chat", style: casual)
        try styles.save(to: d)
        #expect(d.data(forKey: StyleContexts.preferenceKey) == Data("not json".utf8))
        styles.contexts.setLevel(.work, .off)
        try styles.save(to: d)
        #expect(try AppCleanupStyles.load(d).contexts == styles.contexts)
    }

    @Test func contextsAreReadWithNoRulesDocument() throws {
        let d = defaults()
        var contexts = StyleContexts()
        contexts.setLevel(.work, .off)
        try contexts.save(to: d)
        #expect(try AppCleanupStyles.load(d).contexts == contexts)
    }

    private let teamsNew = "com.microsoft.teams2", teamsClassic = "com.microsoft.teams"

    private func withoutClassicTeams() throws -> StyleContexts {
        var contexts = StyleContexts()
        let teams = try #require(StyleContexts.builtIns(.work).first { $0.name == "Microsoft Teams" })
        contexts.remove(teams, keys: [teamsClassic], from: .work)
        return contexts
    }

    @Test func takingAWholeAppOutDropsTheMarksForItsIDs() throws {
        var contexts = try withoutClassicTeams()
        contexts.addApp(.personal, bundleID: teamsNew, appName: "Microsoft Teams")
        #expect(contexts.config(.work).removed == ["app:\(teamsNew)"])
    }

    @Test func addingOneIDBackToItsListLeavesTheOtherOut() throws {
        var contexts = try withoutClassicTeams()
        contexts.addApp(.work, bundleID: teamsNew, appName: "Microsoft Teams")
        #expect(contexts.context(bundleID: teamsNew) == .work && contexts.context(bundleID: teamsClassic) == nil)
    }

    @Test func aSavedMixOfMarksReadsAsTheWholeApp() throws {
        let d = defaults()
        let json = "{\"version\":1,\"contexts\":{\"work\":{\"removed\":[\"key:\(teamsClassic)\",\"app:\(teamsNew)\"],\"apps\":[],\"sites\":[]}}}"
        d.set(Data(json.utf8), forKey: StyleContexts.preferenceKey)
        let loaded = StyleContexts.load(d)
        #expect(loaded.config(.work).removed == ["app:\(teamsNew)"])
        var replaced = StyleContexts()
        var config = StyleContextConfig()
        config.removed = ["key:\(teamsClassic)", "app:\(teamsNew)"]
        replaced.replaceConfigs([.work: config])
        #expect(replaced == loaded)
    }

    private let telegram = "ru.keepcoder.Telegram", telegramDesktop = "com.tdesktop.Telegram"

    @Test func restoringOneIDLeavesASiblingListedElsewhereOut() throws {
        var contexts = StyleContexts()
        let app = try #require(StyleContexts.builtIns(.personal).first { $0.name == "Telegram" })
        contexts.remove(app, keys: [telegram], from: .personal)
        contexts.addApp(.work, bundleID: telegram, appName: "Telegram")
        contexts.addApp(.personal, bundleID: telegramDesktop, appName: "Telegram")
        #expect(contexts.config(.personal).removed == ["key:\(telegram)"])
        #expect(contexts.members(.personal).first { $0.name == "Telegram" }?.keys == [telegramDesktop])
        #expect(contexts.context(bundleID: telegram) == .work && contexts.context(bundleID: telegramDesktop) == .personal)
    }

    /// 0.13.8 could save the whole app out with a mark for one ID beside it, or with no mark for an ID at all.
    @Test(arguments: [["app:ru.keepcoder.Telegram"], ["key:ru.keepcoder.Telegram", "app:ru.keepcoder.Telegram"], []])
    func restoringFromSavedContextsLeavesASiblingListedElsewhereOut(_ removed: [String]) throws {
        let d = defaults()
        let marks = removed.map { "\"\($0)\"" }.joined(separator: ",")
        let json =
            "{\"version\":1,\"contexts\":{\"personal\":{\"removed\":[\(marks)],\"apps\":[],\"sites\":[]},"
            + "\"work\":{\"removed\":[],\"apps\":[{\"bundleID\":\"\(telegram)\",\"appName\":\"Telegram\"}],\"sites\":[]}}}"
        d.set(Data(json.utf8), forKey: StyleContexts.preferenceKey)
        var contexts = StyleContexts.load(d)
        contexts.addApp(.personal, bundleID: telegramDesktop, appName: "Telegram")
        #expect(contexts.config(.personal).removed == ["key:\(telegram)"])
    }

    /// Marks for a built-in are saved and synced by these IDs.
    @Test func builtInAppsKeepTheirIDs() {
        let apps = StyleContextID.allCases.flatMap { id in
            StyleContexts.builtIns(id).filter { $0.kind == .app }.map { "\(id.rawValue) \($0.id) \($0.keys.joined(separator: " "))" }
        }
        #expect(
            apps == [
                "personal app:com.apple.MobileSMS com.apple.MobileSMS",
                "personal app:net.whatsapp.WhatsApp net.whatsapp.WhatsApp",
                "personal app:ru.keepcoder.Telegram ru.keepcoder.Telegram com.tdesktop.Telegram",
                "personal app:com.hnc.Discord com.hnc.Discord",
                "personal app:org.whispersystems.signal-desktop org.whispersystems.signal-desktop",
                "work app:com.tinyspeck.slackmacgap com.tinyspeck.slackmacgap",
                "work app:com.microsoft.teams2 com.microsoft.teams2 com.microsoft.teams",
                "email app:com.apple.mail com.apple.mail",
                "email app:com.microsoft.Outlook com.microsoft.Outlook",
            ],
            "Removing or renaming a built-in app or one of its bundle IDs needs a sync mapping for its old marks first.")
    }

    /// The format shipped before contexts: app and website rules, some with cleanup levels, some without.
    private let legacy = """
        {"version":1,"entries":[
          {"bundleID":"com.tinyspeck.slackmacgap","appName":"Slack","capitalisation":"sentence","endingPunctuation":"keep"},
          {"bundleID":"com.apple.Terminal","appName":"Terminal","cleanupLevel":"basic"},
          {"bundleID":"org.example.Notes","appName":"Notes","capitalisation":"lowercase","endingPunctuation":"dropFinalFullStop","cleanupLevel":"off"}],
         "websites":[{"domain":"linkedin.com","cleanupLevel":"light"},{"domain":"example.org","capitalisation":"sentence","endingPunctuation":"dropFinalFullStop"}]}
        """

    @Test func storedRulesMigrateLosslesslyAndKeepWorking() throws {
        let d = defaults()
        d.set(Data(legacy.utf8), forKey: AppCleanupStyles.preferenceKey)
        let styles = try AppCleanupStyles.load(d)
        #expect(Set(styles.entries.map(\.bundleID)) == ["org.example.Notes", "com.tinyspeck.slackmacgap", "com.apple.Terminal"])
        #expect(styles.entries.count == 3 && styles.websites.count == 2)
        // Nothing was rewritten, and saving back keeps every rule.
        try styles.save(to: d)
        let again = try AppCleanupStyles.load(d)
        #expect(again.entries == styles.entries && again.websites == styles.websites)
        #expect(d.object(forKey: StyleContexts.preferenceKey) == nil)

        // The Formal rule on Slack still beats the Work context's Casual; the level-only rules leave tones to the lists.
        #expect(styles.resolve(bundleID: "com.tinyspeck.slackmacgap", fallback: .formal) == .formal)
        #expect(styles.resolve(bundleID: "com.apple.Terminal", fallback: veryCasual) == veryCasual)
        #expect(styles.resolveLevel(bundleID: "com.apple.Terminal") == .basic)
        #expect(styles.resolve(bundleID: "org.example.Notes", fallback: .formal) == veryCasual)
        #expect(styles.resolveLevel(bundleID: "org.example.Notes") == .off)
        #expect(styles.resolveLevel(bundleID: "com.google.Chrome", websiteHost: "www.linkedin.com") == .light)
        #expect(styles.resolve(bundleID: "com.google.Chrome", websiteHost: "www.linkedin.com", fallback: .formal) == casual)
        #expect(styles.resolve(bundleID: "com.google.Chrome", websiteHost: "example.org", fallback: .formal) == casual)
    }

    @Test func legacyRulesShowOnTheirMemberRowOrUnderTheContextTheirToneMatches() throws {
        let d = defaults()
        d.set(Data(legacy.utf8), forKey: AppCleanupStyles.preferenceKey)
        let styles = try AppCleanupStyles.load(d)

        // Slack's own Formal rule stays on its Work row as an editable override.
        let work = StyleRows.rows(for: .work, in: styles, installed: { _ in true })
        let slack = try #require(work.first { $0.member.name == "Slack" })
        #expect(slack.isBuiltIn && !slack.ownRule && slack.ruleStyle == .formal)
        let email = StyleRows.rows(for: .email, in: styles, installed: { _ in true })
        #expect(!email.contains { $0.member.name == "Slack" })
        #expect(email.allSatisfy { $0.isBuiltIn })

        // example.org's Casual rule has no context of its own, so it lands in the first Casual one.
        let personal = StyleRows.rows(for: .personal, in: styles, installed: { _ in true })
        #expect(personal.contains { $0.member.name == "example.org" && $0.ownRule })

        // A level on a built-in site shows on its row without taking it out of its list.
        let linkedin = try #require(work.first { $0.member.name == "linkedin.com" })
        #expect(linkedin.isBuiltIn && linkedin.ruleLevel == .light)

        // Rules no context claims stay editable on the Other tab, so no rule disappears.
        #expect(StyleRows.ownRules(in: styles).map(\.member.name).sorted() == ["Notes", "Terminal"])
    }

    @Test func everyStoredRuleAppearsExactlyOnceAcrossTheTabs() throws {
        let d = defaults()
        d.set(Data(legacy.utf8), forKey: AppCleanupStyles.preferenceKey)
        var styles = try AppCleanupStyles.load(d)
        // A level-only rule on a subdomain of a built-in site, and a tone rule on a listed app that differs from its context.
        try styles.setWebsite(domain: "jobs.linkedin.com", style: nil, level: .off)
        try styles.set(bundleID: "com.apple.mail", appName: "Mail", style: nil, level: .basic)
        styles.contexts.addApp(.personal, bundleID: "org.example.Added", appName: "Added")
        try styles.set(bundleID: "org.example.Added", appName: "Added", style: veryCasual, level: .medium)

        var appearances: [String: Int] = [:]
        for id in StyleContextID.allCases {
            for row in StyleRows.rows(for: id, in: styles, installed: { _ in true }) {
                if row.ruleStyle != nil || row.ruleLevel != nil { appearances[row.member.id, default: 0] += 1 }
            }
        }
        for rule in StyleRows.ownRules(in: styles) { appearances[rule.member.id, default: 0] += 1 }
        for entry in styles.entries { #expect(appearances["app:" + entry.bundleID] == 1, "\(entry.bundleID)") }
        for entry in styles.websites { #expect(appearances["site:" + entry.domain] == 1, "\(entry.domain)") }
        #expect(appearances["site:jobs.linkedin.com"] == 1)
    }
}
