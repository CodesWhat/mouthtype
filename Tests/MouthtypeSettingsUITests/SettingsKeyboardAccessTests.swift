import AppKit
import MouthtypeTestSupport
import SwiftUI
import Testing
@testable import MouthtypeCore
@testable import MouthtypeMac

/// Builds the real Settings window offscreen and checks the keyboard path from the sidebar into each page.
@MainActor @Suite(.serialized) struct SettingsKeyboardAccessTests {
    private func makeWindow(
        page: SettingsPage, fullKeyboardAccess: Bool = false, home: HomeLogModel = HomeLogModel(), spellings: SpellingEditor? = nil,
        suggestions: SpellingSuggestionsModel? = nil
    ) -> SettingsWindow {
        let defaults = TestDefaults.make("SettingsKeyboardTests")
        let model = SettingsModel(defaults: defaults, home: home, spellings: spellings, spellingSuggestions: suggestions)
        model.page = page
        // Uninstalled built-in apps are hidden from the Style lists, so pad every list with sites to keep the page taller than the fold on any machine.
        if page == .style {
            for context in StyleContextID.allCases where context.hasList {
                for n in 0..<8 { model.addContextSite(context, domain: "filler\(n).\(context.rawValue).example.com") }
            }
        }
        let controller = SettingsWindow(model: model, reduceTransparency: { true }, fullKeyboardAccess: { fullKeyboardAccess }, favicons: SettingsRender.favicons)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        return controller
    }

    @Test func windowBuildsWithTheKeyboardFlagForcedEitherWay() throws {
        for flag in [true, false] {
            let controller = makeWindow(page: .home, fullKeyboardAccess: flag)
            #expect(controller.window?.contentView != nil)
        }
    }

    // MARK: Hosted key view loop

    /// Orders the real window front and lets AppKit process events without nesting its run loop. SwiftUI builds its key view proxies once the window is on screen; whether macOS
    /// lets a test process become the active app depends on the desktop session, so the window is only required to be key when `requireKey`
    /// is set (tests that send real key events). Gaining key status is quick when it is possible at all, so the wait is short and a
    /// headless or unfocused run fails fast with a clear message instead of running on with no key window.
    private func keyWindow(
        page: SettingsPage, fullKeyboardAccess: Bool, requireKey: Bool = false, home: HomeLogModel = HomeLogModel(),
        spellings: SpellingEditor? = nil, suggestions: SpellingSuggestionsModel? = nil
    ) async throws -> (SettingsWindow, SettingsNSWindow) {
        _ = NSApplication.shared
        FullKeyboardAccessOverride.forced = fullKeyboardAccess
        let controller = makeWindow(
            page: page, fullKeyboardAccess: fullKeyboardAccess, home: home, spellings: spellings, suggestions: suggestions)
        let window = try #require(controller.window as? SettingsNSWindow)
        NSApp.setActivationPolicy(.regular)
        NSApp.finishLaunching()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.makeKey()
        let isKey = await awaitCondition(timeout: .seconds(2)) {
            if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
            return window.isKeyWindow
        }
        if requireKey {
            try #require(isKey, "Settings window never became key (headless or unfocused desktop session); this test needs real key events")
        }
        window.contentView?.layoutSubtreeIfNeeded()
        return (controller, window)
    }

    private struct LoopStop { let isProxy: Bool; let x: CGFloat }

    /// The key view loop SwiftUI publishes through `nextKeyView`, in Tab order, starting at the first proxy in the hosting view.
    /// `nextValidKeyView` is nil for every hosted view offscreen (even popup to popup), so the loop is read structurally.
    private func tabOrder(_ window: NSWindow) throws -> [LoopStop] {
        var proxies: [NSView] = []
        func collect(_ view: NSView) {
            if String(describing: type(of: view)) == "KeyViewProxy" { proxies.append(view) }
            view.subviews.forEach(collect)
        }
        collect(try #require(window.contentView))
        var stops: [LoopStop] = []
        var seen = Set<ObjectIdentifier>()
        var view = proxies.first { $0.superview === window.contentView }
        while let current = view, seen.insert(ObjectIdentifier(current)).inserted {
            let x = current.convert(current.bounds, to: nil).minX
            if String(describing: type(of: current)) == "KeyViewProxy" {
                stops.append(LoopStop(isProxy: true, x: x))
            } else if current is NSPopUpButton || current is NSSwitch || (current as? NSTextField)?.isEditable == true {
                stops.append(LoopStop(isProxy: false, x: x))
            }
            view = current.nextKeyView
        }
        return stops
    }

    /// Appearance is built from the redesign's own controls (style tiles, segmented controls, switch), which are plain buttons and so are
    /// proxies in the loop. Tab must walk the sidebar and then reach all of them: five style tiles, two preview swatches, three sizes at least.
    @Test func tabReachesTheAppearanceStyleTilesAndSegmentsUnderFullKeyboardAccess() async throws {
        let (controller, window) = try await keyWindow(page: .appearance, fullKeyboardAccess: true)
        defer { window.close(); _ = controller; FullKeyboardAccessOverride.forced = nil }
        let stops = try tabOrder(window)
        let sidebar = stops.prefix { $0.isProxy && $0.x < SettingsTheme.sidebarWidth }
        #expect(sidebar.count == SettingsPage.allCases.count + 1)
        let pageStops = stops.dropFirst(sidebar.count).filter { $0.x >= SettingsTheme.sidebarWidth }
        #expect(
            pageStops.count >= PillSkinKind.allCases.count + PreviewWallpaper.allCases.count + PillSize.allCases.count,
            "Appearance: \(pageStops.count) page Tab stops")
    }

    /// Home's Copy, Play and Recover controls are button proxies in the loop. Tab must walk the sidebar rows (Home included)
    /// and then reach every row button in order, and `previousKeyView` must mirror it so Shift-Tab steps back through the same stops.
    @Test func tabReachesHomeRowButtonsAfterTheSidebarAndShiftTabMirrorsIt() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-home-keys-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("mouthtype.sqlite"))
        var firstID = ""
        for (index, text) in ["first take", "second take"].enumerated() {
            let id = try store.begin(DictationStart(startedAt: Date().addingTimeInterval(Double(-index) * 60), target: DictationTarget()))
            try store.recordInsertion(id, InsertionRecord(finalText: text))
            if index == 0 { firstID = id }
        }
        let home = HomeLogModel(store: store, canRecover: { true })
        await home.loadText()
        home.attach([RecoverableDictation(id: firstID, startedAt: Date(), audioURL: URL(fileURLWithPath: "/tmp/a.wav"), seconds: 3, isPartial: false)])
        let (controller, window) = try await keyWindow(page: .home, fullKeyboardAccess: true, home: home)
        defer { window.close(); _ = controller; FullKeyboardAccessOverride.forced = nil }
        let stops = try tabOrder(window)
        let sidebar = stops.prefix { $0.isProxy && $0.x < SettingsTheme.sidebarWidth }
        #expect(sidebar.count == SettingsPage.allCases.count + 1)
        let pageStops = stops.dropFirst(sidebar.count).filter { $0.isProxy && $0.x >= SettingsTheme.sidebarWidth }
        #expect(
            pageStops.count == 7,
            "Home: \(pageStops.count) button stops, expected Transcribe a file, the date menu, Manage takes, Play, Recover, Copy, Copy")
        let chain = try keyViewChain(window)
        for (current, next) in zip(chain, chain.dropFirst()) {
            #expect(next.previousKeyView === current, "previousKeyView of \(type(of: next)) does not mirror nextKeyView")
        }
    }

    /// Play and Recover are only drawn on hover or while the row holds focus. Focusing Play from the keyboard must draw Recover,
    /// which a focus ring on Play can't account for.
    /// Choose Dates puts the form up in a popover, and Escape there takes it down with the range unchanged. A popover needs a
    /// window on screen, so `HomeDateRenderTests` can't check this part.
    @Test func chooseDatesPutsUpItsFormAndEscapeTakesItDown() async throws {
        let home = HomeLogModel(store: try TranscriptStore(url: TestScratch.folder("home-dates-keys").appendingPathComponent("history.sqlite")))
        home.range = .lastWeek
        let (controller, window) = try await keyWindow(page: .home, fullKeyboardAccess: false, home: home)
        defer { window.close(); _ = controller; FullKeyboardAccessOverride.forced = nil }
        func datePickers(_ view: NSView) -> Int { (view is NSDatePicker ? 1 : 0) + view.subviews.map(datePickers).reduce(0, +) }
        func form() -> NSWindow? {
            NSApp.windows.first { $0 !== window && $0.isVisible && $0.contentView.map(datePickers) == 2 }
        }
        home.choosingDates = true
        #expect(await awaitCondition { form() != nil })
        let popover = try #require(form())
        let escape = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: popover.windowNumber, context: nil,
                characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
        #expect(popover.performKeyEquivalent(with: escape))
        #expect(await awaitCondition { !home.choosingDates && form() == nil })
        #expect(home.range == .lastWeek)
    }

    @Test func keyboardFocusInARowDrawsItsHiddenActions() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-home-focus-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("mouthtype.sqlite"))
        let id = try store.begin(DictationStart(startedAt: Date(), target: DictationTarget()))
        try store.recordInsertion(id, InsertionRecord(finalText: "one take"))
        let home = HomeLogModel(store: store, canRecover: { true })
        await home.loadText()
        home.attach([RecoverableDictation(id: id, startedAt: Date(), audioURL: URL(fileURLWithPath: "/tmp/a.wav"), seconds: 3, isPartial: false)])
        let (controller, window) = try await keyWindow(page: .home, fullKeyboardAccess: true, home: home)
        defer { window.close(); _ = controller; FullKeyboardAccessOverride.forced = nil }
        // SwiftUI only draws focus in a key window, which a session that isn't frontmost can't give one.
        guard window.isKeyWindow else { try Test.cancel("the test window can't become key here") }
        let content = try #require(window.contentView)
        // Transcribe a file, the date menu, Manage takes, then the row's Play, Recover and Copy.
        let proxies = try keyViewChain(window).filter {
            String(describing: type(of: $0)) == "KeyViewProxy" && $0.convert($0.bounds, to: nil).minX >= SettingsTheme.sidebarWidth
        }
        try #require(proxies.count == 6)
        let play = proxies[3], recover = proxies[4]
        func inked() throws -> Bool {
            content.layoutSubtreeIfNeeded()
            let bitmap = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / content.bounds.width
            let rect = recover.convert(recover.bounds, to: content).insetBy(dx: 4, dy: 4)
            let top = content.isFlipped ? rect.minY : content.bounds.height - rect.maxY
            var shades: Set<Int> = []
            for x in Int(rect.minX * scale)..<Int(rect.maxX * scale) {
                for y in Int(top * scale)..<Int((top + rect.height) * scale) {
                    if let colour = bitmap.colorAt(x: x, y: y) { shades.insert(Int((colour.redComponent * 40).rounded())) }
                }
            }
            return shades.count > 1
        }
        _ = window.makeFirstResponder(nil)
        #expect(await awaitCondition(timeout: .seconds(5)) { (try? inked()) == false }, "Recover is not drawn without hover or focus")
        #expect(window.makeFirstResponder(play))
        let drawn = await awaitCondition(timeout: .seconds(5)) { (try? inked()) == true }
        #expect(drawn, "focusing Play draws Recover")
    }

    /// A Style row's instructions and remove buttons are only drawn on hover or while the row holds focus. Focusing the first
    /// from the keyboard must draw the second.
    @Test func keyboardFocusInAStyleRowDrawsItsHiddenActions() async throws {
        let (controller, window) = try await keyWindow(page: .style, fullKeyboardAccess: true)
        defer { window.close(); _ = controller; FullKeyboardAccessOverride.forced = nil }
        // SwiftUI only draws focus in a key window, which a session that isn't frontmost can't give one.
        guard window.isKeyWindow else { try Test.cancel("the test window can't become key here") }
        let content = try #require(window.contentView)
        func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: nil) }
        // The page opens on Personal, where `makeWindow` added website rules. A row's two buttons are the only 30 pt stops.
        let buttons = try keyViewChain(window).filter {
            String(describing: type(of: $0)) == "KeyViewProxy" && frame($0).minX >= SettingsTheme.sidebarWidth && frame($0).width == 30
        }
        try #require(buttons.count >= 2, "\(buttons.map(frame))")
        let (instructions, remove) = (buttons[0], buttons[1])
        #expect(abs(frame(instructions).midY - frame(remove).midY) < 4 && frame(instructions).minX < frame(remove).minX)
        // A small screen can leave the first row below the fold.
        remove.scrollToVisible(remove.bounds)
        func inked() throws -> Bool {
            content.layoutSubtreeIfNeeded()
            let bitmap = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / content.bounds.width
            let rect = remove.convert(remove.bounds, to: content).insetBy(dx: 4, dy: 4)
            let top = content.isFlipped ? rect.minY : content.bounds.height - rect.maxY
            var shades: Set<Int> = []
            for x in Int(rect.minX * scale)..<Int(rect.maxX * scale) {
                for y in Int(top * scale)..<Int((top + rect.height) * scale) {
                    if let colour = bitmap.colorAt(x: x, y: y) { shades.insert(Int((colour.redComponent * 40).rounded())) }
                }
            }
            return shades.count > 1
        }
        _ = window.makeFirstResponder(nil)
        #expect(await awaitCondition(timeout: .seconds(5)) { (try? inked()) == false }, "Remove is not drawn without hover or focus")
        #expect(window.makeFirstResponder(instructions))
        let drawn = await awaitCondition(timeout: .seconds(5)) { (try? inked()) == true }
        #expect(drawn, "focusing Instructions draws Remove")
    }

    @Test func shiftTabSelectsTheHostedWebsiteDomain() async throws {
        let (controller, window) = try await keyWindow(page: .style, fullKeyboardAccess: true)
        defer { window.close(); _ = controller; FullKeyboardAccessOverride.forced = nil }
        let host = NSHostingView(
            rootView: HStack {
                TextField("Domain, e.g. slack.com", text: .constant("slack.com"))
                    .textFieldStyle(.roundedBorder).accessibilityIdentifier("style-website-domain")
                Button("Add") {}
            }.padding().frame(width: 600, height: 160))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        await pump()
        func fields(_ view: NSView) -> [NSTextField] {
            (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields)
        }
        let field = try #require(fields(host).first)
        window.recalculateKeyViewLoop()
        let next = try #require(field.nextValidKeyView)
        #expect(SettingsKeyLoop.previous(of: next, in: host) === field)
        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor())
        editor.selectedRange = NSRange(location: 9, length: 0)
        #expect(window.makeFirstResponder(next))
        window.selectKeyView(preceding: next)
        #expect(field.currentEditor()?.selectedRange == NSRange(location: 0, length: 9))
    }

    /// The Style page is built from buttons, so its tabs, tone cards and rows are proxy stops after the sidebar.
    @Test func tabReachesStyleTabsAndToneCardsAfterTheSidebar() async throws {
        let (controller, window) = try await keyWindow(page: .style, fullKeyboardAccess: true)
        defer { window.close(); _ = controller; FullKeyboardAccessOverride.forced = nil }
        let stops = try tabOrder(window)
        let sidebar = stops.prefix { $0.isProxy && $0.x < SettingsTheme.sidebarWidth }
        #expect(sidebar.count == SettingsPage.allCases.count + 1)
        #expect(stops.dropFirst(sidebar.count).filter { $0.isProxy && $0.x >= SettingsTheme.sidebarWidth }.count >= 8)
    }

    /// With Keyboard navigation off the list is itself the focus target, ahead of the rows, and Tab still continues into the page.
    @Test func tabLoopStillReachesPageControlsWithKeyboardNavigationOff() async throws {
        let (controller, window) = try await keyWindow(page: .appearance, fullKeyboardAccess: false)
        defer { window.close(); _ = controller; FullKeyboardAccessOverride.forced = nil }
        let stops = try tabOrder(window)
        #expect(stops.contains { $0.x >= SettingsTheme.sidebarWidth })
        #expect(stops.filter { $0.isProxy && $0.x < SettingsTheme.sidebarWidth }.count == SettingsPage.allCases.count + 2)
        try expectTabReachesPageControl(window, sidebarStops: SettingsPage.allCases.count + 2, "keyboard navigation off")
    }

    /// A word row draws its star and trash only on hover or while it holds focus. Focusing the word from the keyboard must draw
    /// the trash, without moving anything.
    @Test func keyboardFocusInAWordRowDrawsItsHiddenActions() async throws {
        let dir = TestScratch.folder("mouthtype-word-focus")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileVocabulary(url: dir.appendingPathComponent("dictionary.json"))
        try store.save(heard: "tahoe", written: "Tahoe")
        let (controller, window) = try await keyWindow(
            page: .dictionary, fullKeyboardAccess: true, spellings: SpellingEditor(store: store),
            suggestions: SpellingSuggestionsModel(vocabulary: store, dismissedURL: dir.appendingPathComponent("dismissed.json")))
        defer { window.close(); _ = controller; FullKeyboardAccessOverride.forced = nil }
        let content = try #require(window.contentView)
        func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: nil) }
        let proxies = try keyViewChain(window).filter {
            String(describing: type(of: $0)) == "KeyViewProxy" && frame($0).minX >= SettingsTheme.sidebarWidth
        }
        // The word is the one tall wide stop, and the trash the small stop furthest right on its line.
        let word = try #require(proxies.first { frame($0).height >= 50 && frame($0).width > 200 }, "\(proxies.map(frame))")
        let line = proxies.filter { $0 !== word && abs(frame($0).midY - frame(word).midY) < 4 }
        #expect(line.count == 2, "star and trash: \(line.map(frame))")
        let trash = try #require(line.max { frame($0).minX < frame($1).minX })
        func inked() throws -> Bool {
            content.layoutSubtreeIfNeeded()
            let bitmap = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / content.bounds.width
            let rect = trash.convert(trash.bounds, to: content).insetBy(dx: 5, dy: 5)
            let top = content.isFlipped ? rect.minY : content.bounds.height - rect.maxY
            var shades: Set<Int> = []
            for x in Int(rect.minX * scale)..<Int(rect.maxX * scale) {
                for y in Int(top * scale)..<Int((top + rect.height) * scale) {
                    if let colour = bitmap.colorAt(x: x, y: y) { shades.insert(Int((colour.redComponent * 40).rounded())) }
                }
            }
            return shades.count > 1
        }
        _ = window.makeFirstResponder(nil)
        try await Task.sleep(for: .milliseconds(150))
        let before = frame(word)
        #expect(try !inked(), "the trash is not drawn without hover or focus")
        #expect(window.makeFirstResponder(word))
        #expect(await awaitCondition(timeout: .seconds(3)) { (try? inked()) == true }, "focusing the word draws the trash")
        #expect(frame(word) == before)
    }

    /// Every view `nextKeyView` links from the first proxy, in order, until the loop closes.
    private func keyViewChain(_ window: NSWindow) throws -> [NSView] {
        var proxies: [NSView] = []
        func collect(_ view: NSView) {
            if String(describing: type(of: view)) == "KeyViewProxy" { proxies.append(view) }
            view.subviews.forEach(collect)
        }
        collect(try #require(window.contentView))
        var chain: [NSView] = []
        var seen = Set<ObjectIdentifier>()
        var view = proxies.first { $0.superview === window.contentView }
        while let current = view, seen.insert(ObjectIdentifier(current)).inserted { chain.append(current); view = current.nextKeyView }
        return chain
    }

    /// Hosted offscreen, `canBecomeKeyView` is false for every view in the loop (even the page popups) and `selectNextKeyView` stays put,
    /// because AppKit only treats views as valid key views once the app is active with a key window. So Tab can't be driven for real here.
    /// The strongest check that works is walking the published `nextKeyView` links: from the first sidebar stop, a page control (a view that
    /// accepts first responder, right of the sidebar) must be reached before the sidebar rows repeat, and `previousKeyView` must mirror it.
    private func expectTabReachesPageControl(_ window: NSWindow, sidebarStops: Int, _ label: String) throws {
        let chain = try keyViewChain(window)
        let pageControl = chain.firstIndex { $0.acceptsFirstResponder && $0.convert($0.bounds, to: nil).minX >= SettingsTheme.sidebarWidth }
        let index = try #require(pageControl, "\(label): no page control in the key view chain")
        let before = chain.prefix(index).filter { String(describing: type(of: $0)) == "KeyViewProxy" && $0.convert($0.bounds, to: nil).minX < SettingsTheme.sidebarWidth }
        #expect(before.count == sidebarStops, "\(label): \(before.count) sidebar stops precede the first page control, expected \(sidebarStops)")
        for (current, next) in zip(chain, chain.dropFirst()) {
            #expect(next.previousKeyView === current, "\(label): previousKeyView of \(type(of: next)) does not mirror nextKeyView")
        }
    }

    /// The page's scroll view and a keyboard stop in it that starts below the fold.
    private func pageScrollAndOffscreenStop(_ window: NSWindow) throws -> (NSScrollView, NSView) {
        var scrolls: [NSScrollView] = []
        func collect(_ view: NSView) {
            if let scroll = view as? NSScrollView, scroll.convert(scroll.bounds, to: nil).minX >= SettingsTheme.sidebarWidth { scrolls.append(scroll) }
            view.subviews.forEach(collect)
        }
        collect(try #require(window.contentView))
        let scroll = try #require(scrolls.max { $0.bounds.height < $1.bounds.height }, "no page scroll view")
        let document = try #require(scroll.documentView)
        let stop = try keyViewChain(window).filter { $0.enclosingScrollView === scroll && $0.acceptsFirstResponder }
            .max { $0.convert($0.bounds, to: document).maxY < $1.convert($1.bounds, to: document).maxY }
        let target = try #require(stop, "no focusable control in the page")
        #expect(target.convert(target.bounds, to: document).maxY > scroll.documentVisibleRect.maxY, "control is not below the fold")
        return (scroll, target)
    }

    /// Tab (and the Shift-Tab path) must bring a control below the fold into view.
    @Test func keyboardFocusScrollsTheControlIntoView() async throws {
        let (controller, window) = try await keyWindow(page: .style, fullKeyboardAccess: true)
        defer { window.close(); _ = controller; FullKeyboardAccessOverride.forced = nil }
        let (scroll, target) = try pageScrollAndOffscreenStop(window)
        let document = try #require(scroll.documentView)
        let chain = try keyViewChain(window)
        let index = try #require(chain.firstIndex { $0 === target })
        #expect(index > 0)
        #expect(window.makeFirstResponder(chain[index - 1]))
        window.selectNextKeyView(nil)
        #expect(window.firstResponder === target, "Tab moved focus to \(String(describing: window.firstResponder))")
        scroll.layoutSubtreeIfNeeded()
        let frame = target.convert(target.bounds, to: document)
        #expect(scroll.documentVisibleRect.contains(frame), "frame \(frame) outside visible \(scroll.documentVisibleRect)")
    }

    /// A click (plain makeFirstResponder) must not move the page.
    @Test func nonKeyboardFocusDoesNotScroll() async throws {
        let (controller, window) = try await keyWindow(page: .style, fullKeyboardAccess: true)
        defer { window.close(); _ = controller; FullKeyboardAccessOverride.forced = nil }
        let (scroll, target) = try pageScrollAndOffscreenStop(window)
        let before = scroll.contentView.bounds.origin
        #expect(window.makeFirstResponder(target))
        #expect(scroll.contentView.bounds.origin == before)
    }

    /// Sends one real key event. With `expecting` it waits on that condition instead of a fixed pause, so a slow SwiftUI update can't
    /// make the assertion that follows read stale state; without it the event is pumped through a few run loop turns.
    private func press(_ key: UInt32, keyCode: UInt16, in window: NSWindow, expecting condition: (@MainActor () -> Bool)? = nil) async throws {
        try sendKey(key, keyCode: keyCode, in: window)
        if let condition {
            try #require(await awaitCondition(condition), "key \(keyCode) never produced the expected state")
        } else {
            await pump()
        }
    }

    private func sendKey(_ key: UInt32, keyCode: UInt16, in window: NSWindow) throws {
        let characters = String(UnicodeScalar(key)!)
        let event = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
        window.sendEvent(event)
    }

    /// The window's initial first responder comes from AppKit's real keyboard UI mode, which the injected flag can't reach: with the machine's
    /// Keyboard navigation on it is the first sidebar row, not the list. Focus the list proxy (the sidebar proxy taller than a single row)
    /// so the test starts from the same place whatever the system setting is. `makeFirstResponder` succeeds at once, but SwiftUI applies
    /// the focus later and until then an arrow is spent moving focus. So readiness is proven by a probe: Down from Style must reach
    /// Appearance, then Up returns to Style. The probe is re-sent only when its first effect never shows, and each wait is on state, not time.
    /// The model is left on `start` with focus on the list.
    private func focusSidebarList(in window: NSWindow, model: SettingsModel, from start: SettingsPage, probe next: SettingsPage) async throws {
        let sidebar = try keyViewChain(window).filter {
            String(describing: type(of: $0)) == "KeyViewProxy" && $0.convert($0.bounds, to: nil).minX < SettingsTheme.sidebarWidth
        }
        let rowHeight = try #require(sidebar.map { $0.bounds.height }.min())
        let list = try #require(sidebar.first { $0.bounds.height > rowHeight * 2 }, "no sidebar list proxy in the key view chain")
        try #require(window.makeFirstResponder(list), "sidebar list refused first responder")
        var ready = false
        for _ in 0..<5 where !ready {
            try sendKey(UInt32(NSDownArrowFunctionKey), keyCode: 125, in: window)
            ready = await awaitCondition(timeout: .seconds(1)) { model.page == next }
        }
        try #require(ready, "sidebar list never reacted to an arrow key after taking focus")
        try await press(UInt32(NSUpArrowFunctionKey), keyCode: 126, in: window, expecting: { model.page == start })
    }

    /// With Keyboard navigation off the list is the focus target and the arrow handlers drive selection. Real key events go through the
    /// window, so deleting `onKeyPress` (or the list's focus) leaves the page where it was and fails this.
    @Test func arrowKeysMoveSidebarSelectionWithKeyboardNavigationOff() async throws {
        let (controller, window) = try await keyWindow(page: .style, fullKeyboardAccess: false, requireKey: true)
        defer { window.close(); _ = controller; FullKeyboardAccessOverride.forced = nil }
        let model = controller.model
        try await focusSidebarList(in: window, model: model, from: .style, probe: .appearance)
        try await press(UInt32(NSDownArrowFunctionKey), keyCode: 125, in: window, expecting: { model.page == .appearance })
        for page in [SettingsPage.style, .transforms, .dictionary, .stats, .home] {
            try await press(UInt32(NSUpArrowFunctionKey), keyCode: 126, in: window, expecting: { model.page == page })
        }
        try await press(UInt32(NSUpArrowFunctionKey), keyCode: 126, in: window)
        #expect(model.page == .home)
    }

    /// Hiding the sidebar while a row has focus hands focus to the toggle; after showing it again arrows move the selection as before.
    @Test func hidingTheSidebarMovesFocusToTheToggleAndArrowsWorkAfterShowingIt() async throws {
        let (controller, window) = try await keyWindow(page: .stats, fullKeyboardAccess: true)
        defer { window.close(); _ = controller; FullKeyboardAccessOverride.forced = nil }
        var rows = SettingsView.sidebarRowProxies(in: window)
        let stats = try #require(SettingsPage.allCases.firstIndex(of: .stats)), dictionary = try #require(SettingsPage.allCases.firstIndex(of: .dictionary))
        #expect(window.makeFirstResponder(rows[stats]))
        window.toggleMouthtypeSidebar(nil)
        await pump()
        #expect(controller.model.sidebarHidden)
        #expect(window.firstResponder === window.sidebarToggle, "responder \(String(describing: window.firstResponder))")
        #expect(SettingsView.sidebarRowProxies(in: window).isEmpty, "page controls are not sidebar rows")
        window.toggleMouthtypeSidebar(nil)
        await pump()
        window.contentView?.layoutSubtreeIfNeeded()
        rows = SettingsView.sidebarRowProxies(in: window)
        #expect(rows.count == SettingsPage.allCases.count)
        #expect(window.makeFirstResponder(rows[stats]))
        await pump()
        try await press(UInt32(NSDownArrowFunctionKey), keyCode: 125, in: window)
        #expect(controller.model.page == .dictionary)
        #expect(window.firstResponder === rows[dictionary])
    }

    /// With Keyboard navigation off the list is what holds focus, and hiding the sidebar still moves it to the toggle.
    @Test func hidingTheSidebarMovesListFocusToTheToggleWithKeyboardNavigationOff() async throws {
        let (controller, window) = try await keyWindow(page: .stats, fullKeyboardAccess: false)
        defer { window.close(); _ = controller; FullKeyboardAccessOverride.forced = nil }
        let sidebar = try keyViewChain(window).filter {
            String(describing: type(of: $0)) == "KeyViewProxy" && $0.convert($0.bounds, to: nil).minX < SettingsTheme.sidebarWidth
        }
        let list = try #require(sidebar.max { $0.bounds.height < $1.bounds.height })
        #expect(window.makeFirstResponder(list))
        window.toggleMouthtypeSidebar(nil)
        await pump()
        #expect(window.firstResponder === window.sidebarToggle, "responder \(String(describing: window.firstResponder))")
    }

    /// Warm open: the window already exists with the ring on one row, and a URL or menu route reopens it on another page. No row may keep the ring.
    @Test func warmPresentLeavesNoSidebarRowFocused() async throws {
        let (controller, window) = try await keyWindow(page: .home, fullKeyboardAccess: true)
        defer { window.close(); _ = controller; FullKeyboardAccessOverride.forced = nil }
        let rows = SettingsView.sidebarRowProxies(in: window)
        let home = try #require(SettingsPage.allCases.firstIndex(of: .home)), stats = try #require(SettingsPage.allCases.firstIndex(of: .stats))
        #expect(window.makeFirstResponder(rows[home]))
        controller.present(page: .stats)
        for _ in 0..<3 {
            try? await Task.sleep(for: .milliseconds(100))
        }
        #expect(controller.model.page == .stats)
        #expect(!rows.contains { $0 === window.firstResponder })
        #expect(!(window.firstResponder is NSText))
        _ = stats
    }

    private func pump() async {
        for _ in 0..<3 { try? await Task.sleep(for: .milliseconds(100)) }
    }

    /// The ring is never on a row other than the selected one: a selection that changes from outside the sidebar (a click or a link
    /// lands here as a plain select) drops a ring left on the old row.
    @Test func selectionChangeNeverLeavesTheRingOnAnotherRow() async throws {
        let (controller, window) = try await keyWindow(page: .home, fullKeyboardAccess: true)
        defer { window.close(); _ = controller; FullKeyboardAccessOverride.forced = nil }
        let rows = SettingsView.sidebarRowProxies(in: window)
        let home = try #require(SettingsPage.allCases.firstIndex(of: .home))
        #expect(window.makeFirstResponder(rows[home]))
        await pump()
        #expect(controller.model.select(.dictionary))
        await pump()
        let dictionary = try #require(SettingsPage.allCases.firstIndex(of: .dictionary))
        for (index, row) in rows.enumerated() where index != dictionary { #expect(window.firstResponder !== row, "ring left on row \(index)") }
    }

    /// Arrow keys with a row focused move the selection and the ring together.
    @Test func arrowKeysMoveRingWithSelectionUnderFullKeyboardAccess() async throws {
        let (controller, window) = try await keyWindow(page: .home, fullKeyboardAccess: true)
        defer { window.close(); _ = controller; FullKeyboardAccessOverride.forced = nil }
        let rows = SettingsView.sidebarRowProxies(in: window)
        let home = try #require(SettingsPage.allCases.firstIndex(of: .home))
        #expect(window.makeFirstResponder(rows[home]))
        await pump()
        try await press(UInt32(NSDownArrowFunctionKey), keyCode: 125, in: window)
        #expect(controller.model.page == .stats)
        let stats = try #require(SettingsPage.allCases.firstIndex(of: .stats))
        #expect(
            window.firstResponder === rows[stats],
            "responder \(String(describing: window.firstResponder)) rows \(rows.map { ObjectIdentifier($0) == ObjectIdentifier(window.firstResponder ?? window) })")
    }

    /// The ring is AppKit's first responder, not the @FocusState, so a page change has to move the responder itself.
    @Test func ringMovesToTheNewPageRowOnlyWhenASidebarRowHasIt() async throws {
        let (controller, window) = try await keyWindow(page: .stats, fullKeyboardAccess: true)
        defer { window.close(); _ = controller; FullKeyboardAccessOverride.forced = nil }
        let rows = SettingsView.sidebarRowProxies(in: window)
        #expect(rows.count == SettingsPage.allCases.count)
        let stats = try #require(SettingsPage.allCases.firstIndex(of: .stats)), dictionary = try #require(SettingsPage.allCases.firstIndex(of: .dictionary))
        #expect(window.makeFirstResponder(rows[stats]))
        #expect(SettingsView.moveSidebarRing(in: window, to: .dictionary))
        #expect(window.firstResponder === rows[dictionary])
        let editor = NSTextView(frame: NSRect(x: 300, y: 100, width: 100, height: 30))
        window.contentView?.addSubview(editor)
        #expect(window.makeFirstResponder(editor))
        #expect(!SettingsView.moveSidebarRing(in: window, to: .stats))
        #expect(window.firstResponder === editor)
        editor.removeFromSuperview()
    }

}
