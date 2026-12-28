import AppKit

@MainActor final class SettingsMenuSection: NSObject, MenuSection {
    private let open: @MainActor () -> Void
    private let openHome: @MainActor () -> Void
    private let showHelp: @MainActor () -> Void
    private let homeItem = NSMenuItem(title: "Open Mouthtype", action: nil, keyEquivalent: "")
    private let item = NSMenuItem(title: "Settings…", action: nil, keyEquivalent: ",")
    var items: [NSMenuItem] { [homeItem, item] }

    /// `openHome` lands on the Home page. `open` is Settings…, which lands on General.
    init(
        open: @escaping @MainActor () -> Void, openHome: @escaping @MainActor () -> Void = {},
        showHelp: @escaping @MainActor () -> Void = HelpMenuSection.showGuide
    ) {
        self.open = open
        self.openHome = openHome
        self.showHelp = showHelp
        super.init()
        homeItem.target = self
        homeItem.action = #selector(presentHome)
        item.target = self
        item.action = #selector(presentSettings)
    }

    /// Installs the main menu and registers the Window and Help menus with the app.
    func install(on app: NSApplication) {
        let main = applicationMenu()
        app.mainMenu = main
        app.windowsMenu = main.items.first { $0.title == "Window" }?.submenu
        app.helpMenu = main.items.first { $0.title == "Help" }?.submenu
    }

    func applicationMenu() -> NSMenu {
        let main = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) {
            let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: title)
            items.forEach(submenu.addItem)
            parent.submenu = submenu
            main.addItem(parent)
        }
        let home = NSMenuItem(title: "Open Mouthtype", action: #selector(presentHome), keyEquivalent: "")
        home.target = self
        let settings = NSMenuItem(title: "Settings…", action: #selector(presentSettings), keyEquivalent: ",")
        settings.target = self
        add("Mouthtype", [home, settings, .separator(), NSMenuItem(title: "Quit Mouthtype", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")])
        add("File", [NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")])
        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        add(
            "Edit",
            [
                NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"),
                redo,
                .separator(),
                NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"),
                NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"),
                NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"),
                NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"),
                NSMenuItem(title: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: ""),
            ])
        // No target: the Mouthtype window takes it through the responder chain and names it Hide or Show.
        let sidebar = NSMenuItem(title: SidebarToggle.label(hidden: false), action: #selector(SettingsNSWindow.toggleMouthtypeSidebar(_:)), keyEquivalent: "s")
        sidebar.keyEquivalentModifierMask = [.command, .control]
        add("View", [sidebar])
        add(
            "Window",
            [
                NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"),
                NSMenuItem(title: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""),
                .separator(),
                NSMenuItem(title: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: ""),
            ])
        let help = NSMenuItem(title: "Mouthtype Help", action: #selector(presentHelp), keyEquivalent: "")
        help.target = self
        add("Help", [help])
        return main
    }

    @objc private func presentSettings() { open() }
    @objc private func presentHome() { openHome() }
    @objc private func presentHelp() { showHelp() }
}
