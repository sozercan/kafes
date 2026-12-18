import AppKit

enum ConnectionState { case disconnected, connecting, connected, reconnecting }

/// Only the main Kafes process owns a Start button. It stays available when
/// a Windows app's separate Dock process owns the application menu.
final class StartMenu: NSObject {
    enum Command: Equatable {
        case connect
        case launch(String, arguments: String = "")
        case runProgram
        case customize
        case disconnect
        case quit
    }

    let menu = NSMenu(title: "Windows Start")
    var onSelect: ((Command) -> Void)?
    private var statusItem: NSStatusItem?

    func install(delegate: NSMenuDelegate) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in
            NSColor.black.setFill()
            for x in [0, 9] {
                for y in [0, 9] {
                    NSRect(x: x, y: y, width: 7, height: 7).fill()
                }
            }
            return true
        }
        image.isTemplate = true
        item.button?.image = image
        item.button?.toolTip = "Kafes — Windows Start"
        item.button?.setAccessibilityLabel("Windows Start")
        menu.delegate = delegate
        item.menu = menu
        statusItem = item
    }

    /// A menu left open across a disconnect must not launch into a new session.
    func invalidate() {
        menu.cancelTracking()
        menu.removeAllItems()
    }

    func update(
        _ state: ConnectionState, host: String, programs: [String: URL] = [:],
        preferences: [StartMenuShortcuts.Entry] = []
    ) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        switch state {
        case .disconnected:
            add("Connect to Windows…", symbol: "desktopcomputer", command: .connect)
        case .connecting:
            header("Connecting to \(host)…")
            add("Cancel Connection", symbol: "xmark.circle", command: .disconnect)
        case .reconnecting:
            header("Reconnecting to \(host)…")
            add("Disconnect", symbol: "eject", command: .disconnect)
        case .connected:
            header("Connected to \(host)")
            add("All Apps…", symbol: "square.grid.3x3", command: .launch("explorer.exe", arguments: "shell:AppsFolder"))
            add("Run Program…", symbol: "play.rectangle", command: .runProgram)
            menu.addItem(.separator())
            addPrograms(StartMenuShortcuts(saved: programs, preferences: preferences))
            add("Customize Start Menu…", symbol: "slider.horizontal.3", command: .customize)
            menu.addItem(.separator())
            add("Disconnect", symbol: "eject", command: .disconnect)
        }
        menu.addItem(.separator())
        add("Quit Kafes", symbol: "power", command: .quit)
    }

    private func header(_ title: String) {
        if #available(macOS 14, *) {
            menu.addItem(.sectionHeader(title: title))
        } else {
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
        }
    }

    private func addPrograms(_ shortcuts: StartMenuShortcuts) {
        let visible = shortcuts.visible
        guard !visible.isEmpty else { return }
        let names = visible.map { StartMenuShortcuts.name($0.program) }
        let groups = Dictionary(grouping: names) { $0.lowercased() }
        for (index, entry) in visible.enumerated() {
            if index == StartMenuShortcuts.builtIns.count, shortcuts.preferences.isEmpty {
                menu.addItem(.separator())
            }
            let name = names[index]
            let builtIn = StartMenuShortcuts.builtIns.contains { $0.program == entry.program }
            let title = builtIn || groups[name.lowercased()]?.count == 1 ? name : entry.program
            let item = add(title, symbol: nil, command: .launch(entry.program))
            item.toolTip = entry.program
            item.image = shortcuts.image(for: entry.program)
        }
        menu.addItem(.separator())
    }

    @discardableResult
    private func add(_ title: String, symbol: String?, command: Command) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: #selector(selectItem(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = command
        if let symbol {
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        // AppKit hides menu images by default starting with macOS 27.
        #if compiler(>=6.4)
        if #available(macOS 27, *) {
            item.preferredImageVisibility = .visible
        }
        #endif
        return item
    }

    @objc private func selectItem(_ item: NSMenuItem) {
        guard item.menu === menu, let command = item.representedObject as? Command else { return }
        onSelect?(command)
    }
}
