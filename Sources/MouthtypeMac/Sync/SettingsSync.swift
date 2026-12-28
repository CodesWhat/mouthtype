import Foundation
import MouthtypeCore

/// The settings in `PortableSettings` as sync records, keyed by name, but for the style rules and contexts, which are `StyleSync`'s
/// kinds and share this area and its memory. A setting is never deleted: at its default with nothing in memory it has no record, so a new Mac takes what the others have, and once memory
/// holds it, it's always reported. It's all on the main actor, so nothing comes between the check and the writes.
@MainActor final class SettingsSync: SyncArea {
    /// The newest app version that has synced these preferences. Memory without it is about preferences that have since been erased.
    nonisolated static let readKey = "syncSettingsRead"
    nonisolated static let fileName = "sync-memory-settings.json"
    /// Their default comes from the Mac itself, so they always have a record.
    private static let alwaysRecorded: Set<String> = ["language.autoDetect"]
    /// Synced as kinds of their own.
    private static let separate: Set<String> = ["style.appRules", "style.contexts"]
    /// A setting that isn't turned on, or added to, when one it needs came with it and didn't take.
    private static let needs = ["send.byVoice": ["send.byVoicePhrases", "send.shortcut"], "send.apps": ["send.shortcut"]]

    static var settings: [PortableSetting] { PortableSettings.all.filter { !separate.contains($0.name) } }

    private let model: SettingsModel
    private let appVersion: String
    private let isFileQueueBusy: @MainActor () -> Bool
    private let flush: @MainActor () -> Bool
    /// What each setting reads as with nothing saved. The suite is never written.
    private lazy var unset: [String: SyncValue] = {
        guard let empty = UserDefaults(suiteName: "mouthtype.sync.unset") else { return [:] }
        return Dictionary(uniqueKeysWithValues: Self.settings.compactMap { setting in Self.value(setting, in: empty).map { (setting.name, $0) } })
    }()

    init(
        model: SettingsModel, isFileQueueBusy: @escaping @MainActor () -> Bool, appVersion: String = AppInfo.version,
        flush: (@MainActor () -> Bool)? = nil
    ) {
        self.model = model
        self.appVersion = appVersion
        self.isFileQueueBusy = isFileQueueBusy
        let defaults = model.defaults
        self.flush = flush ?? { defaults.synchronize() }
    }

    /// A runner for these settings, with its memory in `folder`.
    func runner(
        folder: URL, transport: any SyncTransport, hardwareID: String, now: @escaping @Sendable () -> Date = { Date() }
    ) -> SyncRunner {
        SyncRunner(area: self, memoryFolder: folder, transport: transport, hardwareID: hardwareID, now: now) { await self.canApply }
    }

    /// The same things that block a settings import (dictation, a shortcut being recorded, an unsaved draft and so on), and a file
    /// transcription, which keeps the speaker setting.
    var canApply: Bool { model.transfer.blockReason == nil && !isFileQueueBusy() }

    nonisolated var memoryFileName: String { Self.fileName }

    @MainActor func read(_ memory: SyncMemory, step: @Sendable (SyncRunner.Step) throws -> Void) async throws -> SyncLocalState? {
        let mark = model.defaults.object(forKey: Self.readKey) as? String
        // An older app can't read all a newer one saved, and the default it shows instead would be sent as the user's choice.
        if let mark, Self.isNewer(mark, than: appVersion) { throw SyncStop.newerMemory(SyncMemory.currentFormat) }
        // Nothing is lost elsewhere by starting over, since a first sync only adds.
        if mark == nil, memory != SyncMemory(macID: memory.macID) { return nil }
        if mark != appVersion { model.defaults.set(appVersion, forKey: Self.readKey) }
        putBackStyles(memory)
        // A value that was set reads the same whether or not it reached the disk.
        if !flush() { throw SyncStop.unconfirmed }
        StyleSync.clearLost(memory, in: model.defaults)
        return state(memory)
    }

    @MainActor func write(_ plan: SyncPlan, step: @Sendable (SyncRunner.Step) throws -> Void) async throws -> SyncWriteResult {
        // Preferences erased since they were read: nothing is written or sent, and the next read starts over as a first sync.
        guard model.defaults.object(forKey: Self.readKey) != nil else {
            return .stale(Dictionary(uniqueKeysWithValues: ([.setting] + StyleSync.kinds).map { ($0, .unreadable) }))
        }
        // What this run has read stays reported, so going back to a default is an edit and never a delete.
        let local = state(plan.beforeWriting, alsoReporting: plan.read)
        guard plan.stillApplies(to: local), plan.writes.isEmpty || canApply else {
            // What was reread goes into memory, so it has to be on the disk first.
            guard flush() else { throw SyncStop.unconfirmed }
            return .stale(local)
        }
        if plan.writes.isEmpty {
            // Nothing in memory says this was done, so it needs no flush: a later run does it again.
            keepAppsInOneContext(local)
            return .wrote([])
        }
        apply(plan.writes.filter { $0.id.kind == .setting })
        applyStyles(plan.writes.filter { $0.id.kind != .setting })
        // Read back, so what a setter refused is left out and tried again next run.
        let styles = StyleSync.read(model.defaults)
        let verified = plan.writes.filter { write in
            switch write.id.kind {
            case .setting:
                // A delete marker is never applied, whatever the name.
                guard let value = write.value, let setting = Self.settings.first(where: { $0.name == write.id.key }) else { return false }
                return Self.value(setting, in: model.defaults) == value
            case .contextStyle where write.value == nil: return false
            default: return styles.map { StyleSync.value(write.id, in: $0) == write.value } == true
            }
        }
        keepAppsInOneContext(local)
        guard flush() else { throw SyncStop.unconfirmed }
        try step(.wrote(.setting))
        return .wrote(Set(verified.map(\.id)))
    }

    nonisolated func discardMarkers(after deleteMemory: () throws -> Void) throws { try deleteMemory() }

    private func state(_ memory: SyncMemory, alsoReporting read: SyncLocalState = [:]) -> SyncLocalState {
        var settings: [String: SyncValue] = [:]
        // Saved values that can't be read leave what memory holds.
        for setting in Self.settings { settings[setting.name] = Self.value(setting, in: model.defaults) }
        var local: SyncLocalState = [.setting: .records(neverDeleted(.setting, settings, unset: unset, memory, read))]
        // What couldn't be put back, or went after this run read it, is left alone, since what's missing wasn't deleted.
        guard let styles = StyleSync.read(model.defaults), StyleSync.lost(memory, from: styles, in: model.defaults).isEmpty,
            !StyleSync.isGone(read, in: model.defaults)
        else {
            for kind in StyleSync.kinds { local[kind] = .unreadable }
            return local
        }
        for (kind, records) in StyleSync.records(styles) {
            let unset = StyleSync.records(AppCleanupStyles())[kind] ?? [:]
            local[kind] = .records(kind == .contextStyle ? neverDeleted(kind, records, unset: unset, memory, read) : records)
        }
        return local
    }

    /// A name at its default with nothing in memory has no record. Once memory or this run has held one it's always reported, so
    /// going back to a default is an edit and never a delete.
    private func neverDeleted(
        _ kind: SyncKind, _ current: [String: SyncValue], unset: [String: SyncValue], _ memory: SyncMemory, _ read: SyncLocalState
    ) -> [String: SyncValue] {
        var records: [String: SyncValue] = [:]
        // A name this version doesn't know is reported as memory holds it, so an older app never deletes a newer app's setting.
        for (id, entry) in memory.entries where id.kind == kind { records[id.key] = entry.record.value }
        // A value chosen here that a refused or unconfirmed write would have replaced is only in memory's note of that write.
        var chosen = Set(memory.replacing.filter { $0.kind == kind }.map(\.key))
        if case .records(let before) = read[kind] { chosen.formUnion(before.keys) }
        for (name, value) in current
        where records[name] != nil || value != unset[name] || chosen.contains(name) || Self.alwaysRecorded.contains(name) {
            records[name] = value
        }
        return records
    }

    /// Takes an app out of a built-in list when another context lists it too. It's this Mac's own edit, made after anything that
    /// arrived has read back, and the next run sends it. Not while the contexts are unreadable or something in them was lost.
    private func keepAppsInOneContext(_ local: SyncLocalState) {
        guard canApply, local[.contextMember] != .unreadable, let styles = StyleSync.read(model.defaults) else { return }
        let kept = StyleSync.keepingOutListedElsewhere(in: styles)
        if kept != styles { save(kept) }
    }

    /// Saves the rules and contexts once, with every change that can be kept exactly.
    private func applyStyles(_ writes: [SyncWrite]) {
        guard !writes.isEmpty, let saved = StyleSync.read(model.defaults) else { return }
        let styles = StyleSync.applying(writes, to: saved)
        if styles != saved { save(styles) }
    }

    /// Gives a lost document what memory holds, as a lost library gets its file back: without asking `canApply`, and all or
    /// nothing.
    private func putBackStyles(_ memory: SyncMemory) {
        guard let saved = StyleSync.read(model.defaults) else { return }
        let writes = StyleSync.lost(memory, from: saved, in: model.defaults)
        let styles = StyleSync.applying(writes, to: saved)
        guard !writes.isEmpty, writes.allSatisfy({ StyleSync.value($0.id, in: styles) == $0.value }) else { return }
        save(styles)
    }

    private func save(_ styles: AppCleanupStyles) {
        model.dropUnchangedDrafts()
        // What fails to save reads back as before, and is left out. Sync only saves what's complete or had nothing to lose, so
        // it notes no loss.
        try? styles.save(to: model.defaults, notingLoss: false)
        model.reloadAppStyles()
    }

    /// Goes through settings import, for its order, its naming of the dictation shortcut's key and its refusals of clashes. An
    /// incoming value is left out when it can't be kept exactly; a saved one is never changed to make room.
    private func apply(_ writes: [SyncWrite]) {
        var file = SettingsFile()
        for write in writes {
            guard let value = write.value, let setting = Self.settings.first(where: { $0.name == write.id.key }),
                let decoded = fileValue(value, for: setting)
            else { continue }
            file.settings[setting.name] = decoded
        }
        let changes = SettingsTransferEngine.plan(file, for: model).changes
        var isShortcutRefused = false
        var isModelReady = false
        for change in changes {
            guard let setting = PortableSettings.named(change.name), !(isShortcutRefused && change.name.hasPrefix("shortcut.")),
                !isMissingWhatItNeeds(change, from: writes)
            else { continue }
            // The setters compare with what the model holds, so it has to match what is saved.
            if !isModelReady {
                model.dropUnchangedDrafts()
                model.refresh()
                isModelReady = true
            }
            if setting.apply(change.value, model) != nil, change.name == PortableSettings.dictationShortcutName { isShortcutRefused = true }
        }
    }

    /// Turning a setting off, or only taking from its list, needs nothing.
    private func isMissingWhatItNeeds(_ change: SettingsImportPlan.Change, from writes: [SyncWrite]) -> Bool {
        switch (change.currentValue, change.value) {
        case (_, .bool(false)): return false
        case (.array(let saved), .array(let incoming)) where incoming.allSatisfy(saved.contains): return false
        default: break
        }
        return (Self.needs[change.name] ?? []).contains { needed in
            guard let setting = Self.settings.first(where: { $0.name == needed }),
                let incoming = writes.first(where: { $0.id.key == needed })
            else { return false }
            return Self.value(setting, in: model.defaults) != incoming.value
        }
    }

    /// Whether `version` comes after `other`: by the numbers, and then a release after its own prereleases. A build with no
    /// number is the oldest.
    private static func isNewer(_ version: String, than other: String) -> Bool {
        let a = version.split(separator: "-", maxSplits: 1), b = other.split(separator: "-", maxSplits: 1)
        var x = (a.first ?? "").split(separator: ".").map { Int($0) ?? 0 }, y = (b.first ?? "").split(separator: ".").map { Int($0) ?? 0 }
        let count = max(x.count, y.count)
        x += repeatElement(0, count: count - x.count)
        y += repeatElement(0, count: count - y.count)
        if x != y { return y.lexicographicallyPrecedes(x) }
        if a.count == 2, b.count == 2 { return a[1].compare(b[1], options: .numeric) == .orderedDescending }
        return a.count < b.count
    }

    /// The value as a settings file would carry it. Nil when this version wouldn't save it as the same bytes.
    private func fileValue(_ value: SyncValue, for setting: PortableSetting) -> SettingsValue? {
        guard var decoded = try? JSONDecoder().decode(SettingsValue.self, from: value.bytes) else { return nil }
        if setting.name == PortableSettings.dictationShortcutName, case .object(var fields) = decoded,
            case .int(let code) = fields["keyCode"], let code = UInt16(exactly: code)
        {
            // The record has no key name, and one is needed to pass. Import then names the key from this Mac's keyboard.
            fields["keyName"] = .string(ShortcutKeyNames.name(for: code))
            decoded = .object(fields)
        }
        guard let valid = setting.validate(decoded), Self.syncValue(valid, for: setting) == value, !Self.isPaddedFont(valid, setting)
        else { return nil }
        return decoded
    }

    /// A font family with spaces around it. Import takes one, but saving a part's font trims it, so sync leaves both alone.
    private static func isPaddedFont(_ value: SettingsValue, _ setting: PortableSetting) -> Bool {
        guard case .object(let fields) = value else { return false }
        let families: [SettingsValue] =
            switch setting.name {
            case "text.font": fields["family"].map { [$0] } ?? []
            case "text.roleFonts": Array(fields.values)
            default: []
            }
        return families.contains {
            guard case .string(let family) = $0 else { return false }
            return family != family.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func value(_ setting: PortableSetting, in defaults: UserDefaults) -> SyncValue? {
        setting.read(defaults).flatMap { syncValue($0, for: setting) }
    }

    /// The dictation shortcut is only its keys: what they're called depends on the keyboard. Text is composed, so two spellings
    /// of one accent are the same record.
    private static func syncValue(_ value: SettingsValue, for setting: PortableSetting) -> SyncValue? {
        var value = value
        if setting.name == PortableSettings.dictationShortcutName, case .object(var fields) = value {
            fields["keyName"] = nil
            value = .object(fields)
        }
        return SyncFile.encode(composed(value))
    }

    private static func composed(_ value: SettingsValue) -> SettingsValue {
        switch value {
        case .string(let text): .string(text.precomposedStringWithCanonicalMapping)
        case .array(let values): .array(values.map(composed))
        case .object(let fields):
            .object(
                Dictionary(fields.map { ($0.key.precomposedStringWithCanonicalMapping, composed($0.value)) }) { first, _ in first })
        default: value
        }
    }
}
