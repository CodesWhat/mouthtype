import AppKit
import Foundation
import MouthtypeTestSupport
import SwiftUI
import Testing
import MouthtypeCore
@testable import MouthtypeMac

/// The main window's frame: size on each screen, the sidebar toggle, the header strip and the inset page panel.
@MainActor @Suite(.serialized) struct WindowFrameTests {
    private static let large = NSRect(x: 0, y: 0, width: 1920, height: 1050)

    private func model(_ defaults: UserDefaults = TestDefaults.make("WindowFrame")) -> SettingsModel {
        FontRegistry.registerBundledFonts()
        return SettingsModel(defaults: defaults)
    }

    private func controller(
        _ model: SettingsModel, visible: @escaping @MainActor () -> NSRect = { large }, notifications: NotificationCenter = NotificationCenter(),
        dragging: @escaping @MainActor () -> Bool = { false }
    ) throws -> (SettingsWindow, SettingsNSWindow) {
        let controller = SettingsWindow(
            model: model, reduceTransparency: { true }, favicons: SettingsRender.favicons, visibleFrame: { _ in visible() },
            screenNotifications: notifications, isDragging: dragging)
        let window = try #require(controller.window as? SettingsNSWindow)
        window.contentView?.layoutSubtreeIfNeeded()
        return (controller, window)
    }

    private func descendants(of view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap { descendants(of: $0) } }

    // MARK: Size

    @Test(arguments: [
        (NSSize(width: 1920, height: 1050), NSSize(width: 1350, height: 850), NSSize(width: 900, height: 620)),
        (NSSize(width: 1350, height: 850), NSSize(width: 1350, height: 850), NSSize(width: 900, height: 620)),
        (NSSize(width: 1280, height: 770), NSSize(width: 1280, height: 770), NSSize(width: 900, height: 620)),
        (NSSize(width: 800, height: 550), NSSize(width: 800, height: 550), NSSize(width: 800, height: 550)),
    ])
    func windowOpensInsideItsScreen(visible: NSSize, content: NSSize, minimum: NSSize) throws {
        let (controller, window) = try controller(model(), visible: { NSRect(origin: .zero, size: visible) })
        #expect(window.contentRect(forFrameRect: window.frame).size == content)
        #expect(window.contentMinSize == minimum)
        _ = controller
    }

    @Test func movingToASmallerDisplayShrinksTheWindowAndItsMinimum() throws {
        var visible = Self.large
        let (controller, window) = try controller(model(), visible: { visible })
        visible = NSRect(x: 2000, y: 100, width: 800, height: 550)
        controller.windowDidChangeScreen(Notification(name: NSWindow.didChangeScreenNotification, object: window))
        #expect(window.frame == visible)
        #expect(window.contentMinSize == NSSize(width: 800, height: 550))
        visible = Self.large
        controller.windowDidChangeScreen(Notification(name: NSWindow.didChangeScreenNotification, object: window))
        #expect(window.contentMinSize == NSSize(width: 900, height: 620))
        #expect(window.frame.size == NSSize(width: 800, height: 550), "a larger display leaves the size alone")
    }

    @Test func fittedFrameMovesOnlyAsFarAsItMust() {
        let visible = NSRect(x: 0, y: 0, width: 1280, height: 770)
        #expect(SettingsWindowFit.frame(NSRect(x: 100, y: 50, width: 900, height: 620), within: visible) == NSRect(x: 100, y: 50, width: 900, height: 620))
        #expect(SettingsWindowFit.frame(NSRect(x: 600, y: -40, width: 1350, height: 620), within: visible) == NSRect(x: 0, y: 0, width: 1280, height: 620))
    }

    @Test func aWindowStretchedPastOneScreenKeepsItsSize() throws {
        let (controller, window) = try controller(model())
        controller.fitToScreen()  // the first show
        window.setFrame(NSRect(x: 0, y: 0, width: 2600, height: 900), display: false)
        controller.fitToScreen()  // a later present
        #expect(window.frame.width == 2600)
        _ = controller
    }

    @Test func aLowerResolutionOnTheSameDisplayRefits() throws {
        @MainActor final class Screen { var visible = WindowFrameTests.large }
        let screen = Screen()
        let notifications = NotificationCenter()
        let (controller, window) = try controller(model(), visible: { screen.visible }, notifications: notifications)
        controller.fitToScreen()
        screen.visible = NSRect(x: 0, y: 0, width: 1024, height: 700)
        notifications.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        #expect(window.frame.width <= 1024 && window.frame.height <= 700, "\(window.frame)")
        _ = controller
    }

    @Test func draggingToASmallerDisplayResizesOnlyAfterTheDrag() async throws {
        @MainActor final class Screen {
            var visible = WindowFrameTests.large
            var dragging = false
        }
        let screen = Screen()
        let (controller, window) = try controller(model(), visible: { screen.visible }, dragging: { screen.dragging })
        controller.fitToScreen()
        let before = window.frame.size
        screen.dragging = true
        screen.visible = NSRect(x: 2000, y: 100, width: 800, height: 550)
        controller.windowDidChangeScreen(Notification(name: NSWindow.didChangeScreenNotification, object: window))
        try await Task.sleep(for: .milliseconds(350))
        #expect(window.frame.size == before, "no resize while the button is down")
        screen.dragging = false
        #expect(await awaitCondition { window.frame == screen.visible })
        _ = controller
    }

    // MARK: Header

    @Test func trafficLightsSitWhereDrawnAndStayThereAfterAResize() throws {
        let (controller, window) = try controller(model())
        func expectPlaced() throws {
            for light in SettingsNSWindow.trafficLightCentres {
                let button = try #require(window.standardWindowButton(light.button))
                let frame = button.convert(button.bounds, to: nil)
                #expect(abs(frame.midX - light.centre.x) < 0.6, "\(frame) bar \(String(describing: button.superview?.frame)) window \(window.frame)")
                #expect(abs(window.frame.height - frame.midY - light.centre.y) < 0.6, "\(frame)")
            }
        }
        try expectPlaced()
        window.setContentSize(NSSize(width: 1000, height: 700))
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        try expectPlaced()
        _ = controller
    }

    @Test(arguments: [("Maximize", 1, 0), ("Minimize", 0, 1), ("None", 0, 0), (nil, 1, 0)] as [(String?, Int, Int)])
    func doubleClickingTheHeaderFollowsTheTitlebarSetting(action: String?, zooms: Int, minimizes: Int) throws {
        let window = CountingWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        let strip = WindowDragView(frame: NSRect(x: 0, y: 0, width: 300, height: 48))
        strip.doubleClickAction = { action }
        window.contentView?.addSubview(strip)
        let event = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                clickCount: 2, pressure: 1))
        strip.mouseDown(with: event)
        #expect(window.zooms == zooms && window.minimizes == minimizes)
    }

    @Test func theRealWindowHasADragStripAcrossItsHeader() throws {
        let (controller, window) = try controller(model())
        let content = try #require(window.contentView)
        let strip = try #require(descendants(of: content).compactMap { $0 as? WindowDragView }.first)
        #expect(strip.convert(strip.bounds, to: nil) == NSRect(x: 0, y: 850 - 48, width: 1350, height: 48))
        _ = controller
    }

    @Test func theDragStripTakesTheFirstClickInAnInactiveWindow() {
        #expect(WindowDragView().acceptsFirstMouse(for: nil))
    }

    // MARK: Sidebar toggle

    private func keyEvent(_ window: NSWindow) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.command, .control], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "s", charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1))
    }

    @Test func buttonKeyAndMenuToggleTheSidebarAndTheChoiceIsRemembered() throws {
        let name = TestDefaults.name("WindowSidebar")
        let defaults = try #require(TestDefaults.suite(name))
        let model = model(defaults)
        let (controller, window) = try controller(model)
        let button = try #require(window.sidebarToggle)
        #expect(button.convert(button.bounds, to: nil) == NSRect(x: 91, y: 850 - 35, width: 28, height: 24), "\(button.convert(button.bounds, to: nil))")
        #expect(!model.sidebarHidden && button.accessibilityLabel() == "Hide sidebar")

        button.performClick(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(model.sidebarHidden && button.accessibilityLabel() == "Show sidebar")
        #expect(SettingsModel(defaults: defaults).sidebarHidden)

        #expect(window.performKeyEquivalent(with: try keyEvent(window)))
        #expect(!model.sidebarHidden && !SettingsModel(defaults: defaults).sidebarHidden)

        let menu = SettingsMenuSection {}.applicationMenu()
        let view = try #require(menu.items.first { $0.title == "View" }?.submenu)
        let item = try #require(view.items.first)
        #expect(item.keyEquivalent == "s" && item.keyEquivalentModifierMask == [.command, .control])
        #expect(window.validateMenuItem(item) && item.title == "Hide sidebar")
        let action = try #require(item.action)
        _ = window.perform(action, with: item)
        #expect(model.sidebarHidden)
        #expect(window.validateMenuItem(item) && item.title == "Show sidebar")
        _ = controller
    }

    @Test func pagesStayReachableByRouteWithTheSidebarHidden() throws {
        let model = model()
        model.setSidebarHidden(true)
        let (controller, _) = try controller(model)
        for page in SettingsPage.allCases {
            #expect(model.open(.page(page)) && model.page == page)
        }
        _ = controller
    }

    private final class FocusableView: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    @Test func clearingSidebarFocusLeavesTheToggleAndThePageAlone() throws {
        let model = model()
        let (controller, window) = try controller(model)
        let button = try #require(window.sidebarToggle)
        #expect(window.makeFirstResponder(button))
        controller.clearSidebarFocus()
        #expect(window.firstResponder === button, "the toggle keeps focus with the sidebar shown")

        model.setSidebarHidden(true)
        window.contentView?.layoutSubtreeIfNeeded()
        // A page control where the sidebar used to be.
        let control = FocusableView(frame: NSRect(x: 40, y: 200, width: 80, height: 24))
        try #require(window.contentView).addSubview(control)
        #expect(window.makeFirstResponder(control))
        controller.clearSidebarFocus()
        #expect(window.firstResponder === control, "with the sidebar hidden nothing on the left is a sidebar row")
        _ = controller
    }

    // MARK: Contrast

    @Test(arguments: [false, true])
    func frameTextHoldsContrastOnGlassOverBlackAndWhite(dark: Bool) throws {
        func components(_ colour: NSColor) -> (Double, Double, Double, Double) {
            var out = (0.0, 0.0, 0.0, 1.0)
            NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
                let c = colour.usingColorSpace(.sRGB)!
                out = (c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent)
            }
            return out
        }
        func luminance(_ c: (Double, Double, Double, Double)) -> Double {
            func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(c.0) + 0.7152 * linear(c.1) + 0.0722 * linear(c.2)
        }
        let size = NSSize(width: 216, height: 800)
        for backdrop in [Color.black, Color.white] {
            let view = ZStack {
                backdrop; DesignSidebarBackground(solid: false)
            }
            let bitmap = try SettingsRender.render(view, dark: dark, size: size)
            for y in [4, bitmap.pixelsHigh / 2, bitmap.pixelsHigh - 4] {
                let pixel = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: y)?.usingColorSpace(.sRGB))
                let ground = (Double(pixel.redComponent), Double(pixel.greenComponent), Double(pixel.blueComponent), 1.0)
                let sel = components(DesignPalette.NS.sel)
                let selected = (
                    sel.0 * sel.3 + ground.0 * (1 - sel.3), sel.1 * sel.3 + ground.1 * (1 - sel.3), sel.2 * sel.3 + ground.2 * (1 - sel.3), 1.0
                )
                for (label, ink, under) in [
                    ("row", DesignPalette.NS.ink, ground), ("selected row", DesignPalette.NS.ink, selected),
                    ("icon and version", DesignPalette.NS.sideGlyph, ground),
                ] {
                    let (a, b) = (luminance(components(ink)), luminance(under))
                    let value = (max(a, b) + 0.05) / (min(a, b) + 0.05)
                    #expect(value >= 4.5, "\(label) over \(backdrop) dark=\(dark) y=\(y): \(value)")
                }
            }
        }
    }

    @Test(arguments: [false, true])
    func frameTextHoldsContrast(dark: Bool) throws {
        func components(_ colour: NSColor) -> (Double, Double, Double, Double) {
            var out = (0.0, 0.0, 0.0, 1.0)
            NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
                let c = colour.usingColorSpace(.sRGB)!
                out = (c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent)
            }
            return out
        }
        func over(_ top: (Double, Double, Double, Double), _ base: (Double, Double, Double, Double)) -> (Double, Double, Double, Double) {
            let a = top.3
            return (top.0 * a + base.0 * (1 - a), top.1 * a + base.1 * (1 - a), top.2 * a + base.2 * (1 - a), 1)
        }
        func luminance(_ c: (Double, Double, Double, Double)) -> Double {
            func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(c.0) + 0.7152 * linear(c.1) + 0.0722 * linear(c.2)
        }
        func ratio(_ a: (Double, Double, Double, Double), _ b: (Double, Double, Double, Double)) -> Double {
            let (x, y) = (luminance(a), luminance(b))
            return (max(x, y) + 0.05) / (min(x, y) + 0.05)
        }
        let side = components(DesignPalette.NS.sideBase)
        let selected = over(components(DesignPalette.NS.sel), side)
        let panel = components(DesignPalette.NS.panel)
        for (label, text, ground) in [
            ("row", DesignPalette.NS.ink, side), ("selected row", DesignPalette.NS.ink, selected), ("icon and version", DesignPalette.NS.sideGlyph, side),
            ("page title", DesignPalette.NS.ink, panel), ("summary", DesignPalette.NS.ink2, panel),
        ] {
            let value = ratio(over(components(text), ground), ground)
            #expect(value >= 4.5, "\(label) dark=\(dark): \(value)")
        }
    }

    // MARK: Rendering

    private func fixtureModel(_ directory: URL) async throws -> SettingsModel {
        FontRegistry.registerBundledFonts()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try TranscriptStore(url: directory.appendingPathComponent("mouthtype.sqlite"))
        for (index, text) in ["Can you move the review to Thursday afternoon?", "Pick up oat milk, the good bread, and those batteries."].enumerated() {
            let id = try store.begin(DictationStart(startedAt: Date().addingTimeInterval(Double(-index) * 60), target: DictationTarget()))
            try store.recordInsertion(id, InsertionRecord(finalText: text))
        }
        let home = HomeLogModel(store: store)
        await home.loadText()
        let vocabulary = FileVocabulary(url: directory.appendingPathComponent("dictionary.json"))
        let phrases = FilePhrases(url: directory.appendingPathComponent("phrases.json"))
        try phrases.save(original: nil, phrase: Snippet(trigger: "sign off", expansion: "Thanks, talk soon."))
        return SettingsModel(
            defaults: TestDefaults.make("WindowFrameRender"), home: home, spellings: SpellingEditor(store: vocabulary),
            spellingSuggestions: SpellingSuggestionsModel(vocabulary: vocabulary, dismissedURL: directory.appendingPathComponent("dismissed.json")),
            phrases: PhraseEditor(store: phrases),
            customTransforms: CustomTransformEditor(store: CustomTransformStore(url: directory.appendingPathComponent("transforms.json"))))
    }

    /// Every page, both themes, at the opening and minimum sizes, sidebar shown and hidden: the ground shows around an inset panel and
    /// no page scrolls or spills sideways.
    @Test func everyPageRendersInsideThePanel() async throws {
        let directory = TestScratch.folder("mouthtype-window-frame")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try await fixtureModel(directory)
        for hidden in [false, true] {
            model.setSidebarHidden(hidden)
            for size in [SettingsTheme.windowSize, SettingsTheme.minimumSize] {
                for dark in [false, true] {
                    for page in SettingsPage.allCases {
                        model.page = page
                        let label = "\(page.rawValue)-\(dark ? "dark" : "light")-\(Int(size.width))\(hidden ? "-hidden" : "")"
                        let (view, window) = SettingsRender.host(model: model, actions: SettingsActions(), dark: dark, size: size)
                        let edge = hidden ? 8 : SettingsTheme.sidebarWidth
                        for scroll in descendants(of: view).compactMap({ $0 as? NSScrollView }) {
                            let frame = scroll.convert(scroll.bounds, to: view)
                            #expect(frame.minX >= edge - 0.5 && frame.maxX <= size.width - 8 + 0.5, "\(label): scroll view \(frame)")
                            if let document = scroll.documentView {
                                #expect(document.frame.width <= scroll.contentView.bounds.width + 0.5, "\(label): page is wider than the panel")
                            }
                        }
                        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                        view.cacheDisplay(in: view.bounds, to: bitmap)
                        let scale = Double(bitmap.pixelsWide) / size.width
                        func pixel(_ x: Double, _ y: Double) throws -> [Int] {
                            let c = try #require(bitmap.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB))
                            return [c.redComponent, c.greenComponent, c.blueComponent].map { Int(($0 * 255).rounded()) }
                        }
                        let ground = try pixel(size.width - 4, size.height / 2)
                        #expect(try pixel(size.width / 2, 40) == ground, "\(label): the header strip is ground")
                        #expect(try pixel(edge + 4, size.height - 24) != ground, "\(label): the panel starts at \(edge)")
                        #expect(try pixel(edge - 4, size.height - 24) == ground, "\(label): ground left of the panel")
                        #expect(try pixel(size.width / 2, size.height - 3) == ground, "\(label): ground under the panel")
                        #expect(!window.isVisible)
                        try SettingsRender.save(bitmap, name: "window-" + label)
                    }
                }
            }
        }
    }

    @Test func sharedListComponentsKeepTheDrawnRowHeight() {
        let list = NSHostingView(
            rootView: DesignList {
                DesignListHeading("Today")
                Text("One line").designListRow()
            }.frame(width: 400))
        // Heading, hairline, row.
        #expect(list.fittingSize.height >= 53 + 20 + 14 + 1)
    }
}

private final class CountingWindow: NSWindow {
    var zooms = 0
    var minimizes = 0
    override func performZoom(_ sender: Any?) { zooms += 1 }
    override func performMiniaturize(_ sender: Any?) { minimizes += 1 }
}
