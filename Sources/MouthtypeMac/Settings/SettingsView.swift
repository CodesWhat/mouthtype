import AppKit
import SwiftUI

/// The Mouthtype window content: a frosted ground holding a header strip, a 216 pt sidebar (Home, Stats, Dictionary, Transforms, Style,
/// Appearance, and a Settings row that opens the modal) and the page in an inset panel. `solid` swaps the glass ground for an opaque fill (Reduce Transparency, and offscreen
/// renders where glass cannot draw). Pages live in `SettingsPageHosts.swift`; the modal in `SettingsModalView.swift`.
struct SettingsView: View {
    @Bindable var model: SettingsModel
    var actions = SettingsActions()
    var solid = true
    /// Reads the system Keyboard navigation setting. Injectable so tests can force either path.
    var fullKeyboardAccess: @MainActor () -> Bool = SettingsView.systemFullKeyboardAccess
    /// Where website rows load favicons from. Tests inject a store with no network.
    var favicons: SiteFaviconStore = .shared
    /// Where app rows get their icons from. The screenshot renders inject one that finds no apps.
    var appIcons: AppIconResolver = .shared
    /// The version under the sidebar. The screenshot renders pass one in, since a test run has no app bundle to read it from.
    var version = AppInfo.version
    /// The tab the Style page opens on.
    var styleTab = StyleTab.context(.personal)
    @State private var keyboardNavigation: Bool?
    @State var previewWidth: CGFloat = 0
    @FocusState private var sidebarFocus: SettingsPage?
    @State private var seededSidebarFocus = false
    @State private var arrowMovedPage = false
    @State private var contentSize = SettingsTheme.windowSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            header
            HStack(spacing: 0) {
                if !model.sidebarHidden {
                    // The window can open already on the selected page (URL route), so no onChange fires; start focus on that row, not the first.
                    sidebar.frame(width: SettingsTheme.sidebarWidth)
                        .defaultFocus($sidebarFocus, model.page)
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }
                panel
                    .padding(.leading, model.sidebarHidden ? SettingsTheme.panelInset : 0)
                    .padding([.trailing, .bottom], SettingsTheme.panelInset)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.sidebarHidden)
        }
        .background { ground }
        .font(DesignFont.sans(DesignFont.body))
        .foregroundStyle(DesignPalette.ink)
        .tint(SettingsTheme.control)
        .environment(\.siteFavicons, favicons)
        .environment(\.appIcons, appIcons)
        .overlay(alignment: .bottomTrailing) {
            AchievementToastHost(
                center: model.stats.achievements.toasts, skin: model.skin, readout: model.readoutColour,
                scale: model.pillSize.resolved(visibleWidth: 0))
        }
        // Measured before the safe area is ignored, so this is the whole window, titlebar included.
        .onGeometryChange(for: CGSize.self) {
            $0.size
        } action: {
            contentSize = $0
        }
        .ignoresSafeArea()
        .onChange(of: model.sidebarHidden) { _, hidden in if hidden { sidebarFocus = nil } }
        .sheet(isPresented: $model.settingsOpen) {
            SettingsModalView(
                model: model, actions: actions, fullKeyboardAccess: fullKeyboardAccess, panelSize: SettingsModalView.size(in: contentSize),
                version: version)
        }
        .onChange(of: model.page) { _, page in
            // The stats are watched only on their own page.
            model.stats.follow(page)
            model.stats.achievements.toasts.statsOpen = page == .stats
            model.syncWords()
            // A page change from outside the sidebar (URL route, menu) shows no ring: SettingsWindow.present clears sidebar focus.
            // Arrows and clicks move sidebarFocus themselves, so nothing here may pull focus onto a row.
            // A ring is never left on a row other than the selected one: arrows already moved focus with the selection, anything else drops it.
            if arrowMovedPage {
                // moveSidebar already moved the ring with this selection.
                arrowMovedPage = false
            } else {
                if sidebarFocus != page { sidebarFocus = nil }
                if let window = SettingsView.settingsWindow { SettingsView.clearStaleSidebarRing(in: window, selected: page) }
            }
        }
        .onAppear {
            let toasts = model.stats.achievements.toasts
            toasts.openShelf = { _ = model.select(.stats) }
            toasts.statsOpen = model.page == .stats
            toasts.windowIsKey = SettingsView.settingsWindow?.isKeyWindow ?? false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            if note.object is SettingsNSWindow { model.stats.achievements.toasts.windowIsKey = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if note.object is SettingsNSWindow { model.stats.achievements.toasts.windowIsKey = true }
            keyboardNavigation = fullKeyboardAccess()
            // AppKit hands the first row focus when the window first becomes key, after any default focus; move it to the selected page.
            // Only the first time, so a row the user Tabbed to isn't pulled back on every return to the window.
            guard !seededSidebarFocus else { return }
            seededSidebarFocus = true
            DispatchQueue.main.async { if let follow = SettingsPage.focusFollowing(focused: sidebarFocus, selected: model.page) { sidebarFocus = follow } }
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: RunLoop.main)) { _ in model.scheduleRefresh() }
    }

    // MARK: Frame

    private var header: some View {
        ZStack(alignment: .topLeading) {
            WindowDragStrip()
            SidebarToggle(hidden: model.sidebarHidden)
                .frame(width: SidebarToggle.size.width, height: SidebarToggle.size.height)
                .offset(x: SidebarToggle.origin.x, y: SidebarToggle.origin.y)
        }
        .frame(maxWidth: .infinity)
        .frame(height: SettingsTheme.headerHeight)
    }

    /// The drawn tint when solid. On glass the translucent wash lets the glass through.
    @ViewBuilder private var ground: some View {
        if solid { Color(nsColor: DesignPalette.NS.sideBase) } else { DesignSidebarBackground(solid: false) }
    }

    private var panel: some View {
        pageContent.frame(maxWidth: .infinity, maxHeight: .infinity).background(DesignPalette.panel)
            .clipShape(RoundedRectangle(cornerRadius: SettingsTheme.panelRadius))
            .overlay {
                RoundedRectangle(cornerRadius: SettingsTheme.panelRadius + 1).strokeBorder(DesignPalette.panelEdge, lineWidth: 1)
                    .padding(-1).allowsHitTesting(false)
            }
            .focusSection()
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                if let mark = SidebarMark.image {
                    Image(nsImage: mark).resizable().interpolation(.high).frame(width: SidebarMark.size, height: SidebarMark.size)
                        .accessibilityHidden(true)
                }
                Text("mouthtype").font(DesignFont.serif(24)).foregroundStyle(DesignPalette.ink)
            }.padding(.horizontal, 8).padding(.bottom, 18)
            // Arrows bubble up from the focused row (Full Keyboard Access on) and move both selection and focus. With it off,
            // plain buttons never take focus, so the list itself is the focus target and arrows step from the selection.
            // With it on the list stays out of the loop, so Tab walks on into the page instead of cycling in the sidebar.
            // The flag is re-read each time the window becomes key, so toggling Keyboard navigation applies on the next focus.
            VStack(alignment: .leading, spacing: 4) {
                ForEach(SettingsPage.allCases) { page in sidebarPageRow(page) }
            }
            .modifier(SidebarListFocus(focusable: SettingsView.sidebarListFocusable(fullKeyboardAccess: keyboardNavigation ?? fullKeyboardAccess())))
            .onKeyPress(.upArrow) { moveSidebar(by: -1) }
            .onKeyPress(.downArrow) { moveSidebar(by: 1) }
            Spacer(minLength: 12)
            DesignNavRow(
                title: "Settings", symbol: "gearshape", selected: model.settingsOpen, height: 36, titleSize: 14.5, symbolSize: 15,
                symbolColour: DesignPalette.sideGlyph
            ) { model.openSettings() }
            .accessibilityIdentifier("settings-open")
            Text(version.first?.isNumber == true ? "Version \(version)" : version)
                .font(DesignFont.sans(12.5)).foregroundStyle(DesignPalette.sideGlyph)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10).padding(.top, 14)
        }.padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 14).frame(maxHeight: .infinity, alignment: .topLeading)
            .focusSection()
    }

    private func sidebarPageRow(_ page: SettingsPage) -> some View {
        DesignNavRow(
            title: page.title, symbol: page.symbol, glyph: SidebarGlyph.forPage(page), selected: model.page == page,
            height: 36, badge: page == .stats && model.stats.achievements.toasts.hasQueued ? "new trophy" : nil,
            titleSize: 14.5, symbolSize: 15, symbolColour: DesignPalette.sideGlyph
        ) {
            model.select(page)
            // A mouse click selects without a keyboard ring; Space or Return on a focused row keeps it.
            if SettingsView.isMouseEvent(NSApp.currentEvent) {
                sidebarFocus = nil
                if let window = SettingsView.settingsWindow { SettingsView.clearSidebarRing(in: window) }
            }
        }
        .accessibilityIdentifier("settings-page-" + page.rawValue)
        .focused($sidebarFocus, equals: page)
    }

    private func moveSidebar(by offset: Int) -> KeyPress.Result {
        let window = SettingsView.settingsWindow
        // The ring is AppKit's first responder and sidebarFocus lags it, so step from the row that really has it.
        let target = SettingsPage.arrowTarget(focused: window.flatMap { SettingsView.sidebarRingPage(in: $0) } ?? sidebarFocus, selected: model.page, offset: offset)
        // The page-change handler leaves the ring alone for this selection instead of dropping it as a change from outside.
        arrowMovedPage = true
        let previous = window?.firstResponder
        // Move the ring here, in the key handler, and leave sidebarFocus to follow it. Moving the ring from the page-change handler
        // or writing sidebarFocus as well races SwiftUI's own focus update, which puts the ring back on the previous row.
        let ringMoved = window.map { SettingsView.moveSidebarRing(in: $0, to: target) } ?? false
        if !model.select(target) {
            arrowMovedPage = false
            if ringMoved, let previous { window?.makeFirstResponder(previous) }
        }
        return .handled
    }

    /// Where the sidebar ends and the page starts, in window coordinates: zero while the sidebar is hidden.
    static func sidebarEdge(in window: NSWindow) -> CGFloat {
        (window as? SettingsNSWindow)?.model?.sidebarHidden == true ? 0 : SettingsTheme.sidebarWidth
    }

    /// The page rows' key view proxies, top to bottom. Empty when the rows are not Tab stops (Keyboard navigation off).
    static func sidebarRowProxies(in window: NSWindow) -> [NSView] {
        var proxies: [NSView] = []
        let edge = sidebarEdge(in: window)
        func collect(_ view: NSView) {
            if String(describing: type(of: view)) == "KeyViewProxy", view.convert(view.bounds, to: nil).minX < edge { proxies.append(view) }
            view.subviews.forEach(collect)
        }
        if let content = window.contentView { collect(content) }
        guard let rowHeight = proxies.map({ $0.bounds.height }).min() else { return [] }
        let rows = proxies.filter { $0.bounds.height < rowHeight * 2 }
            .sorted { $0.convert($0.bounds, to: nil).minY > $1.convert($1.bounds, to: nil).minY }
        return Array(rows.prefix(SettingsPage.allCases.count))
    }

    /// The Settings window: the key window when it is one, else the open Settings window (the window is not always key during a link open).
    @MainActor static var settingsWindow: NSWindow? {
        if let key = NSApp.keyWindow as? SettingsNSWindow { return key }
        let open = NSApp.windows.filter { $0 is SettingsNSWindow && $0.isVisible }
        return open.first { w in sidebarRowProxies(in: w).contains { $0 === w.firstResponder } } ?? open.first
    }

    static func isMouseEvent(_ event: NSEvent?) -> Bool {
        guard let type = event?.type else { return false }
        return type == .leftMouseDown || type == .leftMouseUp
    }

    /// The page whose sidebar row holds first responder, if one does.
    @MainActor static func sidebarRingPage(in window: NSWindow) -> SettingsPage? {
        guard let responder = window.firstResponder as? NSView,
            let index = sidebarRowProxies(in: window).firstIndex(where: { $0 === responder }), index < SettingsPage.allCases.count
        else { return nil }
        return SettingsPage.allCases[index]
    }

    /// Drops first responder when a sidebar row holds it. Anything else holding focus is left alone.
    @discardableResult @MainActor static func clearSidebarRing(in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder as? NSView, sidebarRowProxies(in: window).contains(where: { $0 === responder }) else { return false }
        return window.makeFirstResponder(nil)
    }

    /// Drops the ring when a sidebar row other than `selected`'s holds it.
    @discardableResult @MainActor static func clearStaleSidebarRing(in window: NSWindow, selected: SettingsPage) -> Bool {
        let rows = sidebarRowProxies(in: window)
        guard let responder = window.firstResponder as? NSView, let held = rows.firstIndex(where: { $0 === responder }),
            SettingsPage.allCases.firstIndex(of: selected) != held
        else { return false }
        return window.makeFirstResponder(nil)
    }

    /// Moves the focus ring to `page`'s row when a sidebar row currently has it. Anything else holding focus (a text field's editor, a page
    /// control) is left alone. Returns whether the ring moved.
    @discardableResult @MainActor static func moveSidebarRing(in window: NSWindow, to page: SettingsPage) -> Bool {
        guard let responder = window.firstResponder as? NSView, !(responder is NSText) else { return false }
        let rows = sidebarRowProxies(in: window)
        guard rows.contains(where: { $0 === responder }), let index = SettingsPage.allCases.firstIndex(of: page), index < rows.count else { return false }
        return rows[index] === responder || window.makeFirstResponder(rows[index])
    }

    /// With Full Keyboard Access the rows are Tab stops themselves, so the list must not also be one or Tab cycles in the sidebar.
    static func sidebarListFocusable(fullKeyboardAccess: Bool) -> Bool { !fullKeyboardAccess }

    @MainActor static func systemFullKeyboardAccess() -> Bool { NSApp?.isFullKeyboardAccessEnabled ?? false }
}

/// Makes the sidebar list a focus target only when `focusable`, with its focus ring suppressed (arrows drive selection there). When not
/// focusable the rows are the focus targets and keep their system focus effect, the only cue for where focus is. Passing `false` to `.focusable(_:)` is not the same as leaving it
/// off: it disables focus for every descendant, so under Full Keyboard Access the rows lost their own Tab stops.
struct SidebarListFocus: ViewModifier {
    let focusable: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if focusable { content.focusable().focusEffectDisabled() } else { content }
    }
}

/// The sidebar mark is the app's own icon as the system draws it (squircle mask, Dark and Tinted styles). Builds without
/// a bundle icon, such as tests and previews, fall back to the exported art clipped to the same shape.
@MainActor
enum SidebarMark {
    static let size: CGFloat = 32

    static var image: NSImage? {
        if Bundle.main.object(forInfoDictionaryKey: "CFBundleIconName") != nil
            || Bundle.main.object(forInfoDictionaryKey: "CFBundleIconFile") != nil
        {
            return tile(of: NSApp.applicationIconImage)
        }
        return art
    }

    /// The exported art clipped to the icon's shape. The Mac's Dark and Tinted icon styles don't change it.
    static var art: NSImage? {
        guard let url = Bundle.module.url(forResource: "mouthtype", withExtension: "png", subdirectory: "Settings"),
            let art = NSImage(contentsOf: url)
        else { return nil }
        return clipped(art)
    }

    /// The system draws a bundle icon with a margin round its tile: 100 points of a 1024 canvas on each side. Cropped, the tile
    /// fills `size` as drawn.
    static let iconMargin: CGFloat = 100.0 / 1024

    static func tile(of icon: NSImage) -> NSImage {
        let side: CGFloat = 256
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            let source = NSRect(origin: .zero, size: icon.size).insetBy(dx: icon.size.width * iconMargin, dy: icon.size.height * iconMargin)
            icon.draw(in: rect, from: source, operation: .sourceOver, fraction: 1)
            return true
        }
    }

    private static func clipped(_ art: NSImage) -> NSImage {
        let side: CGFloat = 256
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: side * 0.225, yRadius: side * 0.225).addClip()
            art.draw(in: rect)
            return true
        }
    }
}
