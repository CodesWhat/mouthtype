import Foundation
import Observation

/// The state behind the Settings file row and the import sheet.
@MainActor @Observable final class SettingsTransferModel {
    @ObservationIgnored private unowned let settings: SettingsModel
    var showingImport = false
    private(set) var fileName = ""
    private(set) var plan: SettingsImportPlan?
    /// Why the file was refused or the import failed.
    private(set) var error: String?
    /// Says the preview was worked out again since it was last shown.
    private(set) var notice: String?
    /// Why the app couldn't import when last asked. The app's own work isn't observable, so the button asks again.
    private(set) var blocked: String?
    private(set) var result: SettingsImportResult?
    /// What the last export did, shown in the row.
    private(set) var exportMessage: String?
    @ObservationIgnored private var file: SettingsFile?

    init(settings: SettingsModel) {
        self.settings = settings
    }

    /// Why importing is off for now, or nil.
    var blockReason: String? {
        if let reason = settings.importBlocker() { return reason }
        if settings.spellings?.isDirty == true { return "Save or discard the spelling you're editing first." }
        if settings.phrases?.isDirty == true || settings.hasSpokenSendDraft { return "Save or discard the phrase you're editing first." }
        if !settings.unsavedInstructions.isEmpty { return "Save or discard the cleanup instructions you're editing first." }
        return nil
    }

    var canImport: Bool {
        guard let plan, result == nil else { return false }
        return plan.problem == nil && !plan.isEmpty
    }

    func export(to url: URL) {
        do {
            try SettingsTransferEngine.export(from: settings).write(to: url, options: .atomic)
            exportMessage = "Saved \(url.lastPathComponent)."
        } catch {
            exportMessage = "Could not export: \(error.localizedDescription)"
        }
    }

    func previewImport(fileURL: URL) {
        do {
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            previewImport(data: try handle.read(upToCount: SettingsFile.maximumBytes + 1) ?? Data(), fileName: fileURL.lastPathComponent)
        } catch {
            cancelImport()
            fileName = fileURL.lastPathComponent
            self.error = error.localizedDescription
            showingImport = true
        }
    }

    func previewImport(data: Data, fileName: String) {
        cancelImport()
        self.fileName = fileName
        showingImport = true
        do {
            let parsed = try SettingsFile.parse(data)
            file = parsed
            plan = SettingsTransferEngine.plan(parsed, for: settings)
            blocked = blockReason
        } catch { self.error = error.localizedDescription }
    }

    /// Applies the preview on screen. When anything it was worked out from has changed, shows the new one instead.
    func confirmImport() {
        guard canImport, let file, let shown = plan else { return }
        blocked = blockReason
        guard blocked == nil else { return }
        let fresh = SettingsTransferEngine.plan(file, for: settings)
        guard fresh == shown else {
            plan = fresh
            error = nil
            notice = "Your settings, spellings or phrases changed. Check the list again, then import."
            return
        }
        do {
            result = try SettingsTransferEngine.apply(fresh, to: settings)
            error = nil
            notice = nil
        } catch {
            self.error = "Your settings weren't changed. \(error.localizedDescription)"
            plan = SettingsTransferEngine.plan(file, for: settings)
        }
    }

    func cancelImport() {
        showingImport = false
        fileName = ""
        file = nil
        plan = nil
        error = nil
        notice = nil
        blocked = nil
        result = nil
    }
}
