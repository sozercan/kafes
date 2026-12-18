import AppKit

enum ConnectionState { case disconnected, connecting, connected, reconnecting }

/// Only the main Kafes process owns a Start button. It stays available when
/// a Windows app's separate Dock process owns the application menu.
final class StartMenu: NSObject {
    enum Command: Equatable {
        case connect
        case launch(String, arguments: String = "")
        case runProgram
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

    func update(_ state: ConnectionState, host: String, programs: [String: URL] = [:]) {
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
            addPrograms(programs)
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

    private func addPrograms(_ saved: [String: URL]) {
        let shortcuts = [
            ("File Explorer", "explorer.exe", "folder"),
            ("Calculator", "calc.exe", "plus.forwardslash.minus"),
            ("Notepad", "notepad.exe", "note.text"),
            ("Paint", "mspaint.exe", "paintpalette"),
        ]
        for (title, program, symbol) in shortcuts {
            add(title, symbol: symbol, command: .launch(program))
        }

        // Match the entire command. A path ending in notepad.exe may point
        // to a different app, and two saved paths may have the same basename.
        let programs = saved.compactMap { program, bundle -> (name: String, path: String, bundle: URL)? in
            guard !shortcuts.contains(where: { $0.1 == program.lowercased() }) else { return nil }
            return (DockAppBundle.displayName(title: "", appID: program), program, bundle)
        }
        guard !programs.isEmpty else { return }
        menu.addItem(.separator())
        let names = shortcuts.map { $0.0 } + programs.map(\.name)
        let groups = Dictionary(grouping: names) { $0.lowercased() }
        let sorted = programs.sorted { ($0.name.lowercased(), $0.path) < ($1.name.lowercased(), $1.path) }
        for (name, path, bundle) in sorted {
            let title = groups[name.lowercased()]?.count == 1 ? name : path
            let item = add(title, symbol: nil, command: .launch(path))
            item.toolTip = path
            item.image = NSWorkspace.shared.icon(forFile: bundle.path)
            item.image?.size = NSSize(width: 16, height: 16)
        }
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
