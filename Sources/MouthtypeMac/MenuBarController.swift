import AppKit

@MainActor
public protocol MenuSection {
    var items: [NSMenuItem] { get }
    func refresh()
    /// True when a finished take changes what this section shows, so it is refreshed between takes without the
    /// menu-open refresh of every section and the system diagnostics.
    var refreshesAfterTake: Bool { get }
    /// A take finished and `refreshesAfterTake` is true. Defaults to `refresh()`; a section whose refresh costs a read can
    /// instead note that it is out of date and read when the menu opens.
    func takeFinished()
    /// Called as the menu is about to open, before it starts tracking. Anything that reads another app's state through
    /// Accessibility has to do it here: once the menu is tracking, the system-wide focused element is empty.
    func prepareForMenuOpen()
    /// Called when the menu closes, so a read still in flight can be dropped.
    func menuDidClose()
}

extension MenuSection {
    public func refresh() {}
    public var refreshesAfterTake: Bool { false }
    public func takeFinished() { refresh() }
    public func prepareForMenuOpen() {}
    public func menuDidClose() {}
}

@MainActor final class DailyMenu: NSObject, NSMenuDelegate {
    let menu = NSMenu()
    private var sections: [(section: any MenuSection, startsGroup: Bool, isFooter: Bool)] = []
    private let startItem = NSMenuItem(title: "Start Dictation", action: nil, keyEquivalent: "")
    private let stopItem = NSMenuItem(title: "Stop Dictation", action: nil, keyEquivalent: "")
    private let cancelItem = NSMenuItem(title: "Cancel Dictation", action: nil, keyEquivalent: "")
    private let aboutItem = NSMenuItem(title: "About Mouthtype", action: nil, keyEquivalent: "")
    private let supportItem = NSMenuItem(title: SupportLinks.menuTitle, action: nil, keyEquivalent: "")
    /// A custom action rather than `terminate:`, since macOS 26 gives standard-action items a system icon and this menu is plain text.
    private let quitItem = NSMenuItem(title: "Quit", action: nil, keyEquivalent: "q")
    private var handsFree = false
    var onStartDictation: (@MainActor () -> Void)? {
        didSet { rebuild() }
    }
    var onStopDictation: (@MainActor () -> Void)?
    var onCancelDictation: (@MainActor () -> Void)?
    var onRefresh: (@MainActor () -> Void)?
    var dictationControlItems: [NSMenuItem] { [stopItem, cancelItem] }

    override init() {
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        for (item, action) in [(startItem, #selector(start)), (stopItem, #selector(stop)), (cancelItem, #selector(cancel)), (aboutItem, #selector(about)), (quitItem, #selector(quit))] {
            item.target = self
            item.action = action
        }
        supportItem.submenu = Self.supportSubmenu(target: self)
        rebuild()
    }

    private static func supportSubmenu(target: DailyMenu) -> NSMenu {
        let submenu = NSMenu(title: SupportLinks.menuTitle)
        for destination in SupportLinks.all {
            let item = NSMenuItem(title: destination.title, action: #selector(openSupportLink(_:)), keyEquivalent: "")
            item.target = target
            item.representedObject = destination.url
            submenu.addItem(item)
        }
        return submenu
    }

    func add(section: any MenuSection, startsGroup: Bool = true, isFooter: Bool = false) {
        sections.append((section, startsGroup, isFooter))
        rebuild()
    }

    func setHandsFree(_ active: Bool) { handsFree = active; rebuild() }
    func refresh() {
        onRefresh?()
        sections.forEach { $0.section.refresh() }
        rebuild()
    }
    /// A take finished: refresh only the sections that show takes. The full refresh (diagnostics, IOHID, every
    /// section) still runs when the menu opens.
    func refreshAfterTake() {
        sections.lazy.filter(\.section.refreshesAfterTake).forEach { $0.section.takeFinished() }
        rebuild()
    }
    /// Rebuilds the menu from what the sections show now, for a section whose items changed after an asynchronous read.
    func relayout() { rebuild() }
    func menuNeedsUpdate(_ menu: NSMenu) {
        sections.forEach { $0.section.prepareForMenuOpen() }
        refresh()
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        sections.forEach { $0.section.menuDidClose() }
    }

    private func rebuild() {
        menu.removeAllItems()
        var groups: [[NSMenuItem]] = []
        if handsFree {
            groups.append([stopItem, cancelItem])
        } else if onStartDictation != nil {
            groups.append([startItem])
        }
        for entry in sections where !entry.isFooter {
            let visible = entry.section.items.filter { !$0.isHidden && !$0.isSeparatorItem }
            guard !visible.isEmpty else { continue }
            if entry.startsGroup || groups.isEmpty { groups.append(visible) } else { groups[groups.count - 1].append(contentsOf: visible) }
        }
        let footer = sections.filter(\.isFooter).flatMap { $0.section.items.filter { !$0.isHidden && !$0.isSeparatorItem } } + [aboutItem, supportItem, quitItem]
        groups.append(footer)
        for (index, group) in groups.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            group.forEach(menu.addItem)
        }
    }

    @objc private func start() { onStartDictation?() }
    @objc private func stop() { onStopDictation?() }
    @objc private func cancel() { onCancelDictation?() }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func about() {
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: [.credits: SupportLinks.credits()])
    }
    @objc private func openSupportLink(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }
}

@MainActor public final class MenuBarController: NSObject {
    private let statusItem: NSStatusItem
    private let daily = DailyMenu()
    var onStartDictation: (@MainActor () -> Void)? {
        get { daily.onStartDictation }
        set { daily.onStartDictation = newValue }
    }
    var onStopDictation: (@MainActor () -> Void)? {
        get { daily.onStopDictation }
        set { daily.onStopDictation = newValue }
    }
    var onCancelDictation: (@MainActor () -> Void)? {
        get { daily.onCancelDictation }
        set { daily.onCancelDictation = newValue }
    }
    var onRefresh: (@MainActor () -> Void)? {
        get { daily.onRefresh }
        set { daily.onRefresh = newValue }
    }
    var dictationControlItems: [NSMenuItem] { daily.dictationControlItems }

    public override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                self.applyGlyph()
            }
        }
        setIcon(.idle)
        statusItem.menu = daily.menu
    }

    deinit {
        if let accessibilityObserver { NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver) }
    }

    private var icon = StatusIcon.idle
    private var level: Float = 0
    private var gate = StatusGlyphGate()
    private var reduceMotion = false
    private nonisolated(unsafe) var accessibilityObserver: NSObjectProtocol?
    private let images: [String: NSImage] = Dictionary(
        uniqueKeysWithValues: StatusIcon.allCases.flatMap { icon in
            (icon == .recording ? StatusIcon.recordingFiles : [icon.glyphName]).compactMap { name in
                StatusIcon.loadImage(named: name, description: icon.accessibilityDescription).map { (name, $0) }
            }
        })

    /// The status item's VoiceOver label.
    var statusAccessibilityLabel: String? { statusItem.button?.accessibilityLabel() }

    /// UI smoke only: tells the test that launch has finished. The identifier survives later icon and label changes.
    func markReadyForUISmoke() { statusItem.button?.setAccessibilityIdentifier(UISmoke.readyIdentifier) }

    /// `--status-icon recording` pins a static recording glyph for screenshots, so the level doesn't animate it.
    var isPinned = false

    /// The glyph file currently committed to the status item.
    var currentGlyphFile: String? { gate.file }

    func setIcon(_ icon: StatusIcon) {
        if icon != .recording { level = 0 }
        self.icon = icon
        applyGlyph()
    }

    /// The pill's smoothed meter level, 0...1. Only the recording icon follows it.
    func setLevel(_ level: Float) {
        self.level = level
        if icon == .recording, !isPinned { applyGlyph() }
    }

    private func applyGlyph() {
        guard
            let file = gate.next(
                icon: icon, level: level, reduceMotion: reduceMotion || isPinned,
                now: ProcessInfo.processInfo.systemUptime, canShow: { images[$0] != nil }),
            let image = images[file]
        else { return }
        statusItem.button?.image = image
        statusItem.button?.setAccessibilityLabel(icon.accessibilityDescription)
    }
    func setHandsFree(_ active: Bool) { daily.setHandsFree(active) }
    public func refresh() { daily.refresh() }
    func refreshAfterTake() { daily.refreshAfterTake() }
    func relayout() { daily.relayout() }
    public func add(section: any MenuSection, startsGroup: Bool = true, isFooter: Bool = false) { daily.add(section: section, startsGroup: startsGroup, isFooter: isFooter) }
}
