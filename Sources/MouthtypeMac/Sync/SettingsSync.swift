import Foundation
import MouthtypeCore

/// The settings in `PortableSettings` as sync records, keyed by name, but for the style rules and contexts. A setting is never
/// deleted: at its default with nothing in memory it has no record, so a new Mac takes what the others have, and once memory
/// holds it, it's always reported. It's all on the main actor, so nothing comes between the check and the writes.
@MainActor final class SettingsSync: SyncArea {
    /// In defaults once sync has read them. Memory without it is about preferences that have since been erased.
    nonisolated static let readKey = "syncSettingsRead"
    nonisolated static let fileName = "sync-memory-settings.json"
    /// Their default comes from the Mac itself, so they always have a record.
    private static let alwaysRecorded: Set<String> = ["language.autoDetect"]
    /// Synced as kinds of their own.
    private static let separate: Set<String> = ["style.appRules", "style.contexts"]

    static var settings: [PortableSetting] { PortableSettings.all.filter { !separate.contains($0.name) } }

    private let model: SettingsModel
    private let isFileQueueBusy: @MainActor () -> Bool
    private let flush: @MainActor () -> Bool
    /// What each setting reads as with nothing saved. The suite is never written.
    private lazy var unset: [String: SyncValue] = {
        guard let empty = UserDefaults(suiteName: "mouthtype.sync.unset") else { return [:] }
        return Dictionary(uniqueKeysWithValues: Self.settings.compactMap { setting in Self.value(setting, in: empty).map { (setting.name, $0) } })
    }()

    init(model: SettingsModel, isFileQueueBusy: @escaping @MainActor () -> Bool, flush: (@MainActor () -> Bool)? = nil) {
        self.model = model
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
        let isMarked = model.defaults.bool(forKey: Self.readKey)
        // Nothing is lost elsewhere by starting over, since a first sync only adds.
        if !isMarked, memory != SyncMemory(macID: memory.macID) { return nil }
        if !isMarked { model.defaults.set(true, forKey: Self.readKey) }
        // A value that was applied reads the same whether or not it reached the disk.
        if !isMarked || memory.isWriting, !flush() { throw SyncStop.unconfirmed }
        return [.setting: .records(records(memory))]
    }

    @MainActor func write(_ plan: SyncPlan, step: @Sendable (SyncRunner.Step) throws -> Void) async throws -> SyncWriteResult {
        // What this run has read stays reported, so going back to a default is an edit and never a delete.
        var read: Set<String> = []
        if case .records(let records) = plan.read[.setting] { read = Set(records.keys) }
        let local: SyncLocalState = [.setting: .records(records(plan.beforeWriting, alsoReporting: read))]
        guard plan.stillApplies(to: local), plan.writes.isEmpty || canApply else { return .stale(local) }
        if plan.writes.isEmpty { return .wrote([]) }
        apply(plan.writes)
        // Read back, so what a setter refused is left out and tried again next run.
        // A delete marker is never applied, whatever the name.
        let verified = plan.writes.filter { write in
            guard let value = write.value, let setting = Self.settings.first(where: { $0.name == write.id.key }) else { return false }
            return Self.value(setting, in: model.defaults) == value
        }
        guard flush() else { throw SyncStop.unconfirmed }
        try step(.wrote(.setting))
        return .wrote(Set(verified.map(\.id)))
    }

    nonisolated func discardMarkers(after deleteMemory: () throws -> Void) throws { try deleteMemory() }

    private func records(_ memory: SyncMemory, alsoReporting read: Set<String> = []) -> [String: SyncValue] {
        var records: [String: SyncValue] = [:]
        // A name this version doesn't know is reported as memory holds it, so an older app never deletes a newer app's setting.
        for (id, entry) in memory.entries where id.kind == .setting { records[id.key] = entry.record.value }
        for setting in Self.settings {
            let name = setting.name
            let held = records[name]
            // Saved values that can't be read leave what memory holds.
            guard let current = Self.value(setting, in: model.defaults) else { continue }
            // So does a default that only stands in for a newer app's value, saved here before a downgrade.
            if current == unset[name], let held, !Self.isValid(held, for: setting) { continue }
            if held != nil || current != unset[name] || read.contains(name) || Self.alwaysRecorded.contains(name) {
                records[name] = current
            }
        }
        return records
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
        // The setters compare with what the model holds, so it has to match what is saved.
        model.dropUnchangedDrafts()
        model.refresh()
        var isShortcutRefused = false
        for change in SettingsTransferEngine.plan(file, for: model).changes {
            guard let setting = PortableSettings.named(change.name), !(isShortcutRefused && change.name.hasPrefix("shortcut.")) else { continue }
            if setting.apply(change.value, model) != nil, change.name == PortableSettings.dictationShortcutName { isShortcutRefused = true }
        }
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
        guard let valid = setting.validate(decoded), Self.syncValue(valid, for: setting) == value else { return nil }
        return decoded
    }

    private static func isValid(_ value: SyncValue, for setting: PortableSetting) -> Bool {
        // A shortcut's record has no key name to check it with, so it's always taken as one this version knows.
        if setting.name == PortableSettings.dictationShortcutName { return true }
        guard let decoded = try? JSONDecoder().decode(SettingsValue.self, from: value.bytes), let valid = setting.validate(decoded)
        else { return false }
        return SyncFile.encode(valid) == value
    }

    private static func value(_ setting: PortableSetting, in defaults: UserDefaults) -> SyncValue? {
        setting.read(defaults).flatMap { syncValue($0, for: setting) }
    }

    /// The dictation shortcut is only its keys: what they're called depends on the keyboard.
    private static func syncValue(_ value: SettingsValue, for setting: PortableSetting) -> SyncValue? {
        var value = value
        if setting.name == PortableSettings.dictationShortcutName, case .object(var fields) = value {
            fields["keyName"] = nil
            value = .object(fields)
        }
        return SyncFile.encode(value)
    }
}
