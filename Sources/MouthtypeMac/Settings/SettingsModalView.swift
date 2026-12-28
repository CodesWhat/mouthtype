import AppKit
import SwiftUI

/// The Settings modal: a sheet of up to 960x640 inside the Mouthtype window, with search and a mini-nav (General, Microphone, Mac,
/// Health, and Advanced while its footer switch is on). Escape clears a search, then closes; the close button closes. Nested editors (the shortcut recorder, Add application) open as another
/// sheet on top of this one, see `SettingsWindow.topmostWindow`.
struct SettingsModalView: View {
    static let size = CGSize(width: 960, height: 640)
    static let navWidth: CGFloat = 209
    /// The gap kept between the panel and the window's edges.
    static let windowMargin: CGFloat = 16

    static func size(in window: CGSize) -> CGSize {
        CGSize(width: min(size.width, window.width - 2 * windowMargin), height: min(size.height, window.height - 2 * windowMargin))
    }

    @Bindable var model: SettingsModel
    var actions = SettingsActions()
    var fullKeyboardAccess: @MainActor () -> Bool = SettingsView.systemFullKeyboardAccess
    var panelSize = SettingsModalView.size
    var version = AppInfo.version
    var rowLog: SettingsRowLog?
    @State private var keyboardNavigation: Bool?
    @FocusState private var navFocus: SettingsModalPage?

    private var reading: DesignReading { DesignReading(enlarged: model.easyReader) }

    var body: some View {
        let catalog = SettingsCatalog(model: model, actions: actions)
        let matches = catalog.search(model.settingsQuery)
        return HStack(spacing: 0) {
            nav(matches).frame(width: Self.navWidth)
            ZStack(alignment: .topTrailing) {
                if searching { results(matches) } else { pageBody }
                DesignCloseButton(label: "Close settings") { model.closeSettings() }
                    .accessibilityIdentifier("settings-modal-close")
                    .padding(.top, 14).padding(.trailing, 14)
            }.frame(maxWidth: .infinity, maxHeight: .infinity).background(DesignPalette.surface).focusSection()
        }
        .frame(width: panelSize.width, height: panelSize.height)
        .background(DesignPalette.surface)
        .background {
            // Escape reaches this whatever holds focus, the search field included.
            Button("Cancel") { model.escapeSettings() }.keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true)
        }
        .environment(\.settingsCatalog, catalog)
        .environment(\.settingsRevealed, model.settingsRevealed)
        .environment(\.settingsRowLog, rowLog)
        .font(DesignFont.sans(reading.body))
        .foregroundStyle(DesignPalette.ink)
        .tint(SettingsTheme.control)
        .environment(\.designReading, reading)
        .onChange(of: model.settingsQuery) { _, query in model.announceSearch(matches: catalog.search(query).count) }
        // Counted here too, so search finds "remove imported" before Advanced has been opened.
        .task { await model.historyImport.refreshCount() }
        // Here rather than on the row, so an import that turns Advanced off doesn't take its own result away.
        .sheet(isPresented: Binding(get: { model.transfer.showingImport }, set: { if !$0 { model.transfer.cancelImport() } })) {
            SettingsImportView(transfer: model.transfer).environment(\.designReading, reading)
        }
        .sheet(isPresented: Binding(get: { model.historyImport.showing }, set: { if !$0 { model.historyImport.cancel() } })) {
            HistoryImportView(importer: model.historyImport).environment(\.designReading, reading)
                .interactiveDismissDisabled(model.historyImport.isImporting)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in keyboardNavigation = fullKeyboardAccess() }
    }

    // MARK: Nav

    private var pages: [SettingsModalPage] { SettingsModalPage.visible(advanced: model.advancedOptions) }

    private var searching: Bool { !model.settingsQuery.trimmingCharacters(in: .whitespaces).isEmpty }

    private func nav(_ matches: [SettingEntry]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            searchField(matches).padding(.bottom, 12)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(pages) { page in
                    DesignNavRow(
                        title: page.title, symbol: page.symbol, selected: !searching && model.modalPage == page,
                        height: model.easyReader ? 42 : 36, titleSize: reading.panelName
                    ) { model.selectModal(page) }
                    .accessibilityIdentifier("settings-modal-" + page.rawValue)
                    .focused($navFocus, equals: page)
                }
            }
            .modifier(SidebarListFocus(focusable: SettingsView.sidebarListFocusable(fullKeyboardAccess: keyboardNavigation ?? fullKeyboardAccess())))
            .onKeyPress(.upArrow) { moveNav(by: -1) }
            .onKeyPress(.downArrow) { moveNav(by: 1) }
            Spacer(minLength: 12)
            VStack(spacing: 10) {
                footerSwitch(.advancedOptions, "Advanced options", isOn: Binding(get: { model.advancedOptions }, set: { model.setAdvancedOptions($0) }))
                    .accessibilityIdentifier("settings-advanced-options")
                footerSwitch(.easyReader, "Easy Reader", isOn: Binding(get: { model.easyReader }, set: { model.setEasyReader($0) }))
                    .accessibilityIdentifier("settings-easy-reader")
                    .help("Use larger text, stronger contrast and more space in Settings.")
            }
            .padding(.top, 12).padding(.bottom, 10)
            .overlay(alignment: .top) { DesignHairline() }
            Text("Mouthtype \(version)").font(DesignFont.sans(reading.enlarged ? 14 : 12.5)).foregroundStyle(reading.secondary)
                .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 8)
        }
        .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 14)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background { DesignSidebarBackground(solid: true) }
        .focusSection()
    }

    private func searchField(_ matches: [SettingEntry]) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(reading.secondary).accessibilityHidden(true)
            TextField("Search settings", text: $model.settingsQuery)
                .textFieldStyle(.plain).font(DesignFont.sans(reading.panelName - 0.5))
                .onKeyPress(.upArrow) { moveHighlight(by: -1, among: matches) }
                .onKeyPress(.downArrow) { moveHighlight(by: 1, among: matches) }
                .onSubmit {
                    if matches.indices.contains(model.settingsHighlight) { model.chooseSetting(matches[model.settingsHighlight]) }
                }
                .accessibilityLabel("Search settings").accessibilityIdentifier("settings-search")
            if !model.settingsQuery.isEmpty {
                Button {
                    model.settingsQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(reading.secondary)
                }
                .buttonStyle(.plain).accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 11).frame(minHeight: 34)
        .background(RoundedRectangle(cornerRadius: 8).fill(DesignPalette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesignPalette.hair, lineWidth: 1))
    }

    private func moveHighlight(by offset: Int, among matches: [SettingEntry]) -> KeyPress.Result {
        guard searching else { return .ignored }
        model.moveSettingsHighlight(by: offset, among: matches)
        return .handled
    }

    // MARK: Search results

    private func results(_ matches: [SettingEntry]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            header("Search")
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if matches.isEmpty {
                            Text("No settings match \u{201C}\(model.settingsQuery)\u{201D}.")
                                .font(DesignFont.sans(reading.panelName)).foregroundStyle(reading.secondary)
                                .fixedSize(horizontal: false, vertical: true).padding(.vertical, 16)
                                .accessibilityIdentifier("settings-search-none")
                        } else {
                            Text(matches.count == 1 ? "1 setting" : "\(matches.count) settings")
                                .font(DesignFont.sans(reading.panelHeading, .semibold)).padding(.top, 16).padding(.bottom, 4)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(Array(matches.enumerated()), id: \.element.id) { index, entry in
                                if index > 0 { DesignHairline() }
                                result(entry, highlighted: index == model.settingsHighlight).id(index)
                            }
                        }
                    }
                    .padding(.horizontal, 48).padding(.bottom, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: model.settingsHighlight) { _, index in proxy.scrollTo(index) }
            }
        }
    }

    private func result(_ entry: SettingEntry, highlighted: Bool) -> some View {
        Button {
            model.chooseSetting(entry)
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.title).font(DesignFont.sans(reading.panelName, .medium)).foregroundStyle(DesignPalette.ink)
                Text(entry.place).font(DesignFont.sans(reading.panelDetail)).foregroundStyle(reading.secondary)
                if !entry.detail.isEmpty {
                    Text(entry.detail).font(DesignFont.sans(reading.panelDetail)).foregroundStyle(reading.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 62, alignment: .leading)
            .padding(.vertical, 9)
            .background { if highlighted { RoundedRectangle(cornerRadius: 8).fill(DesignPalette.sel).padding(.horizontal, -10) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(highlighted ? .isSelected : [])
        .accessibilityHint("Opens \(entry.place)")
    }

    private func footerSwitch(_ id: SettingID, _ title: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 6) {
            Text(title).font(DesignFont.sans(reading.enlarged ? 14 : 13, .medium)).fixedSize(horizontal: false, vertical: true).accessibilityHidden(true)
            Spacer(minLength: 0)
            Toggle(title, isOn: isOn).labelsHidden().toggleStyle(.designSwitchCompact)
        }
        .padding(.horizontal, 8)
        .modifier(SettingsReveal(id: id))
    }

    private func moveNav(by offset: Int) -> KeyPress.Result {
        let list = pages
        let current = navFocus ?? model.modalPage
        let index = list.firstIndex(of: current) ?? 0
        let target = list[min(max(index + offset, 0), list.count - 1)]
        model.selectModal(target)
        if navFocus != nil { navFocus = target }
        return .handled
    }

    // MARK: Page

    private func header(_ title: String, @ViewBuilder trailing: () -> some View = { EmptyView() }) -> some View {
        HStack(spacing: 12) {
            Text(title).font(DesignFont.serif(reading.panelTitle)).foregroundStyle(DesignPalette.ink)
                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            trailing()
        }
        .frame(minHeight: DesignReading.controlHeight)
        // The wider trailing side keeps a menu beside the title 24 pt short of the close button.
        .padding(.leading, 48).padding(.trailing, 66).padding(.top, 26).padding(.bottom, 8)
    }

    private var pageBody: some View {
        let page = model.modalPage
        return ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 0) {
                header(page.headline) {
                    if page == .advanced {
                        SettingsMenu(title: "Jump to\u{2026}") {
                            ForEach(AdvancedSection.allCases, id: \.self) { section in
                                Button(section.rawValue) { proxy.scrollTo(section, anchor: .top) }
                            }
                        }
                        .accessibilityIdentifier("settings-advanced-jump")
                    }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: model.easyReader ? 12 : 8) { pageContent(page) }
                        .padding(.horizontal, 48).padding(.bottom, 28)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .task(id: model.settingsRevealed) {
                // Let a page that was just opened lay out before scrolling it.
                await Task.yield()
                if let row = model.settingsRevealed { proxy.scrollTo(row, anchor: .center) }
            }
            .id(page)
        }
    }

    private var host: SettingsView { SettingsView(model: model, actions: actions) }

    @ViewBuilder private func pageContent(_ page: SettingsModalPage) -> some View {
        switch page {
        case .general:
            host.generalInput
            host.generalRecording
        case .microphone:
            host.microphonePage
        case .mac:
            host.macPage
        case .health:
            if let diagnostics = actions.diagnostics {
                SettingsDiagnosticsView(state: diagnostics, model: model, actions: actions)
            } else {
                SettingsSection { ModalCardNote(text: "Diagnostic status is unavailable.") }
            }
        case .advanced:
            host.advancedPage
        }
    }
}
