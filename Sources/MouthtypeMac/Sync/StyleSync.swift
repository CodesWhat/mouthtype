import Foundation
import MouthtypeCore

/// The app and website rules and the Style contexts as sync records: a rule per app and per domain, the tone and level of each
/// context, and one record per app, site or taken-out built-in in a context's lists. List order isn't synced.
enum StyleSync {
    /// The contexts' records work like settings, never deleted. The rest are the user's lists, where a missing record is a delete.
    static let kinds: [SyncKind] = [.appRule, .siteRule, .contextStyle, .contextMember]

    private struct Rule: Codable {
        var appName: String?
        var capitalisation: String?
        var endingPunctuation: String?
        var excited: Bool?
        var level: String?
        var instructions: String?
    }

    private struct Style: Codable {
        var tone: String?
        var level: String?
    }

    private struct Member: Codable {
        var context: String?
        var appName: String?
    }

    // MARK: Reading

    /// Both saved documents, or nil when either holds anything this version wouldn't save again: then nothing is known about
    /// what's there. The app's own loading is looser.
    static func read(_ defaults: UserDefaults) -> AppCleanupStyles? {
        guard var styles = rules(defaults), let contexts = contexts(defaults) else { return nil }
        styles.contexts = contexts
        return styles
    }

    /// The rules document alone, read the same strict way, with no contexts.
    private static func rules(_ defaults: UserDefaults) -> AppCleanupStyles? {
        var saved: [String: Any] = [:]
        guard
            hasOnly(
                AppCleanupStyles.preferenceKey, in: defaults,
                check: { document in
                    saved = document
                    let rule: Set = ["appName", "bundleID", "domain", "capitalisation", "endingPunctuation", "cleanupLevel", "excited", "instructions"]
                    return isObject(document, with: ["version", "entries", "websites"])
                        && areObjects(document["entries"], with: rule.subtracting(["domain"]))
                        && areObjects(document["websites"] ?? [Any](), with: rule.subtracting(["appName", "bundleID"]))
                }),
            var styles = try? AppCleanupStyles.load(defaults), isAsSaved(saved, styles)
        else { return nil }
        styles.contexts = StyleContexts()
        return isCarried(styles) ? styles : nil
    }

    /// Loading cuts long instructions and tidies domains without saying, so every saved rule has to have loaded as written.
    private static func isAsSaved(_ document: [String: Any], _ styles: AppCleanupStyles) -> Bool {
        func matches(_ saved: Any?, by name: String, _ loaded: [(String, String?)]) -> Bool {
            let saved = saved as? [[String: Any]] ?? []
            let instructions = Dictionary(loaded) { first, _ in first }
            return saved.count == loaded.count
                && saved.allSatisfy { rule in
                    (rule[name] as? String).flatMap { instructions[$0] } == .some(rule["instructions"] as? String)
                }
        }
        return matches(document["entries"], by: "bundleID", styles.entries.map { ($0.bundleID, $0.instructions) })
            && matches(document["websites"], by: "domain", styles.websites.map { ($0.domain, $0.instructions) })
    }

    /// The records of what was read have to make the same records from nothing, or a list holds what couldn't be saved again.
    private static func isCarried(_ styles: AppCleanupStyles) -> Bool {
        let held = records(styles)
        let writes = held.flatMap { kind, values in values.map { SyncWrite(id: SyncID(kind, $0.key), value: $0.value) } }
        return records(applying(writes, to: AppCleanupStyles())) == held
    }

    private static func contexts(_ defaults: UserDefaults) -> StyleContexts? {
        var result = StyleContexts()
        guard
            hasOnly(
                StyleContexts.preferenceKey, in: defaults,
                check: { document in
                    guard isObject(document, with: ["version", "contexts"]), isOne(document["version"]),
                        let contexts = document["contexts"] as? [String: Any]
                    else { return false }
                    var configs: [StyleContextID: StyleContextConfig] = [:]
                    for (key, config) in contexts {
                        guard let id = StyleContextID(rawValue: key), let object = config as? [String: Any],
                            isObject(object, with: ["tone", "level", "removed", "apps", "sites"]),
                            areObjects(object["apps"], with: ["bundleID", "appName"]),
                            let data = try? JSONSerialization.data(withJSONObject: object),
                            let decoded = try? JSONDecoder().decode(StyleContextConfig.self, from: data), isKnown(decoded, in: id)
                        else { return false }
                        configs[id] = decoded
                    }
                    result.replaceConfigs(configs)
                    return true
                })
        else { return nil }
        var alone = AppCleanupStyles()
        alone.contexts = result
        return isCarried(alone) ? result : nil
    }

    /// True when nothing is saved, or what is saved is an object that passes.
    private static func hasOnly(_ key: String, in defaults: UserDefaults, check: ([String: Any]) -> Bool) -> Bool {
        guard let stored = defaults.object(forKey: key) else { return true }
        guard let data = stored as? Data, let document = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        return check(document)
    }

    /// The number 1. `as? Int` takes `true` for it too, which the app's own loading doesn't.
    private static func isOne(_ value: Any?) -> Bool {
        (value as? NSNumber).map { CFGetTypeID($0) != CFBooleanGetTypeID() && $0 == 1 } == true
    }

    private static func isObject(_ object: [String: Any], with keys: Set<String>) -> Bool { keys.isSuperset(of: object.keys) }

    private static func areObjects(_ list: Any?, with keys: Set<String>) -> Bool {
        (list as? [[String: Any]])?.allSatisfy { isObject($0, with: keys) } == true
    }

    private static func isKnown(_ config: StyleContextConfig, in id: StyleContextID) -> Bool {
        config.tone.map { StylePreset(rawValue: $0) != nil } != false && config.level.map { CleanupLevel(rawValue: $0) != nil } != false
            // Other has no lists and follows the default tone, so the app saves neither for it.
            && (id.hasList || config.tone == nil && config.removed.isEmpty && config.apps.isEmpty && config.sites.isEmpty)
    }

    /// Every record `styles` holds, the contexts' own at their defaults included.
    static func records(_ styles: AppCleanupStyles) -> [SyncKind: [String: SyncValue]] {
        var keys: [SyncKind: [String]] = [
            .appRule: styles.entries.map(\.bundleID), .siteRule: styles.websites.map(\.domain),
            .contextStyle: StyleContextID.allCases.map(\.rawValue), .contextMember: [],
        ]
        for id in StyleContextID.allCases {
            let config = styles.contexts.config(id)
            keys[.contextMember, default: []] +=
                config.apps.map { "app:" + $0.bundleID } + config.sites.map { "site:" + $0 }
                + marks(config.removed, in: id).map { "removed:\(id.rawValue):\($0)" }
        }
        return Dictionary(
            uniqueKeysWithValues: keys.map { kind, keys in
                let records = keys.compactMap { key in value(SyncID(kind, key), in: styles).map { (key, $0) } }
                return (kind, Dictionary(records) { first, _ in first })
            })
    }

    /// What `styles` holds for `id`. An app or site listed in two contexts is in the first, as dictation resolves it.
    static func value(_ id: SyncID, in styles: AppCleanupStyles) -> SyncValue? {
        switch id.kind {
        case .appRule:
            styles.entries.first { $0.bundleID == id.key }.flatMap {
                record(appName: $0.appName, style: $0.style, level: $0.level, instructions: $0.instructions)
            }
        case .siteRule:
            styles.websites.first { $0.domain == id.key }.flatMap {
                record(appName: nil, style: $0.style, level: $0.level, instructions: $0.instructions)
            }
        case .contextStyle:
            StyleContextID(rawValue: id.key).flatMap {
                SyncFile.encode(Style(tone: styles.contexts.config($0).tone, level: styles.contexts.config($0).level))
            }
        case .contextMember: member(id.key, in: styles.contexts)
        default: nil
        }
    }

    private static func record(appName: String?, style: StyleOptions?, level: CleanupLevel?, instructions: String?) -> SyncValue? {
        SyncFile.encode(
            Rule(
                appName: appName?.precomposedStringWithCanonicalMapping, capitalisation: style?.capitalisation.rawValue,
                endingPunctuation: style?.endingPunctuation.rawValue, excited: style?.excited == true ? true : nil,
                level: level?.rawValue, instructions: instructions?.precomposedStringWithCanonicalMapping))
    }

    private static func member(_ key: String, in contexts: StyleContexts) -> SyncValue? {
        let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        let name = parts[1]
        switch parts[0] {
        case "app":
            for id in StyleContextID.allCases {
                guard let app = contexts.config(id).apps.first(where: { $0.bundleID == name }) else { continue }
                return SyncFile.encode(Member(context: id.rawValue, appName: app.appName.precomposedStringWithCanonicalMapping))
            }
        case "site":
            if let id = StyleContextID.allCases.first(where: { contexts.config($0).sites.contains(name) }) {
                return SyncFile.encode(Member(context: id.rawValue))
            }
        case "removed":
            if let (id, mark) = removal(name), marks(contexts.config(id).removed, in: id).contains(mark) { return SyncFile.encode(Member()) }
        default: break
        }
        return nil
    }

    /// `<context>:<mark>`, for a context that has a list to take from.
    private static func removal(_ name: String) -> (StyleContextID, String)? {
        let parts = name.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, let id = StyleContextID(rawValue: parts[0]), id.hasList else { return nil }
        return (id, parts[1])
    }

    // MARK: Built-ins taken out

    /// A built-in app taken out syncs as one mark for each bundle ID, so two Macs can each change one of them.
    private static func marks(_ removed: [String], in id: StyleContextID) -> [String] {
        let apps = StyleContexts.builtIns(id).filter { $0.kind == .app }
        return removed.flatMap { mark in apps.first { $0.id == mark }?.keys.map { "key:" + $0 } ?? [mark] }
    }

    /// Back as the app saves them: one mark for the whole of an app once every bundle ID of it is out.
    private static func removed(_ marks: [String], in id: StyleContextID) -> [String] {
        var result = marks
        for app in StyleContexts.builtIns(id) where app.kind == .app {
            let keys = Set(app.keys.map { "key:" + $0 })
            guard keys.isSubset(of: marks) else { continue }
            result.removeAll { keys.contains($0) || $0 == app.id }
            result.append(app.id)
        }
        return result
    }

    /// A restore that arrived can bring back an ID that another context lists here. Taking it out again is this Mac's own edit,
    /// so it's made after the writes have read back, and the next run sends it.
    static func keepingOutListedElsewhere(after writes: [SyncWrite], in styles: AppCleanupStyles) -> AppCleanupStyles {
        var result = styles
        for write in writes where write.id.kind == .contextMember && write.value == nil && write.id.key.hasPrefix("removed:") {
            guard let (id, mark) = removal(String(write.id.key.dropFirst("removed:".count))),
                let app = StyleContexts.builtIns(id).first(where: { $0.keys.map { "key:" + $0 }.contains(mark) })
            else { continue }
            result.contexts.keepOutListedElsewhere(app, from: id)
        }
        return result
    }

    // MARK: Lost

    /// The kinds that were gone when a save made their document whole again, kept until sync has put them back.
    static let lostKey = "syncStylesLost"

    /// Called before a save of the document that holds `kinds`. Once saved over, one that was gone or that `read` couldn't take
    /// looks whole, and what it held would be sent as deleted. Nothing to note until sync has read these preferences.
    static func noteLost(_ kinds: Set<SyncKind>, in defaults: UserDefaults) {
        guard defaults.object(forKey: SettingsSync.readKey) != nil else { return }
        var gone = missing(in: defaults)
        // The app loads more than `read` does, and saving drops what it didn't understand.
        if rules(defaults) == nil { gone.formUnion([.appRule, .siteRule]) }
        if contexts(defaults) == nil { gone.formUnion([.contextStyle, .contextMember]) }
        let earlier = noted(in: defaults), found = gone.intersection(kinds)
        guard !found.isSubset(of: earlier) else { return }
        defaults.set(earlier.union(found).map(\.rawValue).sorted(), forKey: lostKey)
    }

    /// Takes the note away, but only once everything memory holds is saved again.
    static func clearLost(_ memory: SyncMemory, in defaults: UserDefaults) {
        guard defaults.object(forKey: lostKey) != nil, let styles = read(defaults), lost(memory, from: styles, in: defaults).isEmpty
        else { return }
        defaults.removeObject(forKey: lostKey)
    }

    private static func noted(in defaults: UserDefaults) -> Set<SyncKind> {
        Set((defaults.stringArray(forKey: lostKey) ?? []).map(SyncKind.init(rawValue:)))
    }

    /// The writes that give back what memory holds and a lost document doesn't. The app writes an empty list when the last rule
    /// goes and keeps an empty contexts document, so one that's missing was lost and nothing in it was deleted. What has been
    /// set since the loss is the user's and stays.
    static func lost(_ memory: SyncMemory, from styles: AppCleanupStyles, in defaults: UserDefaults) -> [SyncWrite] {
        let gone = missing(in: defaults)
        return memory.held.sorted { $0.key < $1.key }.compactMap { id, held in
            guard gone.contains(id.kind) else { return nil }
            let now = value(id, in: styles)
            let back = now.map { filled($0, from: held, kind: id.kind) } ?? held
            return back == now ? nil : SyncWrite(id: id, value: back)
        }
    }

    /// `now` with each part it leaves at the default given back from `held`. A tone's own parts come back together.
    private static func filled(_ now: SyncValue, from held: SyncValue, kind: SyncKind) -> SyncValue {
        func decoded<Value: Decodable>(_ value: SyncValue) -> Value? { try? JSONDecoder().decode(Value.self, from: value.bytes) }
        switch kind {
        case .contextStyle:
            guard var style: Style = decoded(now), let old: Style = decoded(held) else { return now }
            style.tone = style.tone ?? old.tone
            style.level = style.level ?? old.level
            return SyncFile.encode(style) ?? now
        case .appRule, .siteRule:
            guard var rule: Rule = decoded(now), let old: Rule = decoded(held) else { return now }
            if rule.capitalisation == nil {
                (rule.capitalisation, rule.endingPunctuation, rule.excited) = (old.capitalisation, old.endingPunctuation, old.excited)
            }
            rule.level = rule.level ?? old.level
            rule.instructions = rule.instructions ?? old.instructions
            return SyncFile.encode(rule) ?? now
        default: return now
        }
    }

    /// Whether a document that held any of `read` is gone, so reading it now would give defaults and deletes for them. Memory
    /// doesn't have them all: on a first sync it has none.
    static func isGone(_ read: SyncLocalState, in defaults: UserDefaults) -> Bool {
        let unset = records(AppCleanupStyles())
        return missing(in: defaults).contains { kind in
            guard case .records(let records) = read[kind] else { return false }
            return records.contains { unset[kind]?[$0.key] != $0.value }
        }
    }

    /// The kinds whose document, or list in it, isn't there, or was saved over while it was gone or couldn't be read.
    private static func missing(in defaults: UserDefaults) -> Set<SyncKind> {
        var gone = noted(in: defaults)
        if let data = defaults.data(forKey: AppCleanupStyles.preferenceKey) {
            let document = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if document?["websites"] == nil { gone.insert(.siteRule) }
        } else {
            gone.formUnion([.appRule, .siteRule])
        }
        if defaults.object(forKey: StyleContexts.preferenceKey) == nil { gone.formUnion([.contextStyle, .contextMember]) }
        return gone
    }

    // MARK: Writing

    /// `styles` with every write it can keep exactly. One it can't, from a newer version or a damaged record, is left out alone.
    static func applying(_ writes: [SyncWrite], to styles: AppCleanupStyles) -> AppCleanupStyles {
        var result = styles
        for write in writes {
            var next = result
            apply(write, to: &next)
            if value(write.id, in: next) == write.value { result = next }
        }
        return result
    }

    private static func apply(_ write: SyncWrite, to styles: inout AppCleanupStyles) {
        let key = write.id.key
        func decoded<Value: Decodable>(_ type: Value.Type) -> Value? { write.value.flatMap { try? JSONDecoder().decode(type, from: $0.bytes) } }
        switch write.id.kind {
        case .appRule:
            guard write.value != nil else { return styles.remove(bundleID: key) }
            guard let rule = decoded(Rule.self), let appName = rule.appName else { return }
            try? styles.set(
                bundleID: key, appName: appName, style: style(rule), level: rule.level.flatMap(CleanupLevel.init(rawValue:)),
                instructions: rule.instructions)
        case .siteRule:
            guard write.value != nil else { return styles.removeWebsite(domain: key) }
            guard let rule = decoded(Rule.self) else { return }
            try? styles.setWebsite(
                domain: key, style: style(rule), level: rule.level.flatMap(CleanupLevel.init(rawValue:)), instructions: rule.instructions)
        case .contextStyle:
            guard let id = StyleContextID(rawValue: key), let new = decoded(Style.self) else { return }
            var configs = styles.contexts.configs
            var config = styles.contexts.config(id)
            config.tone = new.tone
            config.level = new.level
            guard isKnown(config, in: id) else { return }
            configs[id] = config
            styles.contexts.replaceConfigs(configs)
        case .contextMember:
            let new = decoded(Member.self)
            guard write.value == nil || new != nil else { return }
            apply(key, new, to: &styles.contexts)
        default: break
        }
    }

    /// A tone needs both its parts; a value with one reads back differently and is left out.
    private static func style(_ rule: Rule) -> StyleOptions? {
        guard let capitalisation = rule.capitalisation.flatMap(Capitalisation.init(rawValue:)),
            let ending = rule.endingPunctuation.flatMap(EndingPunctuation.init(rawValue:))
        else { return nil }
        return StyleOptions(capitalisation: capitalisation, endingPunctuation: ending, excited: rule.excited ?? false)
    }

    /// Nil takes the record out.
    private static func apply(_ key: String, _ new: Member?, to contexts: inout StyleContexts) {
        let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        let name = parts[1]
        var configs = contexts.configs
        let target = new?.context.flatMap(StyleContextID.init(rawValue:))
        switch parts[0] {
        case "app", "site":
            if new != nil, target?.hasList != true { return }
            // One place for it, keeping the one it has where the context is the same.
            for id in StyleContextID.allCases where id != target {
                configs[id]?.apps.removeAll { parts[0] == "app" && $0.bundleID == name }
                configs[id]?.sites.removeAll { parts[0] == "site" && $0 == name }
            }
            guard let target else { break }
            var config = configs[target] ?? StyleContextConfig()
            if parts[0] == "site" {
                if !config.sites.contains(name), AppCleanupStyles.normalizedDomain(name) == name { config.sites.append(name) }
            } else if let appName = new?.appName {
                let added = StyleContextConfig.AddedApp(bundleID: name, appName: appName)
                if let index = config.apps.firstIndex(where: { $0.bundleID == name }) {
                    config.apps[index] = added
                } else {
                    config.apps.append(added)
                }
            }
            configs[target] = config
        case "removed":
            guard let (id, mark) = removal(name) else { return }
            var config = configs[id] ?? StyleContextConfig()
            var taken = marks(config.removed, in: id)
            // Already as wanted, so what's saved stays as it is.
            guard taken.contains(mark) != (new != nil) else { return }
            if new == nil { taken.removeAll { $0 == mark } } else { taken.append(mark) }
            config.removed = removed(taken, in: id)
            configs[id] = config
        default: return
        }
        contexts.replaceConfigs(configs)
    }
}
