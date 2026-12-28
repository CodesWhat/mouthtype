import AppKit
import SwiftUI
import MouthtypeCore

/// The Style page: a tone for each kind of writing and the apps that count as each kind, plus the cleanup level for everything.
/// Five tabs, Personal messages, Work messages, Email, Other and Cleanup.
enum StyleTab: Hashable, CaseIterable {
    case context(StyleContextID)
    case cleanup

    static let allCases: [StyleTab] = StyleContextID.allCases.map { .context($0) } + [.cleanup]

    var title: String {
        switch self {
        case .context(let id): id.title
        case .cleanup: "Cleanup"
        }
    }
}

extension SettingsModel {
    /// The saved rules can't be read. Nothing on the page may write over them, so it locks and offers Reload.
    var styleRulesUnreadable: Bool { appStylesError != nil && (try? AppCleanupStyles.load(defaults)) == nil }

    /// A website address that isn't one. It's said under the box it was typed in, and locks nothing.
    var styleAddressMistake: String? {
        appStylesError == AppCleanupStyles.ValidationError.invalidDomain.errorDescription ? appStylesError : nil
    }
}

struct StylePage: View {
    @Bindable var model: SettingsModel
    var actions = SettingsActions()
    @State var tab: StyleTab
    /// True while the domain field for Add a website is open.
    @State private var addingSite: Bool

    init(
        model: SettingsModel, actions: SettingsActions = SettingsActions(), initialTab: StyleTab = .context(.personal),
        addingSite: Bool = false
    ) {
        _addingSite = State(initialValue: addingSite)
        self.model = model
        self.actions = actions
        _tab = State(initialValue: initialTab)
    }

    var body: some View {
        DesignPage(title: SettingsPage.style.headline, titleIdentifier: "style-title") {
            if case .context(let id) = tab, id.hasList { addMenu(id) }
        } content: {
            StyleTabBar(selection: $tab)
            switch tab {
            case .context(let id):
                StyleContextTab(model: model, actions: actions, context: id, addingSite: $addingSite, openCleanup: { tab = .cleanup })
                    .id(id)
            case .cleanup: StyleCleanupTab(model: model, actions: actions, open: { tab = .context($0) })
            }
        }
        .onChange(of: tab) {
            // Leaving the tab puts the domain box away like Cancel does, a refused domain's error with it.
            if addingSite { model.reloadAppStyles() }
            addingSite = false
        }
        .onChange(of: model.revealedInstructions, initial: true) { reveal() }
    }

    /// Shows the tab of the draft Keep Editing came back for. The list on that tab opens the row.
    private func reveal() {
        guard let editor = model.revealedInstructions else { return }
        if let context = model.instructionsContext(editor) {
            tab = .context(context)
        } else {
            tab = .cleanup
            model.revealedInstructions = nil
        }
    }

    private func addMenu(_ context: StyleContextID) -> some View {
        Menu {
            Button("Choose an application…") { model.chooseApplication(for: context) }
            Button("Add a website…") { addingSite = true }
        } label: {
            Label("Add an app or website", systemImage: "plus")
        }
        .menuStyle(.button).buttonStyle(.designPrimaryLarge).menuIndicator(.hidden).fixedSize()
        .disabled(model.styleRulesUnreadable)
        .accessibilityLabel("Add an app or website to \(context.noun)").accessibilityIdentifier("style-add-member")
    }
}

// MARK: Tabs

struct StyleTabBar: View {
    @Binding var selection: StyleTab

    var body: some View {
        HStack(spacing: 24) {
            ForEach(StyleTab.allCases, id: \.self) { tab in
                let selected = tab == selection
                Button {
                    selection = tab
                } label: {
                    Text(tab.title).font(DesignFont.sans(14.5, .medium))
                        .foregroundStyle(selected ? DesignPalette.ink : DesignPalette.sideGlyph)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 2).padding(.bottom, 10)
                        .overlay(alignment: .bottom) { Rectangle().fill(selected ? DesignPalette.ink : Color.clear).frame(height: 2) }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.title).accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("style-tab-" + Self.slug(tab))
            }
            Spacer(minLength: 0)
        }
        .overlay(alignment: .bottom) { Rectangle().fill(DesignPalette.hair).frame(height: 1) }
        .onKeyPress(.leftArrow) { step(-1) }
        .onKeyPress(.rightArrow) { step(1) }
        .accessibilityElement(children: .contain).accessibilityLabel("Style tabs")
    }

    static func slug(_ tab: StyleTab) -> String {
        switch tab {
        case .context(let id): id.rawValue
        case .cleanup: "cleanup"
        }
    }

    private func step(_ offset: Int) -> KeyPress.Result {
        guard let index = StyleTab.allCases.firstIndex(of: selection) else { return .ignored }
        let next = min(max(index + offset, 0), StyleTab.allCases.count - 1)
        selection = StyleTab.allCases[next]
        return .handled
    }
}

// MARK: Context tab

private extension StylePreset {
    var blurb: String {
        switch self {
        case .formal: "Sentence case, your punctuation, softened swearing (English only)."
        case .casual: "Sentence case. No period at the end."
        case .veryCasual: "Lowercase starts. No period at the end."
        case .excited: "Sentence case. Exclamation marks, more with Thorough."
        }
    }
}

struct StyleContextTab: View {
    @Bindable var model: SettingsModel
    var actions: SettingsActions
    let context: StyleContextID
    @Binding var addingSite: Bool
    var openCleanup: () -> Void = {}

    private var tone: StylePreset? { context == .other ? model.cleanup.style.preset : model.appStyles.contexts.tone(context) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Above the cards, so what the header's Add menu opens is on screen at any window size.
            // A mistyped address is said under the open box, not up here as well.
            let error = addingSite && model.styleAddressMistake != nil ? nil : model.appStylesError
            if addingSite || error != nil {
                DesignList {
                    if addingSite { StyleSiteField(model: model, context: context, adding: $addingSite) }
                    if let error { errorRow(error) }
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(StylePreset.allCases, id: \.rawValue) { preset in
                        StyleToneCard(
                            preset: preset, selected: tone == preset,
                            rendered: StyleSamples.render(StyleSamples.lines(for: context), tone: preset)
                        ) {
                            model.setContextTone(context, preset)
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .contain).accessibilityLabel(toneLabel)
                if context == .other, tone == nil { PageNote("A custom tone is active. Choose a preset to replace it.") }
            }
            cleanupHere.padding(.top, 14)
            if context.hasList {
                StyleMembersCard(model: model, context: context)
            } else {
                DesignList {
                    PageRow(
                        title: "Everything not listed under Personal, Work or Email",
                        detail: "Terminals, editors and anything unlisted. Uses the tone above."
                    ) { EmptyView() }
                }
            }
            if context == .email { PageNote("Say \"new paragraph\" to break lines. Works at every tone.") }
            if context == .other { StyleOwnRules(model: model) }
        }
    }

    private func errorRow(_ error: String) -> some View {
        HStack {
            Text(error).font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.danger).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if model.styleRulesUnreadable { Button("Reload") { model.refresh() }.buttonStyle(.designSecondary) }
        }.padding(.horizontal, 14).padding(.vertical, 8)
    }

    private var cleanupHere: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Cleanup here").font(DesignFont.sans(14.5, .semibold)).foregroundStyle(DesignPalette.ink)
                PageNote(cleanupDetail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            DesignPopup(
                title: "Cleanup for \(context.noun)",
                selection: Binding(get: { model.appStyles.contexts.level(context) }, set: { model.setContextLevel(context, $0) }),
                choices: levelChoices, width: 250, large: true
            )
            .accessibilityIdentifier("style-cleanup-here")
        }
    }

    private var toneLabel: String {
        switch context {
        case .personal: "Tone for personal messages"
        case .work: "Tone for work messages"
        case .email: "Tone for email"
        case .other: "Tone for everything else"
        }
    }

    private var levelChoices: [DesignChoice<CleanupLevel?>] {
        [DesignChoice<CleanupLevel?>("Same as everywhere · \(model.cleanup.level.title)", nil)]
            + CleanupLevel.allCases.map { DesignChoice<CleanupLevel?>($0.title, $0) }
    }

    private var cleanupDetail: String {
        switch context {
        case .personal: "Only for personal messages."
        case .work: "Only for work messages."
        case .email: "Only for email. Set Thorough here if only long emails need it."
        case .other: "Only for everything else. Basic here keeps a model from rewriting a terminal command."
        }
    }
}

/// The domain box for Add a website. It takes focus when it opens, and Escape puts it away.
struct StyleSiteField: View {
    @Bindable var model: SettingsModel
    let context: StyleContextID
    @Binding var adding: Bool
    @State private var domain = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                TextField("Domain, e.g. slack.com", text: $domain).textFieldStyle(.roundedBorder).accessibilityLabel("Website domain")
                    .accessibilityIdentifier("style-website-domain").onSubmit(commit)
                    .focused($focused).onExitCommand(perform: cancel)
                Button("Add", action: commit).buttonStyle(.designPrimary)
                    .disabled(domain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", action: cancel).buttonStyle(.designSecondary)
            }
            if let mistake = model.styleAddressMistake {
                Text(mistake).font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("style-website-error")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .onAppear { focused = true }
    }

    private func cancel() {
        adding = false
        domain = ""
        model.reloadAppStyles()
    }

    private func commit() {
        model.addContextSite(context, domain: domain)
        if model.appStylesError == nil { cancel() }
    }
}

// MARK: Tone card

struct StyleToneCard: View {
    let preset: StylePreset
    let selected: Bool
    let rendered: [[StyleSampleSegment]]
    let action: () -> Void

    static func attributed(_ segments: [StyleSampleSegment]) -> AttributedString {
        var out = AttributedString()
        for segment in segments {
            var piece = AttributedString(segment.text)
            if segment.added {
                piece.backgroundColor = DesignPalette.sel
                piece.foregroundColor = DesignPalette.ink
            }
            out += piece
        }
        return out
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                ChoiceCardTitle(title: preset.title, selected: selected)
                PageNote(preset.blurb).frame(minHeight: 76, alignment: .topLeading)
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(rendered.indices, id: \.self) { index in
                        Text(Self.attributed(rendered[index])).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .font(DesignFont.sans(13.5)).foregroundStyle(DesignPalette.ink).lineSpacing(2).padding(.top, 8)
            }
            .choiceCard(selected: selected)
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(preset.title) tone")
        .accessibilityValue(StyleSamples.plainText(rendered))
        .accessibilityHint(preset.blurb)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("style-tone-" + preset.rawValue)
    }
}

// MARK: Members

struct StyleMembersCard: View {
    @Bindable var model: SettingsModel
    let context: StyleContextID
    @State private var installRevision = 0
    @Environment(\.appIcons) private var appIcons
    /// The row whose instructions box is open.
    @State private var editingInstructions: String?

    private var rows: [StyleRows.Row] {
        _ = installRevision
        return StyleRows.rows(for: context, in: model.appStyles, installed: model.appInstalled)
    }

    var body: some View {
        DesignList {
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 0) {
                    memberRow(row)
                    if editingInstructions == row.id { instructionsEditor(row) }
                }
            }
            if rows.isEmpty {
                PageRow(title: "Nothing listed yet", detail: "Add an app or website.") { EmptyView() }
            }
        }
        .accessibilityElement(children: .contain).accessibilityLabel("Counts as \(context.noun)")
        .onChange(of: model.revealedInstructions, initial: true) {
            guard let row = rows.first(where: { StyleInstructionsEditor.prefix + $0.id == model.revealedInstructions }) else { return }
            editingInstructions = row.id
            model.revealedInstructions = nil
        }
        .onAppear {
            appIcons.invalidateMisses(); installRevision += 1
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in
            appIcons.invalidateMisses(); installRevision += 1
        }
    }

    private func memberRow(_ row: StyleRows.Row) -> some View {
        let member = row.member
        let key = member.keys.first ?? member.name
        let isApp = member.kind == .app
        let contextTone = model.appStyles.contexts.tone(context)
        return StyleRuleRow(
            member: member, detail: row.isBuiltIn ? "Built in" : "Added by you", instructionsSet: row.ruleInstructions != nil,
            instructionsUnsaved: model.unsavedInstructions.contains("style-instructions-" + row.id),
            instructionsOpen: editingInstructions == row.id, removeLabel: "Remove \(member.name) from \(context.noun)",
            toggleInstructions: { editingInstructions = editingInstructions == row.id ? nil : row.id },
            remove: {
                model.removeRow(withInstructions: "style-instructions-" + row.id) {
                    if row.ownRule {
                        if isApp { model.removeAppStyles(bundleIDs: row.targets) } else { model.removeWebsiteStyle(domain: key) }
                    } else {
                        model.removeContextMember(member, bundleIDs: isApp ? row.targets : nil, from: context)
                    }
                }
            }
        ) { narrow in
            DesignPopup(
                title: "Tone for \(member.name)",
                selection: Binding(
                    get: { row.ruleStyle.map { $0.preset?.rawValue ?? "custom" } ?? "same" },
                    set: { value in
                        let tone = StylePreset(rawValue: value)
                        model.removeRow(withInstructions: "style-instructions-" + row.id) {
                            if isApp { model.setAppStyle(bundleIDs: row.targets, appName: member.name, tone: tone) } else { model.setWebsiteStyle(domain: key, tone: tone) }
                        }
                    }), choices: toneChoices(row, contextTone: contextTone), width: StyleRuleRow<EmptyView>.toneWidth(narrow: narrow, site: !isApp), large: true
            )
            .accessibilityIdentifier("style-member-tone")
            DesignPopup(
                title: "Cleanup for \(member.name)",
                selection: Binding(
                    get: { row.ruleLevel },
                    set: { level in
                        model.removeRow(withInstructions: "style-instructions-" + row.id) {
                            if isApp { model.setAppCleanupLevel(bundleIDs: row.targets, appName: member.name, level: level) } else { model.setWebsiteCleanupLevel(domain: key, level: level) }
                        }
                    }), choices: levelChoices(for: row), width: StyleRuleRow<EmptyView>.levelWidth, large: true
            )
            .accessibilityIdentifier("style-member-cleanup")
        }
        .disabled(model.styleRulesUnreadable)
    }

    private func instructionsEditor(_ row: StyleRows.Row) -> some View {
        let member = row.member
        let key = member.keys.first ?? member.name
        return StyleInstructionsEditor(
            saved: row.ruleInstructions, placeholder: context.instructionsExample, label: "Instructions for \(member.name)",
            identifier: "style-instructions-" + row.id, model: model, name: member.name
        ) { text in
            if member.kind == .app {
                model.setAppInstructions(bundleIDs: row.targets, appName: member.name, instructions: text)
            } else {
                model.setWebsiteInstructions(domain: key, instructions: text)
            }
        }
        .padding(.horizontal, 14).padding(.bottom, 10)
        .disabled(model.styleRulesUnreadable)
    }

    private func toneChoices(_ row: StyleRows.Row, contextTone: StylePreset?) -> [DesignChoice<String>] {
        let name = contextTone?.title ?? context.title
        var choices = [DesignChoice(row.member.kind == .site ? "Default tone" : "Default · \(name)", "same")] + StylePreset.allCases.map { DesignChoice($0.title, $0.rawValue) }
        if let style = row.ruleStyle, style.preset == nil { choices.append(DesignChoice("Custom", "custom")) }
        return choices
    }

    private func levelChoices(for row: StyleRows.Row) -> [DesignChoice<CleanupLevel?>] {
        let name = model.appStyles.contexts.level(context).map(\.title) ?? model.cleanup.level.title
        return [DesignChoice<CleanupLevel?>(row.member.kind == .site ? "Default cleanup" : "Default · \(name)", nil)]
            + CleanupLevel.allCases.map { DesignChoice<CleanupLevel?>($0.title, $0) }
    }

}

/// Looks up an app's real icon by bundle ID, caching hits and misses. Nil means not installed. NSCache is thread safe.
final class AppIconResolver: @unchecked Sendable {
    static let shared = AppIconResolver()

    /// Where an app is installed.
    private let locate: @Sendable (String) -> URL?
    private let cache = NSCache<NSString, NSImage>()
    private let misses = NSCache<NSString, NSNumber>()

    init(locate: @escaping @Sendable (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }) {
        self.locate = locate
    }

    func cachedIcon(bundleIDs: [String]) -> NSImage? {
        for id in bundleIDs { if let icon = cache.object(forKey: id as NSString) { return icon } }
        return nil
    }

    func invalidateMisses() { misses.removeAllObjects() }

    func icon(bundleIDs: [String]) -> NSImage? {
        for id in bundleIDs {
            let key = id as NSString
            if let icon = cache.object(forKey: key) { return icon }
            if misses.object(forKey: key) != nil { continue }
            if let url = locate(id) {
                let icon = NSWorkspace.shared.icon(forFile: url.path)
                cache.setObject(icon, forKey: key)
                return icon
            }
            misses.setObject(true, forKey: key)
        }
        return nil
    }
}

private struct AppIconResolverKey: EnvironmentKey {
    static var defaultValue: AppIconResolver { AppIconResolver.shared }
}

extension EnvironmentValues {
    /// Where app rows get their icons. The app uses the shared one; the screenshot renders inject one that finds no apps.
    var appIcons: AppIconResolver {
        get { self[AppIconResolverKey.self] }
        set { self[AppIconResolverKey.self] = newValue }
    }
}

/// The app's real icon, a plain letter tile when it isn't installed, or a website's own favicon with a globe until it loads.
struct StyleMemberIcon: View {
    let member: StyleMember
    @Environment(\.siteFavicons) private var siteFavicons
    @Environment(\.appIcons) private var appIcons
    @State private var loaded: NSImage?
    @State private var favicon: NSImage?

    /// Only sites the user added get an icon request. Built-in sites keep the globe, so opening the page contacts nobody they didn't list.
    static func fetchesFavicon(for member: StyleMember) -> Bool { member.kind == .site && !member.isBuiltIn }

    var body: some View {
        Group {
            if member.kind == .site {
                if let favicon {
                    Image(nsImage: favicon).resizable().interpolation(.high).scaledToFit().frame(width: 18, height: 18)
                        .frame(width: 26, height: 26).background(RoundedRectangle(cornerRadius: 6).fill(DesignPalette.sel))
                } else {
                    Image(systemName: "globe").font(.system(size: 13)).foregroundStyle(DesignPalette.sideGlyph)
                        .frame(width: 26, height: 26).background(RoundedRectangle(cornerRadius: 6).fill(DesignPalette.sel))
                }
            } else if let icon = loaded ?? appIcons.cachedIcon(bundleIDs: member.keys) {
                Image(nsImage: icon).resizable().frame(width: 26, height: 26)
            } else {
                Text(String(member.name.prefix(1)).uppercased()).font(DesignFont.sans(13, .semibold)).foregroundStyle(DesignPalette.ink)
                    .frame(width: 26, height: 26).background(RoundedRectangle(cornerRadius: 6).fill(DesignPalette.sel))
            }
        }
        .accessibilityHidden(true)
        .task(id: member.keys) {
            if member.kind == .site, let domain = member.keys.first {
                guard Self.fetchesFavicon(for: member), favicon == nil else { return }
                favicon = siteFavicons.cachedImage(for: domain)
                if favicon == nil { favicon = await siteFavicons.image(for: domain) }
                return
            }
            guard member.kind == .app, loaded == nil else { return }
            let (ids, resolver) = (member.keys, appIcons)
            loaded = await Task.detached(priority: .userInitiated) { resolver.icon(bundleIDs: ids) }.value
        }
    }
}

// MARK: Own rules

/// Rules made before contexts existed that no context's tone matches. They keep winning over the contexts, and stay editable here.
struct StyleOwnRules: View {
    @Bindable var model: SettingsModel
    @State private var editingInstructions: String?

    var body: some View {
        let rules = StyleRows.ownRules(in: model.appStyles)
        if !rules.isEmpty {
            PageSection(title: "Your own rules") {
                ForEach(rules) { rule in
                    VStack(alignment: .leading, spacing: 0) {
                        row(rule)
                        if editingInstructions == rule.id { instructionsEditor(rule) }
                    }
                }
            }
            PageNote("Your own app or website rules win over its list. A website wins over its browser.")
                .onChange(of: model.revealedInstructions, initial: true) {
                    guard let rule = rules.first(where: { StyleInstructionsEditor.prefix + $0.id == model.revealedInstructions }) else { return }
                    editingInstructions = rule.id
                    model.revealedInstructions = nil
                }
        }
    }

    private func row(_ rule: StyleRows.OwnRule) -> some View {
        let member = rule.member
        let isApp = member.kind == .app
        let key = member.keys.first ?? member.name
        return StyleRuleRow(
            member: member, detail: isApp ? "Added by you" : "Website", instructionsSet: rule.instructions != nil,
            instructionsUnsaved: model.unsavedInstructions.contains("style-instructions-" + rule.id),
            instructionsOpen: editingInstructions == rule.id, removeLabel: "Remove rule for \(member.name)",
            toggleInstructions: { editingInstructions = editingInstructions == rule.id ? nil : rule.id },
            remove: {
                model.removeRow(withInstructions: "style-instructions-" + rule.id) {
                    if isApp { model.removeAppStyle(bundleID: key) } else { model.removeWebsiteStyle(domain: key) }
                }
            }
        ) { narrow in
            DesignPopup(
                title: "Tone for \(member.name)",
                selection: Binding(
                    get: { rule.style.map { $0.preset?.rawValue ?? "custom" } ?? "default" },
                    set: { value in
                        let tone = StylePreset(rawValue: value)
                        model.removeRow(withInstructions: "style-instructions-" + rule.id) {
                            if isApp { model.setAppStyle(bundleID: key, appName: member.name, tone: tone) } else { model.setWebsiteStyle(domain: key, tone: tone) }
                        }
                    }), choices: toneChoices(rule), width: StyleRuleRow<EmptyView>.toneWidth(narrow: narrow, site: !isApp), large: true)
            DesignPopup(
                title: "Cleanup for \(member.name)",
                selection: Binding(
                    get: { rule.level },
                    set: { level in
                        model.removeRow(withInstructions: "style-instructions-" + rule.id) {
                            if isApp { model.setAppCleanupLevel(bundleID: key, appName: member.name, level: level) } else { model.setWebsiteCleanupLevel(domain: key, level: level) }
                        }
                    }), choices: levelChoices, width: StyleRuleRow<EmptyView>.levelWidth, large: true)
        }
        .disabled(model.styleRulesUnreadable)
    }

    private func instructionsEditor(_ rule: StyleRows.OwnRule) -> some View {
        let member = rule.member
        let key = member.keys.first ?? member.name
        return StyleInstructionsEditor(
            saved: rule.instructions, placeholder: StyleContextID.other.instructionsExample, label: "Instructions for \(member.name)",
            identifier: "style-instructions-" + rule.id, model: model, name: member.name
        ) { text in
            if member.kind == .app {
                model.setAppInstructions(bundleIDs: [key], appName: member.name, instructions: text)
            } else {
                model.setWebsiteInstructions(domain: key, instructions: text)
            }
        }
        .padding(.horizontal, 14).padding(.bottom, 10)
        .disabled(model.styleRulesUnreadable)
    }

    private func toneChoices(_ rule: StyleRows.OwnRule) -> [DesignChoice<String>] {
        var choices = [DesignChoice("Use default tone", "default")] + StylePreset.allCases.map { DesignChoice($0.title, $0.rawValue) }
        if let style = rule.style, style.preset == nil { choices.append(DesignChoice("Custom", "custom")) }
        return choices
    }

    private var levelChoices: [DesignChoice<CleanupLevel?>] {
        [DesignChoice<CleanupLevel?>("Cleanup: use default", nil)] + CleanupLevel.allCases.map { DesignChoice<CleanupLevel?>("Cleanup: \($0.title)", $0) }
    }
}

// MARK: Rule row

/// One app or website: who it is, its tone and cleanup popups, then instructions and remove. Those two are drawn on hover or
/// while the row holds keyboard focus, and instructions that are set stay drawn; they keep their place either way.
struct StyleRuleRow<Popups: View>: View {
    /// Wide enough for "Default \u{00B7} Very casual", which only an app says. A website's narrow row takes less, to stay on one line.
    static func toneWidth(narrow: Bool, site: Bool) -> CGFloat { narrow ? (site ? 150 : 170) : 176 }
    /// Room for "Cleanup: use default".
    static var levelWidth: CGFloat { 170 }

    let member: StyleMember
    let detail: String
    let instructionsSet: Bool
    /// Text typed in this row's box and not saved.
    var instructionsUnsaved = false
    let instructionsOpen: Bool
    let removeLabel: String
    let toggleInstructions: () -> Void
    let remove: () -> Void
    /// The popups, narrowed when `true` so a long name still fits beside them in the smallest window.
    @ViewBuilder var popups: (_ narrow: Bool) -> Popups

    private var identity: some View {
        HStack(spacing: 12) {
            StyleMemberIcon(member: member)
            VStack(alignment: .leading, spacing: 1) {
                Text(member.name).font(DesignFont.sans(15, .medium)).foregroundStyle(DesignPalette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                PageNote(detail)
            }
        }
    }

    private func actions(shown: Bool, focus: FocusState<Int?>.Binding) -> some View {
        HStack(spacing: 6) {
            Button(action: toggleInstructions) { Image(systemName: "text.alignleft") }
                .buttonStyle(WordsIconButtonStyle(shown: shown || instructionsSet || instructionsUnsaved || instructionsOpen))
                .background(RoundedRectangle(cornerRadius: 8).fill(instructionsOpen ? DesignPalette.sel : Color.clear))
                .overlay(alignment: .topTrailing) {
                    // A pencil for unsaved and a dot for set, so the two differ by shape.
                    if instructionsUnsaved {
                        Image(systemName: "pencil").font(.system(size: 10, weight: .bold)).foregroundStyle(DesignPalette.ink).padding(2)
                    } else if instructionsSet {
                        Circle().fill(DesignPalette.ink).frame(width: 6, height: 6).padding(4)
                    }
                }
                .focused(focus, equals: 3)
                .accessibilityLabel("Instructions for \(member.name)")
                .accessibilityValue(instructionsUnsaved ? "Unsaved" : instructionsSet ? "Set" : "None")
                .accessibilityIdentifier("style-member-instructions")
            Button(action: remove) { Image(systemName: "xmark") }
                .buttonStyle(WordsIconButtonStyle(shown: shown))
                .focused(focus, equals: 4)
                .accessibilityLabel(removeLabel)
        }
        .frame(width: 66)
    }

    /// The row on one line. The name is never wrapped here, so `ViewThatFits` moves on when it has no room.
    private func line(narrow: Bool, shown: Bool, focus: FocusState<Int?>.Binding) -> some View {
        HStack(spacing: narrow ? 8 : 12) {
            identity.fixedSize(horizontal: true, vertical: false).frame(minWidth: 150, maxWidth: .infinity, alignment: .leading)
            HStack(spacing: narrow ? 8 : 12) { popups(narrow) }.focused(focus, equals: 1)
            actions(shown: shown, focus: focus)
        }
    }

    var body: some View {
        WordsRow { shown, focus in
            ViewThatFits(in: .horizontal) {
                line(narrow: false, shown: shown, focus: focus)
                line(narrow: true, shown: shown, focus: focus)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        identity.frame(maxWidth: .infinity, alignment: .leading)
                        actions(shown: shown, focus: focus)
                    }
                    HStack(spacing: 12) { popups(false) }.focused(focus, equals: 1).padding(.leading, 38)
                }
            }
            .padding(.vertical, 8)
        }
    }
}
