import AppKit
import CKafes

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let connectWindow = ConnectWindowController()
    private var session: RemoteSession?
    private var windows: WindowManager?
    private var clipboardTimer: Timer?
    private var host = ""

    func applicationDidFinishLaunching(_ notification: Notification) {
        let environment = ProcessInfo.processInfo.environment
        kafes_init_logging(environment["KAFES_LOG"] ?? "warn")
        NSApp.mainMenu = makeMainMenu()
        connectWindow.onConnect = { [weak self] settings in self?.connect(settings) }
        connectWindow.showWindow(nil)

        // Development aid: connect to the mock host, which takes any login without authentication.
        if let mockHost = environment["KAFES_MOCK_HOST"], !mockHost.isEmpty {
            connectWindow.fill(host: mockHost, username: "kafes", password: "kafes")
            connect(ConnectionSettings(
                host: mockHost,
                username: "kafes",
                password: "kafes",
                domain: "",
                program: "notepad.exe",
                commandAsControl: true,
                insecure: true
            ))
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if session == nil {
            connectWindow.showWindow(nil)
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        session?.close()
    }

    // MARK: Session

    private func connect(_ settings: ConnectionSettings) {
        endSession()
        guard let screen = NSScreen.screens.first else { return }
        let geometry = DesktopGeometry(screenFrame: screen.frame, scale: screen.backingScaleFactor)
        do {
            let session = try RemoteSession(
                settings: settings,
                geometry: geometry,
                workArea: geometry.desktopRect(for: screen.visibleFrame)
            ) { [weak self] event in self?.handle(event) }
            self.session = session
            windows = WindowManager(session: session, geometry: geometry)
            host = settings.host
            clipboardTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak session] _ in
                session?.pollClipboard()
            }
            connectWindow.show(status: "Connecting to \(settings.host)…", busy: true)
        } catch {
            connectWindow.show(status: error.localizedDescription)
        }
    }

    private func endSession() {
        clipboardTimer?.invalidate()
        clipboardTimer = nil
        windows?.closeAll()
        windows = nil
        session?.close()
        session = nil
    }

    private func handle(_ event: SessionEvent) {
        switch event {
        case .connected:
            connectWindow.show(status: "")
            connectWindow.close()
        case let .reconnecting(detail):
            NSLog("Kafes: connection to %@ interrupted, reconnecting (%@)", host, detail)
        case let .ended(detail):
            let reason = Self.readable(detail)
            sessionStopped(status: reason.isEmpty ? "Disconnected." : "Disconnected: \(reason)")
        case let .failed(detail):
            sessionStopped(status: "Could not stay connected to \(host): \(Self.readable(detail))")
        case let .launchResult(program, ok, detail):
            if !ok {
                let alert = NSAlert()
                alert.messageText = "Windows could not start “\(program)”."
                alert.informativeText = detail
                alert.runModal()
            }
        case .windowUpserted, .windowDeleted, .windowPixels, .activeWindow, .zOrder, .cursor:
            windows?.handle(event)
        }
    }

    /// Drops the category tag the session puts in front of a reason, such as
    /// "[Protocol independent error] ".
    static func readable(_ detail: String) -> String {
        guard detail.hasPrefix("["), let end = detail.firstIndex(of: "]") else { return detail }
        return detail[detail.index(after: end)...].trimmingCharacters(in: .whitespaces)
    }

    private func sessionStopped(status: String) {
        endSession()
        connectWindow.show(status: status)
        connectWindow.showWindow(nil)
    }

    // MARK: Menus

    private func makeMainMenu() -> NSMenu {
        func item(_ title: String, _ action: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            return item
        }
        func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            holder.submenu = menu
            return holder
        }

        let main = NSMenu()
        main.addItem(submenu("Kafes", [
            item("About Kafes", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            item("Run Program…", #selector(runProgram(_:))),
            item("Disconnect", #selector(disconnect(_:))),
            .separator(),
            item("Hide Kafes", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Close Window", #selector(closeWindowOrQuit(_:)), "q"),
            item("Quit Kafes", #selector(NSApplication.terminate(_:)), "q", [.command, .option]),
        ]))
        main.addItem(submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "Z"),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ]))
        let windowMenu = submenu("Window", [
            item("Minimize", #selector(minimize(_:)), "m"),
            .separator(),
            item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))),
        ])
        main.addItem(windowMenu)
        NSApp.windowsMenu = windowMenu.submenu
        return main
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(runProgram(_:)), #selector(disconnect(_:)):
            return session != nil
        case #selector(closeWindowOrQuit(_:)):
            // ⌘Q closes the Windows window in front, so the app can still ask to save.
            menuItem.title = windows?.keyWindow == nil ? "Quit Kafes" : "Close Window"
            return true
        case #selector(minimize(_:)):
            return NSApp.keyWindow != nil
        default:
            return true
        }
    }

    @objc private func closeWindowOrQuit(_ sender: Any?) {
        if let window = windows?.keyWindow {
            session?.closeWindow(window.info.id)
        } else {
            NSApp.terminate(sender)
        }
    }

    @objc private func minimize(_ sender: Any?) {
        if let window = windows?.keyWindow {
            session?.minimizeWindow(window.info.id)
        } else {
            NSApp.keyWindow?.performMiniaturize(sender)
        }
    }

    @objc private func disconnect(_ sender: Any?) {
        sessionStopped(status: "Disconnected.")
    }

    @objc private func runProgram(_ sender: Any?) {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = connectWindow.program
        let alert = NSAlert()
        alert.messageText = "Run a Windows program"
        alert.informativeText = #"A program name or path on the PC, such as calc.exe or C:\Program Files\App\app.exe."#
        alert.accessoryView = field
        alert.addButton(withTitle: "Run")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let program = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !program.isEmpty {
            session?.launch(program: program)
        }
    }
}
