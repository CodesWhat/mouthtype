import Foundation
import MouthtypeCore
import Observation

/// The draft behind the "Your transforms" card on the Transforms page: the saved list plus one name and instruction being
/// typed. Validation is `CustomTransform.make`, so the sheet and the store agree on what saves.
@MainActor @Observable final class CustomTransformEditor {
    private let store: CustomTransformStore
    private(set) var items: [CustomTransform] = []
    private(set) var original: CustomTransform?
    var name = ""
    var instruction = ""
    private(set) var error: String?
    private(set) var loadFailed = false
    /// True while its New or Edit sheet is up.
    private(set) var isEditing = false
    /// Called after the saved list changes, so a menu built from it can refresh.
    @ObservationIgnored var onChanged: () -> Void = {}

    var isDirty: Bool { name != (original?.name ?? "") || instruction != (original?.instruction ?? "") }
    var canSave: Bool {
        !loadFailed && isDirty && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var atLimit: Bool { items.count >= CustomTransform.maxCount }

    init(store: CustomTransformStore) {
        self.store = store
        reload()
    }

    func reload() {
        guard !isDirty else { return }
        do {
            items = try store.all()
            loadFailed = false
            error = nil
            if let original { setDraft(items.first { $0.id == original.id }) }
        } catch {
            self.error = error.localizedDescription
            loadFailed = true
        }
    }

    func select(_ transform: CustomTransform) {
        guard !isDirty else { return }
        setDraft(transform)
        isEditing = true
        error = nil
    }

    func newTransform() {
        guard !isDirty else { return }
        setDraft(nil)
        isEditing = true
        error = nil
    }

    func cancel() {
        setDraft(original)
        error = nil
        isEditing = false
    }

    /// The sheet went away with its page, which keeps the draft.
    func endEditing() { isEditing = false }

    func save() {
        guard canSave else { return }
        do {
            let saved = try store.save(name: name, instruction: instruction, replacing: original?.id)
            setDraft(saved)
            reload()
            onChanged()
        } catch { self.error = error.localizedDescription }
    }

    /// The sheet's Delete. It takes out the saved transform and drops any draft typed over it, so the sheet asks first when there is
    /// one. Returns how to put the transform back, or nil when nothing was deleted.
    @discardableResult
    func delete() -> DeletedItem? {
        guard !loadFailed, let original else { return nil }
        do {
            let removed = try store.remove(id: original.id)
            setDraft(nil)
            reload()
            onChanged()
            return removed.map { deleted($0) }
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    /// The trash on a transform's row, which leaves the draft alone.
    @discardableResult
    func delete(_ transform: CustomTransform) -> DeletedItem? {
        guard !isDirty, !loadFailed else { return nil }
        do {
            let removed = try store.remove(id: transform.id)
            reload()
            onChanged()
            return removed.map { deleted($0) }
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    private func deleted(_ removed: CustomTransformStore.Removed) -> DeletedItem {
        DeletedItem(name: removed.transform.name) { [self] in
            do {
                try store.restore(removed)
                reload()
                onChanged()
                return nil
            } catch {
                return error.localizedDescription
            }
        }
    }

    private func setDraft(_ transform: CustomTransform?) {
        original = transform
        name = transform?.name ?? ""
        instruction = transform?.instruction ?? ""
    }
}
