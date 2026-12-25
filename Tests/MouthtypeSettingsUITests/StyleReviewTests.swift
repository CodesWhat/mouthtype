import AppKit
import MouthtypeCore
import MouthtypeTestSupport
import SwiftUI
import Testing
@testable import MouthtypeMac

@MainActor private final class Box<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}

@MainActor @Suite(.serialized) struct StyleReviewTests {
    private static let global = "style-instructions-global"

    private func makeModel() throws -> (SettingsModel, Box<[String]>, Box<Bool>) {
        let defaults = try #require(TestDefaults.suite(TestDefaults.name("StyleReview")))
        FontRegistry.registerBundledFonts()
        let model = SettingsModel(defaults: defaults)
        let asked = Box<[String]>([])
        let discard = Box(false)
        model.confirmDiscard = { exit, kind in
            asked.value.append("\(exit) \(kind)")
            return discard.value
        }
        return (model, asked, discard)
    }

    private func descendants<Found: NSView>(of view: NSView, as type: Found.Type) -> [Found] {
        view.subviews.flatMap { child -> [Found] in ((child as? Found).map { [$0] } ?? []) + descendants(of: child, as: type) }
    }

    private func box(_ view: NSView) -> NSTextView? { descendants(of: view, as: NSTextView.self).first }

    private func type(_ text: String, into view: NSTextView) {
        view.insertText(text, replacementRange: NSRange(location: 0, length: view.string.utf16.count))
    }

    // MARK: Drafts

    @Test func typedInstructionsOutliveTheBoxAndSavingOrClearingDropsThem() async throws {
        let (model, asked, _) = try makeModel()
        let page = StylePage(model: model, initialTab: .cleanup)
        let size = NSSize(width: 700, height: 1500)
        let (first, firstWindow) = SettingsRender.host(page, dark: false, size: size)
        type("Be brief.", into: try #require(box(first)))
        #expect(await awaitCondition { model.unsavedInstructions == [Self.global] })
        firstWindow.contentView = NSView()

        // Leaving the page asks nothing and keeps the text.
        model.page = .style
        #expect(model.select(.home))
        #expect(asked.value.isEmpty)
        let (again, window) = SettingsRender.host(page, dark: false, size: size)
        #expect(box(again)?.string == "Be brief.")

        model.setInstructions("Be brief.")
        #expect(await awaitCondition { model.instructionDrafts.isEmpty })

        type("Be long.", into: try #require(box(again)))
        #expect(await awaitCondition { !model.instructionDrafts.isEmpty })
        model.setInstructions("")
        #expect(await awaitCondition { model.instructionDrafts.isEmpty && box(again)?.string == "" })
        _ = window
    }

    @Test func closingAsksBeforeDroppingInstructions() throws {
        let (model, asked, discard) = try makeModel()
        let window = SettingsWindow(model: model, reduceTransparency: { true })
        defer { window.close() }
        // Only a space more than what is saved: saving would drop it, so there is nothing to ask about.
        model.keepInstructions(Self.global, " ", saved: nil)
        #expect(model.unsavedDraft == nil)

        model.keepInstructions(Self.global, "Be brief.", saved: nil)
        #expect(model.unsavedDraft == .instructions)
        #expect(!model.resolveDraft(.closing))
        #expect(asked.value == ["closing instructions"] && model.instructionDrafts[Self.global]?.text == "Be brief.")
        discard.value = true
        #expect(model.resolveDraft(.closing))
        #expect(model.instructionDrafts.isEmpty)
    }

    @Test func quittingAsksAndDropsInstructionsOnlyOnceTheQuitIsCertain() throws {
        let (model, asked, discard) = try makeModel()
        let window = SettingsWindow(model: model, reduceTransparency: { true })
        defer { window.close() }
        model.keepInstructions(Self.global, "Be brief.", saved: nil)
        #expect(!window.resolveDraftForQuit())
        discard.value = true
        #expect(window.resolveDraftForQuit())
        #expect(asked.value == ["quitting instructions", "quitting instructions"] && !model.instructionDrafts.isEmpty)
        window.discardDraftForQuit()
        #expect(model.instructionDrafts.isEmpty)
    }

    @Test func removingARowWithADraftAsksFirst() throws {
        let (model, asked, discard) = try makeModel()
        var removed = 0
        model.removeRow(withInstructions: "style-instructions-a") { removed += 1 }
        #expect(removed == 1 && asked.value.isEmpty)

        model.keepInstructions("style-instructions-a", "Be brief.", saved: nil)
        // A change that leaves the row there asks nothing and keeps the text.
        var changed = 0
        model.removeRow(withInstructions: "style-instructions-a", if: false) { changed += 1 }
        #expect(changed == 1 && asked.value.isEmpty && !model.instructionDrafts.isEmpty)
        model.removeRow(withInstructions: "style-instructions-a") { removed += 1 }
        #expect(removed == 1 && asked.value == ["removing instructions"] && !model.instructionDrafts.isEmpty)
        discard.value = true
        model.removeRow(withInstructions: "style-instructions-a") { removed += 1 }
        #expect(removed == 2 && model.instructionDrafts.isEmpty)
    }

    @Test func clearingTheOnlyThingARuleHoldsLeavesNoStrandedDraft() throws {
        let (model, _, _) = try makeModel()
        model.setWebsiteInstructions(domain: "rule.example.com", instructions: "Be brief.")
        #expect(model.appStyles.websiteRule(domain: "rule.example.com") != nil)
        let editor = "style-instructions-site:rule.example.com"
        model.keepInstructions(editor, "Be briefer.", saved: "Be brief.")
        #expect(model.unsavedInstructions == [editor])
        // What Clear does. The rule goes, so no box is left to notice.
        model.commitInstructions(editor, nil) { model.setWebsiteInstructions(domain: "rule.example.com", instructions: $0) }
        #expect(model.appStyles.websiteRule(domain: "rule.example.com") == nil)
        #expect(model.instructionDrafts.isEmpty && model.unsavedDraft == nil)
    }

    // MARK: Add a website

    private func siteField(_ view: NSView) -> NSTextField? {
        descendants(of: view, as: NSTextField.self).first { $0.placeholderString == "Domain, e.g. slack.com" }
    }

    @Test func theWebsiteBoxOpensOnScreenWithFocusAndEscapeClosesIt() async throws {
        let (model, _, _) = try makeModel()
        model.page = .style
        let size = SettingsTheme.minimumSize
        let (view, window) = SettingsRender.host(
            StylePage(model: model, addingSite: true).environment(\.siteFavicons, SettingsRender.favicons), dark: false, size: size)
        // Or close() releases it a second time and a later test crashes.
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        defer { window.close() }
        #expect(await awaitCondition(timeout: .seconds(3)) { siteField(view) != nil })
        let field = try #require(siteField(view))
        #expect(view.bounds.contains(field.convert(field.bounds, to: view)), "\(field.convert(field.bounds, to: view))")
        #expect(await awaitCondition(timeout: .seconds(3)) { field.currentEditor() != nil && window.firstResponder === field.currentEditor() })
        // SwiftUI answers Escape a turn or so after the field takes focus, so it is asked until it does.
        #expect(
            await awaitCondition(timeout: .seconds(3)) {
                (window.firstResponder as? NSTextView)?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
                return siteField(view) == nil
            })
    }

    @Test func aRefusedDomainSaysSoOnScreen() throws {
        let (model, _, _) = try makeModel()
        let size = SettingsTheme.minimumSize
        func rows() throws -> [Data] {
            let bitmap = try SettingsRender.render(StylePage(model: model, addingSite: true), dark: false, size: size)
            try SettingsRender.save(bitmap, name: "style-add-website-\(model.appStylesError == nil ? "open" : "error")")
            let bytes = try #require(bitmap.bitmapData)
            return (0..<bitmap.pixelsHigh).map { Data(bytes: bytes + $0 * bitmap.bytesPerRow, count: bitmap.bytesPerRow) }
        }
        let before = try rows()
        model.addContextSite(.personal, domain: "not a domain")
        #expect(model.appStylesError != nil)
        let after = try rows()
        // The error and its Reload push the cards down, so the picture changes well inside the window.
        let first = try #require(zip(before, after).enumerated().first { $0.element.0 != $0.element.1 }?.offset)
        #expect(first < before.count / 2, "\(first) of \(before.count)")
    }

    // MARK: Long values

    private func width(_ text: String, width: CGFloat?, maxWidth: CGFloat? = nil) -> CGFloat {
        FontRegistry.registerBundledFonts()
        let popup = DesignPopup(
            title: "t", selection: .constant(0), choices: [DesignChoice(text, 0)], width: width, maxWidth: maxWidth, large: true)
        return NSHostingView(rootView: popup).fittingSize.width
    }

    @Test(arguments: ["English (United Kingdom)", "Avenir Next Condensed", "Hiragino Kaku Gothic ProN"])
    func longLanguageAndFontNamesShowInFull(name: String) {
        // With no width the popup is as wide as its text needs.
        let needed = width(name, width: nil)
        let drawn = width(name, width: 150, maxWidth: 240)
        #expect(drawn >= needed && drawn <= 240, "needs \(needed), gets \(drawn)")
        #expect(width("Off", width: 164, maxWidth: 240) == 164)
    }

    @Test(arguments: ["Default \u{00B7} Very casual", "Cleanup: use default", "Default \u{00B7} Thorough"])
    func theAppRowPopupsHaveRoomForTheirLongestValues(value: String) {
        let needed = width(value, width: nil)
        let room = value.hasPrefix("Default \u{00B7} Very") ? StyleRuleRow<EmptyView>.toneWidth(narrow: true) : StyleRuleRow<EmptyView>.levelWidth
        #expect(needed <= room, "needs \(needed), has \(room)")
    }

    // MARK: Rows

    private func row(_ name: String, instructionsSet: Bool) -> some View {
        StyleRuleRow(
            // An app, so no favicon is ever fetched.
            member: StyleMember(kind: .app, name: name, keys: ["test.mouthtype.none"], isBuiltIn: false), detail: "Added by you",
            instructionsSet: instructionsSet, instructionsOpen: false, removeLabel: "Remove", toggleInstructions: {}, remove: {}
        ) { _ in Color.clear.frame(width: 300, height: 32) }
    }

    @Test func theInstructionsButtonStaysDrawnWhileInstructionsAreSet() throws {
        let size = NSSize(width: 700, height: 53)
        func inked(set: Bool) throws -> (instructions: Bool, remove: Bool) {
            let bitmap = try SettingsRender.render(row("a.com", instructionsSet: set), dark: false, size: size)
            let scale = CGFloat(bitmap.pixelsWide) / size.width
            func drawn(_ x: ClosedRange<CGFloat>) -> Bool {
                var shades: Set<Int> = []
                for px in Int(x.lowerBound * scale)..<Int(x.upperBound * scale) {
                    for py in Int(14 * scale)..<Int(39 * scale) {
                        if let colour = bitmap.colorAt(x: px, y: py) { shades.insert(Int((colour.redComponent * 40).rounded())) }
                    }
                }
                return shades.count > 1
            }
            // The two 30 pt buttons end 14 pt from the right edge, 6 pt apart.
            return (drawn(625...645), drawn(660...682))
        }
        let unset = try inked(set: false)
        #expect(!unset.instructions && !unset.remove)
        let set = try inked(set: true)
        #expect(set.instructions && !set.remove)
    }

    @Test func aLongNameWrapsInsteadOfBeingCutOff() {
        FontRegistry.registerBundledFonts()
        func height(_ name: String) -> CGFloat {
            NSHostingController(rootView: row(name, instructionsSet: false)).sizeThatFits(in: NSSize(width: 420, height: 1000)).height
        }
        #expect(height("a.very.long.subdomain.of.a.very.long.company.name.example.com") > height("a.com"))
    }
}
