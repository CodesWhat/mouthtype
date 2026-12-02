import AppKit
import Foundation
import Testing
import MouthtypeCore
@testable import MouthtypeMac

@MainActor private final class CustomEditor: SelectionEditing {
    let selected = SelectedText(pid: 7, element: nil, range: NSRange(location: 0, length: 13), text: "eggs and milk")
    var replaced: [String] = []
    func capture() throws -> SelectedText { selected }
    func replace(_ original: SelectedText, with replacement: String) -> Bool {
        replaced.append(replacement)
        return true
    }
}

@MainActor private final class CustomTransformer: SelectionTransforming {
    var reason: String?
    var output = "- eggs\n- milk"
    var error: Error?
    var builtInCalls: [TextTransform] = []
    var customCalls: [(CustomTransform, String)] = []
    var transformUnavailableReason: String? { reason }
    func transform(_ transform: TextTransform, text: String) async throws -> String {
        builtInCalls.append(transform)
        return "built-in"
    }
    func transform(custom: CustomTransform, text: String) async throws -> String {
        customCalls.append((custom, text))
        if let error { throw error }
        return output
    }
}

@MainActor private func settled(_ model: SelectionCleanupModel) async {
    await pollUntil { !model.isTransforming }
}

private let bullets = CustomTransform(id: "b", name: "Bullet list", instruction: "Turn this into a bullet list.")
private let spanish = CustomTransform(id: "s", name: "Spanish", instruction: "Translate to Spanish.")

@MainActor @Suite struct CustomTransformSelectionTests {
    @Test func aSavedInstructionRewritesTheSelectionAndAcceptReplacesIt() async {
        let editor = CustomEditor()
        let transformer = CustomTransformer()
        let model = SelectionCleanupModel(editor: editor, transformer: transformer, customTransforms: { [bullets, spanish] })
        await model.prepare(custom: bullets)
        #expect(model.isTransforming && !model.canAccept && model.isAITransform && model.transform == nil)
        await settled(model)
        #expect(transformer.customCalls.count == 1 && transformer.customCalls[0].0 == bullets)
        #expect(transformer.customCalls[0].1 == "eggs and milk" && transformer.builtInCalls.isEmpty)
        #expect(model.result == "- eggs\n- milk" && model.canAccept && model.customTransform == bullets)
        #expect(model.message.contains("Bullet list"))
        model.accept()
        #expect(editor.replaced == ["- eggs\n- milk"] && model.submitted && model.message.contains("Cmd-Z"))
    }

    @Test func thePanelOffersTheSavedTransformsOnceItPrepares() async {
        let model = SelectionCleanupModel(editor: CustomEditor(), transformer: CustomTransformer(), customTransforms: { [bullets, spanish] })
        #expect(model.customTransforms.isEmpty)
        await model.prepare()
        #expect(model.customTransforms == [bullets, spanish] && !model.isAITransform)
    }

    @Test func switchingBetweenBuiltInAndCustomKeepsExactlyOneActive() async {
        let transformer = CustomTransformer()
        let model = SelectionCleanupModel(editor: CustomEditor(), transformer: transformer, customTransforms: { [bullets, spanish] })
        await model.prepare(custom: bullets)
        await settled(model)
        model.choose(.shorter)
        await settled(model)
        #expect(model.transform == .shorter && model.customTransform == nil)
        model.choose(custom: spanish)
        await settled(model)
        #expect(model.transform == nil && model.customTransform == spanish)
        model.chooseBasic()
        #expect(!model.isAITransform && model.customTransform == nil && !model.canRetry)
    }

    @Test func retryRerunsTheSameCustomTransformOnTheOriginal() async {
        let transformer = CustomTransformer()
        let model = SelectionCleanupModel(editor: CustomEditor(), transformer: transformer)
        await model.prepare(custom: spanish)
        await settled(model)
        transformer.output = "huevos y leche"
        #expect(model.canRetry)
        model.retry()
        await settled(model)
        #expect(model.result == "huevos y leche")
        #expect(transformer.customCalls.map(\.0) == [spanish, spanish] && transformer.customCalls[1].1 == "eggs and milk")
    }

    @Test func aRefusalShowsItsReasonAndLeavesNothingToAccept() async {
        let transformer = CustomTransformer()
        transformer.error = CleanerError.unavailable(reason: "The model couldn’t make that edit. The text is unchanged.")
        let editor = CustomEditor()
        let model = SelectionCleanupModel(editor: editor, transformer: transformer)
        await model.prepare(custom: bullets)
        await settled(model)
        #expect(model.message == "The model couldn’t make that edit. The text is unchanged.")
        #expect(model.result.isEmpty && !model.canAccept && editor.replaced.isEmpty)
    }

    @Test func aMissingModelBlocksACustomTransformLikeTheBuiltIns() async {
        let transformer = CustomTransformer()
        transformer.reason = "AI transforms need the model."
        let model = SelectionCleanupModel(editor: CustomEditor(), transformer: transformer)
        await model.prepare(custom: bullets)
        #expect(model.message == "AI transforms need the model." && !model.hasPreview && transformer.customCalls.isEmpty)
    }

    @Test func aTransformerWithoutCustomSupportFailsInsteadOfRunningABuiltIn() async {
        @MainActor final class BuiltInOnly: SelectionTransforming {
            var transformUnavailableReason: String? { nil }
            func transform(_ transform: TextTransform, text: String) async throws -> String { "x" }
        }
        let model = SelectionCleanupModel(editor: CustomEditor(), transformer: BuiltInOnly())
        await model.prepare(custom: bullets)
        await settled(model)
        #expect(model.result.isEmpty && !model.canAccept)
    }
}

@MainActor @Suite(.serialized) struct CustomTransformMenuTests {
    private func titles(_ menu: NSMenu) -> [String] { menu.items.map { $0.isSeparatorItem ? "-" : $0.title } }

    @Test func savedTransformsAppearAfterTheBuiltInsAndOpenOnClick() async throws {
        // performActionForItem dispatches through NSApp, which only exists once something has created the shared application.
        _ = NSApplication.shared
        var opened: [CustomTransform] = []
        let section = TransformSelectionMenuSection(
            open: { _ in }, editTransforms: {}, customTransforms: { [bullets, spanish] }, openCustom: { opened.append($0) })
        let menu = try #require(section.items[0].submenu)
        #expect(
            titles(menu) == [
                "Clean up", "Fix grammar", "Make shorter", "More formal", "More casual", "-", "Bullet list", "Spanish", "-", "Edit Transforms…",
            ])
        let index = try #require(menu.items.firstIndex { $0.title == "Spanish" })
        #expect(menu.items[index].isEnabled)
        menu.performActionForItem(at: index)
        await pollUntil { !opened.isEmpty }
        #expect(opened == [spanish])
        // The menu item's target is unowned, so the section has to outlive the click.
        withExtendedLifetime(section) {}
    }

    @Test func withNoSavedTransformsTheMenuIsUnchanged() throws {
        let section = TransformSelectionMenuSection(open: { _ in }, editTransforms: {})
        let menu = try #require(section.items[0].submenu)
        #expect(titles(menu) == ["Clean up", "Fix grammar", "Make shorter", "More formal", "More casual", "-", "Edit Transforms…"])
    }

    @Test func savedTransformsDisableWithTheModelReasonLikeTheBuiltIns() throws {
        let section = TransformSelectionMenuSection(
            open: { _ in }, editTransforms: {}, aiUnavailableReason: { "Download the model." }, customTransforms: { [bullets] })
        let menu = try #require(section.items[0].submenu)
        let item = try #require(menu.items.first { $0.title == "Bullet list" })
        #expect(!item.isEnabled && item.toolTip == "Download the model.")
    }

    @Test func clickingASavedTransformOpensThePanelOnIt() async throws {
        let editor = CustomEditor()
        let transformer = CustomTransformer()
        let model = SelectionCleanupModel(editor: editor, transformer: transformer, customTransforms: { [bullets] })
        let window = SelectionCleanupWindow(model: model)
        let section = TransformSelectionMenuSection(
            open: { window.present(transform: $0) }, editTransforms: {}, customTransforms: { [bullets] },
            openCustom: { window.present(custom: $0) })
        let menu = try #require(section.items[0].submenu)
        let index = try #require(menu.items.firstIndex { $0.title == "Bullet list" })
        withExtendedLifetime(section) { menu.performActionForItem(at: index) }
        await window.preparationTask?.value
        await settled(model)
        #expect(model.customTransform == bullets && model.result == "- eggs\n- milk")
        window.close()
    }

    @Test func savedTransformsShowRetryAndCopyOriginal() async throws {
        let model = SelectionCleanupModel(editor: CustomEditor(), transformer: CustomTransformer(), customTransforms: { [bullets] })
        await model.prepare(custom: bullets)
        await settled(model)
        #expect(model.transform == nil && SelectionCleanupView.showsRetry(model))
        #expect(!SelectionCleanupView.showsCopyOriginal(model))
        model.accept()
        #expect(SelectionCleanupView.showsCopyOriginal(model))
        model.cancel()
    }
}
