import AppKit

/// The main Kafes process owns Start even when another app owns the application menu.
@MainActor
final class StartMenu: NSObject {
    enum State: Equatable {
        case disconnected([SavedPC] = []), connecting(String), reconnecting(String), desktop(String)
        case apps(String, programs: [String: URL] = [:], preferences: [StartMenuShortcuts.Entry] = [],
                  installed: InstalledApps.Snapshot = .init([]))
    }

    enum Command: Equatable {
        case connect(SavedPC?), runProgram, customize, toggleDesktop, disconnect, quit
        case launch(String, arguments: String = "")
    }

    let menu = NSMenu(title: "Windows Start")
    var onSelect: ((Command) -> Void)?
    /// How long Windows takes to answer, in milliseconds. It changes the open menu in place.
    var latency: Int? { didSet { showLatency() } }
    /// The first item and its status while connected.
    private var connected: (item: NSMenuItem, status: NSTextField)?
    private var statusItem: NSStatusItem?
    private var dockMenu: NSMenu?
    private var displayed: (State, [String: [Int]])?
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

    /// Session events arrive on the main queue. Opened from there, the menu would hold up all
    /// that follow until it closes, so open it from the run loop.
    func open() {
        RunLoop.main.perform { [weak self] in
            MainActor.assumeIsolated { _ = self?.statusItem?.button?.performClick(nil) }
        }
    }

    func invalidate() {
        displayed = nil
        menu.cancelTracking()
        menu.removeAllItems()
        connected = nil
        dockMenu = nil
    }

    /// The Dock shows plain items only, below its own.
    func makeDockMenu(_ state: State) -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ command: Command) {
            let item = menu.addItem(withTitle: title, action: #selector(selectItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = command
        }
        switch state {
        case let .disconnected(pcs):
            for (title, pc) in Self.titles(for: pcs) { add(title, .connect(pc)) }
            if !pcs.isEmpty { menu.addItem(.separator()) }
            add("Connect to Windows…", .connect(nil))
        case .connecting:
            add("Cancel Connection", .disconnect)
        case .reconnecting:
            add("Disconnect", .disconnect)
        case .desktop:
            add("Switch to Windows Apps (Reconnect)", .toggleDesktop)
            menu.addItem(.separator())
            add("Disconnect", .disconnect)
        case let .apps(_, programs, preferences, _):
            let visible = StartMenuShortcuts(saved: programs, preferences: preferences).visible
            for (title, entry) in Self.titles(for: visible) { add(title, .launch(entry.program)) }
            if !visible.isEmpty { menu.addItem(.separator()) }
            add("All Apps…", Self.allApps)
            add("Run Program…", .runProgram)
            add("Customize Start Menu…", .customize)
            menu.addItem(.separator())
            add("Switch to Windows Desktop (Reconnect)", .toggleDesktop)
            add("Disconnect", .disconnect)
        }
        dockMenu = menu
        return menu
    }

    /// Names the account only where the PC alone does not tell two apart.
    private static func titles(for pcs: [SavedPC]) -> [(String, SavedPC)] {
        let hosts = Dictionary(grouping: pcs) { $0.host.lowercased() }
        var userCounts: [String: [String: Int]] = [:]
        for (host, accounts) in hosts where accounts.count > 1 {
            var counts: [String: Int] = [:]
            for account in accounts {
                counts[account.username.lowercased(), default: 0] += 1
            }
            userCounts[host] = counts
        }
        return pcs.map { pc in
            guard let counts = userCounts[pc.host.lowercased()] else { return ("Connect to \(pc.host)", pc) }
            let isUnique = counts[pc.username.lowercased()] == 1
            let user = isUnique ? pc.username : pc.loginName
            return ("Connect to \(pc.host) as \(user)", pc)
        }
    }

    /// Shows the whole path only where programs share a name.
    private static func titles(for entries: [StartMenuShortcuts.Entry]) -> [(String, StartMenuShortcuts.Entry)] {
        let groups = Dictionary(grouping: entries) { $0.name.lowercased() }
        return entries.map { entry in
            let isUnique = entry.builtIn != nil || groups[entry.name.lowercased()]?.count == 1
            return (isUnique ? entry.name : entry.program, entry)
        }
    }

    private static let allApps = Command.launch("explorer.exe", arguments: "shell:AppsFolder")

    func update(_ state: State) {
        // DockAppBundle uses Finder's custom icon. Overwriting its resource
        // fork changes the icon file's metadata without touching the directory.
        let programs: [String: URL] = if case let .apps(_, urls, _, _) = state { urls } else { [:] }
        let changes = programs.mapValues { url in
            let path = url.path
            return [path, path + "/Icon\r"].map { file in
                var info = stat()
                guard stat(file, &info) == 0 else { return 0 }
                return info.st_ctimespec.tv_sec * 1_000_000_000 + info.st_ctimespec.tv_nsec
            }
        }
        let inputs = (state, changes)
        if let displayed, displayed == inputs { return }
        displayed = inputs
        menu.removeAllItems()
        connected = nil
        menu.autoenablesItems = false
        switch state {
        case let .disconnected(pcs):
            header("Kafes", "Disconnected", .tertiaryLabelColor)
            for (title, pc) in Self.titles(for: pcs) {
                add(title, "play.desktopcomputer", .connect(pc)).toolTip = "Connect as \(pc.loginName) on \(pc.host)"
            }
            add("Connect to Windows…", "desktopcomputer", .connect(nil))
            menu.addItem(.separator())
        case let .connecting(host):
            header(host, "Connecting…", .systemOrange)
            add("Cancel Connection", "xmark.circle", .disconnect)
            menu.addItem(.separator())
        case let .reconnecting(host):
            header(host, "Reconnecting…", .systemOrange)
            add("Disconnect", "eject", .disconnect)
            menu.addItem(.separator())
        case let .apps(host, _, _, _), let .desktop(host):
            connected = header(host, "Connected", .systemGreen, title: "Connected to \(host)")
            showLatency()
            if case let .apps(_, _, preferences, installed) = state {
                addPrograms(programs, preferences: preferences, installed: installed)
                addDesktopSwitch(toDesktop: true)
            } else {
                addDesktopSwitch(toDesktop: false)
            }
            add("Disconnect", "eject", .disconnect)
        }
        add("Quit Kafes", "power", .quit)
    }

    private func addPrograms(
        _ programs: [String: URL], preferences: [StartMenuShortcuts.Entry], installed: InstalledApps.Snapshot
    ) {
        let shortcuts = StartMenuShortcuts(saved: programs, preferences: preferences)
        let visible = shortcuts.visible
        let icons = installed.icons
        for (title, entry) in Self.titles(for: visible) {
            let item = add(title, icons[entry.program.lowercased()] ?? entry.icon, .launch(entry.program))
            item.toolTip = entry.path ?? entry.name
            guard entry.builtIn == nil, icons[entry.program.lowercased()] == nil, programs[entry.program] != nil else { continue }
            // Launch Services can take tens of milliseconds per new bundle.
            let show: @MainActor @Sendable (NSImage) -> Void = { [weak item] in item?.image = $0 }
            Self.icons.async {
                let image = shortcuts.image(for: entry, icons: [:])
                DispatchQueue.main.async { show(image) }
            }
        }
        if !visible.isEmpty { menu.addItem(.separator()) }
        addAllApps(installed.apps, icons: icons)
        add("Run Program…", "terminal", .runProgram)
        add("Customize Start Menu…", "slider.horizontal.3", .customize)
        menu.addItem(.separator())
    }

    /// Without a list, File Explorer shows the apps instead.
    private func addAllApps(_ installed: [InstalledApp], icons: [String: NSImage]) {
        guard !installed.isEmpty else {
            add("All Apps…", "square.grid.3x3", Self.allApps).toolTip = "Browse the PC’s apps in Windows File Explorer."
            return
        }
        let all = NSMenu(title: "All Apps")
        all.autoenablesItems = false
        let byName = Dictionary(grouping: installed) { $0.name.lowercased() }
        for app in installed {
            let icon = icons[app.program.lowercased()] ?? StartMenuShortcuts.Entry(program: app.program).icon
            let duplicate = byName[app.name.lowercased()]?.count != 1
            let title = duplicate ? "\(app.name) — \(app.id)" : app.name
            let item = add(title, icon, .launch(app.program), to: all)
            item.toolTip = duplicate ? title : StartMenuShortcuts.Entry(program: app.program).path ?? app.name
        }
        all.addItem(.separator())
        add("Open in File Explorer…", nil, Self.allApps, to: all)
        let item = menu.addItem(withTitle: all.title, action: nil, keyEquivalent: "")
        show(NSImage(systemSymbolName: "square.grid.3x3", accessibilityDescription: nil), in: item)
        item.submenu = all
    }

    private func addDesktopSwitch(toDesktop: Bool) {
        let title = toDesktop ? "Switch to Windows Desktop" : "Switch to Windows Apps"
        let symbol = toDesktop ? "desktopcomputer" : "macwindow.on.rectangle"
        let item = add(title, NSImage(systemSymbolName: symbol, accessibilityDescription: nil), .toggleDesktop)
        if #available(macOS 14.4, *) { item.subtitle = "Reconnects to this PC" }
        item.toolTip = "Reconnect to the same PC and account. Windows may ask you to sign in again."
    }

    private func showLatency() {
        guard let connected else { return }
        // The green dot says that it is connected, and the name of the PC needs the space.
        connected.status.stringValue = latency.map { $0 < 1 ? "<1 ms" : "\($0) ms" } ?? "Connected"
        let title = connected.item.title
        connected.item.toolTip = latency.map {
            "\(title). Windows answers in \($0 < 1 ? "less than 1 ms" : "\($0) ms")."
        } ?? title
        connected.item.setAccessibilityLabel(connected.item.toolTip)
    }

    // Only the status is custom. AppKit handles all interactive menu rows.
    @discardableResult
    private func header(
        _ host: String, _ status: String, _ color: NSColor, title: String? = nil
    ) -> (item: NSMenuItem, status: NSTextField) {
        let name = NSTextField(labelWithString: host)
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
        let title = title ?? "\(host), \(status)"
        let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.view = header
        item.toolTip = title
        item.setAccessibilityLabel(title)
        menu.addItem(.separator())
        return (item, label)
    }

    @discardableResult
    private func add(_ title: String, _ symbol: String, _ command: Command) -> NSMenuItem {
        add(title, NSImage(systemSymbolName: symbol, accessibilityDescription: nil), command)
    }

    @discardableResult
    private func add(_ title: String, _ image: NSImage?, _ command: Command, to parent: NSMenu? = nil) -> NSMenuItem {
        let item = (parent ?? menu).addItem(withTitle: title, action: #selector(selectItem(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = command
        show(image, in: item)
        return item
    }

    private func show(_ image: NSImage?, in item: NSMenuItem) {
        item.image = image
        #if compiler(>=6.4)
        if #available(macOS 27, *) { item.preferredImageVisibility = .visible }
        #endif
    }

    @objc private func selectItem(_ item: NSMenuItem) {
        // A submenu belongs to the menu only until the next update.
        guard let owner = item.menu, [owner, owner.supermenu].contains(where: { $0 != nil && ($0 === menu || $0 === dockMenu) }),
              let command = item.representedObject as? Command else { return }
        onSelect?(command)
    }
}
