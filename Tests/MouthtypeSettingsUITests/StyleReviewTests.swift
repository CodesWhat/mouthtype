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
        // A changed draft stays when what's saved changes under it, and is compared with the new text.
        model.setInstructions("")
        #expect(await !awaitCondition(timeout: .seconds(1)) { model.instructionDrafts.isEmpty })
        #expect(box(again)?.string == "Be long." && model.unsavedInstructions == [Self.global])
        model.setInstructions("Be long.")
        #expect(await awaitCondition { model.instructionDrafts.isEmpty })

        // An unchanged one follows the saved text.
        type("Be long. ", into: try #require(box(again)))
        #expect(await awaitCondition { !model.instructionDrafts.isEmpty && model.unsavedInstructions.isEmpty })
        model.setInstructions("Be short.")
        #expect(await awaitCondition { model.instructionDrafts.isEmpty && box(again)?.string == "Be short." })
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
        #expect(model.unsavedDraft == .instructions("on the Cleanup tab"))
        #expect(!model.resolveDraft(.closing))
        #expect(asked.value == ["closing instructions(\"on the Cleanup tab\")"] && model.instructionDrafts[Self.global]?.text == "Be brief.")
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
        #expect(asked.value == ["quitting instructions(\"on the Cleanup tab\")", "quitting instructions(\"on the Cleanup tab\")"] && !model.instructionDrafts.isEmpty)
        window.discardDraftForQuit()
        #expect(model.instructionDrafts.isEmpty)
    }

    @Test func removingARowWithADraftAsksFirst() throws {
        let (model, asked, discard) = try makeModel()
        model.setWebsiteInstructions(domain: "rule.example.com", instructions: "Be brief.")
        let editor = "style-instructions-site:rule.example.com"
        var removed = 0
        func remove() {
            model.removeRow(withInstructions: editor) {
                removed += 1
                model.removeWebsiteStyle(domain: "rule.example.com")
            }
        }
        model.keepInstructions(editor, "Be briefer.", saved: "Be brief.", name: "rule.example.com")
        // A change that leaves the row there asks nothing and keeps the text.
        model.removeRow(withInstructions: editor) { model.setWebsiteCleanupLevel(domain: "rule.example.com", level: .basic) }
        #expect(asked.value.isEmpty && !model.instructionDrafts.isEmpty)
        #expect(model.appStyles.websiteRule(domain: "rule.example.com")?.level == .basic)
        remove()
        #expect(asked.value == ["removing instructions(\"for rule.example.com\")"] && !model.instructionDrafts.isEmpty)
        #expect(model.appStyles.websiteRule(domain: "rule.example.com") != nil)
        discard.value = true
        remove()
        #expect(model.appStyles.websiteRule(domain: "rule.example.com") == nil && model.instructionDrafts.isEmpty && removed > 0)
    }

    /// A built-in that isn't installed is listed only while it has a rule, so Default takes its row away.
    @Test func defaultOnAnUninstalledBuiltInAsksBeforeStrandingItsDraft() throws {
        let (model, asked, discard) = try makeModel()
        model.appInstalled = { _ in false }
        let (context, member) = try #require(
            StyleContextID.allCases.lazy.compactMap { id in
                model.appStyles.contexts.members(id).first { $0.kind == .app && $0.isBuiltIn && $0.keys.count == 1 }.map { (id, $0) }
            }.first)
        model.setAppCleanupLevel(bundleIDs: member.keys, appName: member.name, level: .basic)
        let row = try #require(
            StyleRows.rows(for: context, in: model.appStyles, installed: model.appInstalled).first { $0.member.id == member.id })
        let editor = "style-instructions-" + row.id
        model.keepInstructions(editor, "Be brief.", saved: nil, name: member.name)
        func useDefault() {
            model.removeRow(withInstructions: editor) { model.setAppCleanupLevel(bundleIDs: row.targets, appName: member.name, level: nil) }
        }
        useDefault()
        #expect(asked.value.count == 1 && model.appStyles.entries.first?.level == .basic && model.strandedInstructions.isEmpty)
        discard.value = true
        useDefault()
        #expect(model.appStyles.entries.isEmpty && model.instructionDrafts.isEmpty)
    }

    @Test func aDraftWhoseRowWentAwayStaysReachableOnTheCleanupTab() throws {
        let (model, asked, _) = try makeModel()
        model.setWebsiteInstructions(domain: "rule.example.com", instructions: "Be brief.")
        let editor = "style-instructions-site:rule.example.com"
        model.keepInstructions(editor, "Be briefer.", saved: "Be brief.", name: "rule.example.com")
        #expect(model.strandedInstructions.isEmpty && model.instructionsContext(editor) == .other)
        // Gone without going through the row, as an uninstall does.
        model.removeWebsiteStyle(domain: "rule.example.com")
        #expect(model.strandedInstructions.map(\.draft.name) == ["rule.example.com"])
        let size = NSSize(width: 700, height: 1700)
        for dark in [false, true] {
            let bitmap = try SettingsRender.render(StylePage(model: model, initialTab: .cleanup), dark: dark, size: size)
            try SettingsRender.save(bitmap, name: "style-stranded-draft-\(dark ? "dark" : "light")")
        }
        model.keepInstructions(editor, nil, saved: nil)
        #expect(model.strandedInstructions.isEmpty && asked.value.isEmpty)
    }

    @Test func theQuestionNamesTheFirstPlaceAndCountsTheRest() throws {
        let (model, _, _) = try makeModel()
        model.keepInstructions("style-instructions-a", "One", saved: nil, name: "Slack")
        #expect(model.unsavedDraft == .instructions("for Slack"))
        model.keepInstructions("style-instructions-b", "Two", saved: nil, name: "Mail")
        model.keepInstructions("style-instructions-a", "One more", saved: nil, name: "Slack")
        let kind = try #require(model.unsavedDraft)
        #expect(kind == .instructions("for Slack and 1 more"))
        let question = SettingsModel.question(.closing, kind)
        #expect(question.message == "Discard your unsaved cleanup instructions for Slack and 1 more?")
        #expect(question.detail == "Save them before closing, or discard the draft.")
        #expect(SettingsModel.question(.leaving, .phrase).detail.hasPrefix("Save it "))
    }

    @Test func keepEditingOpensTheRowTheDraftIsIn() async throws {
        let (model, _, _) = try makeModel()
        model.setWebsiteInstructions(domain: "rule.example.com", instructions: "Be brief.")
        let editor = "style-instructions-site:rule.example.com"
        model.keepInstructions(editor, "Be briefer.", saved: "Be brief.", name: "rule.example.com")
        model.openSettings()
        #expect(!model.resolveDraft(.closing))
        #expect(model.page == .style && !model.settingsOpen && model.revealedInstructions == editor)
        let (view, window) = SettingsRender.host(
            StylePage(model: model).environment(\.siteFavicons, SettingsRender.favicons), dark: false,
            size: NSSize(width: 700, height: 1200))
        #expect(await awaitCondition(timeout: .seconds(3)) { box(view)?.string == "Be briefer." })
        #expect(model.revealedInstructions == nil)
        _ = window
    }

    @Test func leftoverSpacesGoWhenTheBoxDoes() async throws {
        let (model, _, _) = try makeModel()
        model.keepInstructions(Self.global, " ", saved: nil)
        model.keepInstructions("style-instructions-a", "Be brief.", saved: nil)
        model.dropUnchangedDrafts(Self.global)
        #expect(model.instructionDrafts.keys.sorted() == ["style-instructions-a"])
        model.keepInstructions(Self.global, " ", saved: nil)
        model.dropUnchangedDrafts()
        #expect(model.instructionDrafts.keys.sorted() == ["style-instructions-a"])
    }

    @Test func revertAndUnsavedRowsDraw() throws {
        let (model, _, _) = try makeModel()
        model.setWebsiteInstructions(domain: "web.example.com", instructions: "Be brief.")
        model.setContextTone(.personal, .casual)
        model.keepInstructions(Self.global, "Be briefer.", saved: nil)
        let size = NSSize(width: 700, height: 200)
        for dark in [false, true] {
            let theme = dark ? "dark" : "light"
            let editor = StyleInstructionsEditor(
                saved: nil, placeholder: "", label: "Instructions", identifier: Self.global, model: model
            ) { _ in }
            try SettingsRender.save(
                try SettingsRender.render(editor.padding(14).background(DesignPalette.surface), dark: dark, size: size), name: "style-box-revert-\(theme)")
            let rows = VStack(spacing: 0) {
                row("Unsaved draft", instructionsSet: false, unsaved: true)
                row("Set and unsaved", instructionsSet: true, unsaved: true)
                row("Set", instructionsSet: true)
            }
            try SettingsRender.save(try SettingsRender.render(rows.background(DesignPalette.surface), dark: dark, size: size), name: "style-row-draft-\(theme)")
        }
    }

    @Test func aWebsiteRowStaysOnOneLineInTheSmallestWindow() {
        FontRegistry.registerBundledFonts()
        // The room a row has in a 900 pt window.
        let width: CGFloat = 611
        let site = StyleRuleRow(
            member: StyleMember(kind: .site, name: "web.whatsapp.com", keys: ["web.whatsapp.com"], isBuiltIn: true), detail: "Added by you",
            instructionsSet: false, instructionsOpen: false, removeLabel: "Remove", toggleInstructions: {}, remove: {}
        ) { narrow in
            Color.clear.frame(width: StyleRuleRow<EmptyView>.toneWidth(narrow: narrow, site: true), height: 32)
            Color.clear.frame(width: StyleRuleRow<EmptyView>.levelWidth, height: 32)
        }
        let height = NSHostingController(rootView: site).sizeThatFits(in: NSSize(width: width, height: 1000)).height
        #expect(height < 70, "\(height)")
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

    @Test(arguments: ["Be briefer.", nil]) func saveAndClearDropTheirDraftWhileAnEarlierEditsErrorShows(_ text: String?) throws {
        let (model, _, _) = try makeModel()
        model.setInstructions("Be brief.")
        model.addContextSite(.work, domain: "not a domain")
        let error = try #require(model.appStylesError)
        model.keepInstructions(Self.global, "Be briefer.", saved: "Be brief.")
        model.commitInstructions(Self.global, text) { model.setInstructions($0 ?? "") }
        #expect(model.cleanup.instructions == text ?? "" && model.instructionDrafts.isEmpty)
        // The other edit's error isn't the editor's to clear.
        #expect(model.appStylesError == error)
    }

    @Test func aRefusedSaveKeepsItsDraft() throws {
        let (model, _, _) = try makeModel()
        let editor = "style-instructions-site:rule.example.com"
        model.keepInstructions(editor, "Be brief.", saved: nil)
        // Refused twice over, so the second refusal shows the same error as the first.
        for _ in 0..<2 {
            model.commitInstructions(editor, "Be brief.") { model.setWebsiteInstructions(domain: "not a domain", instructions: $0) }
            #expect(model.appStylesError != nil && model.instructionDrafts[editor]?.text == "Be brief.")
        }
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
        // A refused domain's error stays until the box is put away.
        model.addContextSite(.personal, domain: "not a domain")
        #expect(model.appStylesError != nil)
        // SwiftUI answers Escape a turn or so after the field takes focus, so it is asked until it does.
        #expect(
            await awaitCondition(timeout: .seconds(3)) {
                (window.firstResponder as? NSTextView)?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
                return siteField(view) == nil
            })
        #expect(model.appStylesError == nil)
    }

    @Test func rulesThatCannotBeReadStayLocked() throws {
        let (model, _, _) = try makeModel()
        model.defaults.set(Data("not rules".utf8), forKey: AppCleanupStyles.preferenceKey)
        model.reloadAppStyles()
        #expect(model.appStylesError != nil)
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
        // The error under the box pushes the cards down, so the picture changes well inside the window.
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
        let room = value.hasPrefix("Default \u{00B7} Very") ? StyleRuleRow<EmptyView>.toneWidth(narrow: true, site: false) : StyleRuleRow<EmptyView>.levelWidth
        #expect(needed <= room, "needs \(needed), has \(room)")
    }

    // MARK: Rows

    private func row(_ name: String, instructionsSet: Bool, unsaved: Bool = false) -> some View {
        StyleRuleRow(
            // An app, so no favicon is ever fetched.
            member: StyleMember(kind: .app, name: name, keys: ["test.mouthtype.none"], isBuiltIn: false), detail: "Added by you",
            instructionsSet: instructionsSet, instructionsUnsaved: unsaved, instructionsOpen: false, removeLabel: "Remove",
            toggleInstructions: {}, remove: {}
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
