import AppKit

enum ConnectionState { case disconnected, connecting, connected, reconnecting }

/// The main Kafes process owns Start even when another app owns the application menu.
final class StartMenu: NSObject {
    enum Command: Equatable {
        case connect, runProgram, customize, disconnect, quit
        case launch(String, arguments: String = "")
    }

    let menu = NSMenu(title: "Windows Start")
    var onSelect: ((Command) -> Void)?
    private var statusItem: NSStatusItem?
    private var displayed: (ConnectionState, String, [String: URL], [StartMenuShortcuts.Entry], [String: [Int]])?
    private static let icons = DispatchQueue(label: "dev.kafes.start-icons", qos: .userInitiated)

    func install(delegate: NSMenuDelegate) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "square.grid.2x2.fill", accessibilityDescription: "Windows Start")
        item.button?.setAccessibilityLabel("Windows Start")
        item.button?.toolTip = "Kafes — Windows Start"
        menu.delegate = delegate
        item.menu = menu
        statusItem = item
    }

    func open() {
        statusItem?.button?.performClick(nil)
    }

    func invalidate() {
        displayed = nil
        menu.cancelTracking()
        menu.removeAllItems()
    }

    func update(
        _ state: ConnectionState, host: String, programs: [String: URL] = [:],
        preferences: [StartMenuShortcuts.Entry] = []
    ) {
        // DockAppBundle uses Finder's custom icon. Overwriting its resource
        // fork changes the icon file's metadata without touching the directory.
        let changes = programs.mapValues { url in
            let path = url.path
            return [path, path + "/Icon\r"].map { file in
                var info = stat()
                guard stat(file, &info) == 0 else { return 0 }
                return info.st_ctimespec.tv_sec * 1_000_000_000 + info.st_ctimespec.tv_nsec
            }
        }
        let inputs = (state, host, programs, preferences, changes)
        if let displayed, displayed == inputs { return }
        displayed = inputs
        menu.removeAllItems()
        menu.autoenablesItems = false
        switch state {
        case .disconnected:
            add("Connect to Windows…", "desktopcomputer", .connect)
        case .connecting:
            header("Connecting to \(host)…")
            add("Cancel Connection", "xmark.circle", .disconnect)
        case .reconnecting:
            header("Reconnecting to \(host)…")
            add("Disconnect", "eject", .disconnect)
        case .connected:
            header("Connected to \(host)")
            add("All Apps…", "square.grid.3x3", .launch("explorer.exe", arguments: "shell:AppsFolder"))
            add("Run Program…", "play.rectangle", .runProgram)
            menu.addItem(.separator())
            let shortcuts = StartMenuShortcuts(saved: programs, preferences: preferences)
            let visible = shortcuts.visible
            let groups = Dictionary(grouping: visible) { $0.name.lowercased() }
            for (index, entry) in visible.enumerated() {
                if index == StartMenuShortcuts.builtIns.count, shortcuts.preferences.isEmpty {
                    menu.addItem(.separator())
                }
                let name = entry.name
                let title = entry.builtIn != nil || groups[name.lowercased()]?.count == 1 ? name : entry.program
                let item = add(title, entry.symbol, .launch(entry.program))
                item.toolTip = entry.program
                guard entry.builtIn == nil, programs[entry.program] != nil else { continue }
                // Launch Services can take tens of milliseconds per new bundle.
                Self.icons.async { [weak item] in
                    guard item != nil else { return }
                    let image = shortcuts.image(for: entry)
                    DispatchQueue.main.async { [weak item] in item?.image = image }
                }
            }
            if !visible.isEmpty { menu.addItem(.separator()) }
            add("Customize Start Menu…", "slider.horizontal.3", .customize)
            menu.addItem(.separator())
            add("Disconnect", "eject", .disconnect)
        }
        menu.addItem(.separator())
        add("Quit Kafes", "power", .quit)
    }

    private func header(_ title: String) {
        if #available(macOS 14, *) {
            menu.addItem(.sectionHeader(title: title))
        } else {
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
        }
    }

    @discardableResult
    private func add(_ title: String, _ symbol: String, _ command: Command) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: #selector(selectItem(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = command
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        #if compiler(>=6.4)
        if #available(macOS 27, *) { item.preferredImageVisibility = .visible }
        #endif
        return item
    }

    @objc private func selectItem(_ item: NSMenuItem) {
        guard item.menu === menu, let command = item.representedObject as? Command else { return }
        onSelect?(command)
    }
}
