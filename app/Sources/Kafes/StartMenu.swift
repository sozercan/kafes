import AppKit

enum ConnectionState { case disconnected, connecting, connected, reconnecting }

/// The main Kafes process owns Start even when another app owns the application menu.
final class StartMenu: NSObject {
    enum Command: Equatable {
        case connect, runProgram, customize, toggleWindowMode, toggleDesktop, disconnect, quit
        case launch(String, arguments: String = "")
    }

    let menu = NSMenu(title: "Windows Start")
    var onSelect: ((Command) -> Void)?
    private var statusItem: NSStatusItem?
    private var displayed: (ConnectionState, String, [String: URL], [StartMenuShortcuts.Entry], [String: [Int]], WindowMode)?
    private static let icons = DispatchQueue(label: "dev.kafes.start-icons", qos: .userInitiated)

    static func icon(size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            NSImage(named: NSImage.applicationIconName)?.draw(in: rect)
            return true
        }
    }

    func install(delegate: NSMenuDelegate) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let symbol = NSImage(systemSymbolName: "square.grid.2x2.fill", accessibilityDescription: "Windows Start")
        item.button?.image = symbol?.withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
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
        preferences: [StartMenuShortcuts.Entry] = [], windowMode: WindowMode = .separate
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
        let inputs = (state, host, programs, preferences, changes, windowMode)
        if let displayed, displayed == inputs { return }
        displayed = inputs
        menu.removeAllItems()
        menu.autoenablesItems = false
        header(state, host: host)
        menu.addItem(.separator())
        switch state {
        case .disconnected:
            add("Connect to Windows…", "desktopcomputer", .connect)
        case .connecting:
            add("Cancel Connection", "xmark.circle", .disconnect)
        case .reconnecting:
            if windowMode == .single || windowMode == .transitioning { addWindowMode(windowMode) }
            add("Disconnect", "eject", .disconnect)
        case .connected where windowMode == .desktop:
            addDesktopSwitch(toDesktop: false)
            add("Disconnect", "eject", .disconnect)
        case .connected:
            let shortcuts = StartMenuShortcuts(saved: programs, preferences: preferences)
            let visible = shortcuts.visible
            let groups = Dictionary(grouping: visible) { $0.name.lowercased() }
            for entry in visible {
                let name = entry.name
                let title = entry.builtIn != nil || groups[name.lowercased()]?.count == 1 ? name : entry.program
                let item = add(title, entry.icon, .launch(entry.program))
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
            add("All Apps…", "square.grid.3x3", .launch("explorer.exe", arguments: "shell:AppsFolder"))
            add("Run Program…", "terminal", .runProgram)
            add("Customize Start Menu…", "slider.horizontal.3", .customize)
            menu.addItem(.separator())
            addWindowMode(windowMode)
            addDesktopSwitch(toDesktop: true).isEnabled = windowMode != .transitioning
            add("Disconnect", "eject", .disconnect)
        }
        if state != .connected { menu.addItem(.separator()) }
        add("Quit Kafes", "power", .quit)
    }

    @discardableResult
    private func addDesktopSwitch(toDesktop: Bool) -> NSMenuItem {
        let title = toDesktop ? "Switch to Windows Desktop" : "Switch to Windows Apps"
        let symbol = toDesktop ? "desktopcomputer" : "macwindow.on.rectangle"
        let item = add(title, NSImage(systemSymbolName: symbol, accessibilityDescription: nil), .toggleDesktop)
        if #available(macOS 14.4, *) { item.subtitle = "Reconnects to this PC" }
        item.toolTip = "Reconnect to the same PC and account. Windows may ask you to sign in again."
        return item
    }

    private func addWindowMode(_ mode: WindowMode) {
        let separate = mode == .separate
        let symbol = separate ? "macwindow" : "macwindow.on.rectangle"
        let item = add(separate ? "Use Single Window" : "Use Separate Windows",
                       NSImage(systemSymbolName: symbol, accessibilityDescription: nil), .toggleWindowMode)
        item.isEnabled = mode != .transitioning
    }

    // Only the status is custom. AppKit handles all interactive menu rows.
    private func header(_ state: ConnectionState, host: String) {
        let status: String
        let color: NSColor
        switch state {
        case .disconnected: (status, color) = ("Disconnected", .tertiaryLabelColor)
        case .connecting: (status, color) = ("Connecting…", .systemOrange)
        case .reconnecting: (status, color) = ("Reconnecting…", .systemOrange)
        case .connected: (status, color) = ("Connected", .systemGreen)
        }

        let name = NSTextField(labelWithString: state == .disconnected ? "Kafes" : host)
        name.font = .systemFont(ofSize: 14, weight: .semibold)
        name.usesSingleLineMode = true
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentHuggingPriority(.init(1), for: .horizontal)
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let dot = NSImageView()
        dot.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 7, weight: .regular))
        dot.contentTintColor = color
        let label = NSTextField(labelWithString: status)
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        let row = NSStackView(views: [NSImageView(image: Self.icon(size: 30)), name, dot, label])
        row.distribution = .fill
        row.spacing = 10
        row.setCustomSpacing(4, after: dot)
        let header = NSView(frame: NSRect(x: 0, y: 0, width: 274, height: 46))
        header.autoresizingMask = [.width]
        row.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -14),
            row.centerYAnchor.constraint(equalTo: header.centerYAnchor),
        ])
        let title = state == .connected ? "Connected to \(host)" : "\(name.stringValue), \(status)"
        let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.view = header
        item.toolTip = title
        item.setAccessibilityLabel(title)
    }

    private func add(_ title: String, _ symbol: String, _ command: Command) {
        add(title, NSImage(systemSymbolName: symbol, accessibilityDescription: nil), command)
    }

    @discardableResult
    private func add(_ title: String, _ image: NSImage?, _ command: Command) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: #selector(selectItem(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = command
        item.image = image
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
