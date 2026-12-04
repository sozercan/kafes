import CKafes
import AppKit

/// Runs this process as a Dock app: one Windows app's windows, with its own Dock icon,
/// menus and place in the app switcher. The windows come from the Kafes process that holds
/// the session, and input goes back to it.
final class DockAppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, RemoteControl {
    private var channel: DockChannel<DockCommand>?
    private var windows: WindowManager?
    /// Set once Kafes is gone; then quitting is no longer a request to close windows.
    private var disconnected = false
    private var name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Windows App"

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMainMenu()
        guard let path = try? DockAppBundle.socketPath(),
              let key = Bundle.main.bundleIdentifier,
              let channel = DockChannel<DockCommand>.connect(path: path)
        else {
            // Kafes is not running, as when a pinned Dock icon is clicked: open it instead.
            openKafes()
            disconnected = true
            NSApp.terminate(nil)
            return
        }
        self.channel = channel
        channel.onMessage = { [weak self] command, payload in self?.handle(command, payload: payload) }
        channel.onClose = { [weak self] in
            self?.disconnected = true
            NSApp.terminate(nil)
        }
        channel.start()
        channel.send(DockRequest.hello(key: key))
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Quitting closes the app's windows on Windows, so it can still ask to save, and
        // Kafes ends this process once the last one is gone. Hidden windows, as tray apps
        // keep, do not hold it open, and logging out or restarting is never held up.
        let open = (windows?.remoteWindows ?? []).filter {
            $0.info.ownerID == 0 && !$0.info.isTransient && ($0.isVisible || $0.isMiniaturized)
        }
        guard !disconnected, !open.isEmpty, !Self.isSystemQuit() else { return .terminateNow }
        open.forEach { closeWindow($0.info.id) }
        return .terminateCancel
    }

    /// Whether macOS is quitting apps to log out, restart or shut down.
    private static func isSystemQuit() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventClass == kCoreEventClass, event.eventID == kAEQuitApplication,
              let reason = event.attributeDescriptor(forKeyword: kAEQuitReason)?.enumCodeValue
        else {
            return false
        }
        return [kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAERestart, kAEShowShutdownDialog, kAEShutDown]
            .contains(reason)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    private func handle(_ command: DockCommand, payload: Data) {
        switch command {
        case let .setup(name, screenFrame, scale):
            self.name = name
            windows = WindowManager(
                control: self,
                geometry: DesktopGeometry(screenFrame: screenFrame, scale: scale),
                appName: name
            )
        case let .icon(width, height):
            if let image = WindowManager.image(width: width, height: height, rgba: payload, scale: 1) {
                NSApp.applicationIconImage = image
            }
        case .activate:
            if #available(macOS 14.0, *) {
                NSApp.activate()
            } else {
                NSApp.activate(ignoringOtherApps: true)
            }
        case let .yieldActivation(bundleID):
            DockRouter.yieldOwnActivation(to: bundleID)
            send(.yielded(bundleID: bundleID))
        default:
            if let event = SessionEvent(command, payload: payload) {
                windows?.handle(event)
            }
        }
    }

    private func openKafes() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "dev.kafes.Kafes") else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: RemoteControl

    private func send(_ request: DockRequest) {
        channel?.send(request)
    }

    func mouseMove(x: UInt16, y: UInt16) {
        send(.mouseMove(x: x, y: y))
    }

    func mouseButton(x: UInt16, y: UInt16, button: UInt8, pressed: Bool) {
        send(.mouseButton(x: x, y: y, button: button, pressed: pressed))
    }

    func mouseWheel(vertical: Bool, units: Int16) {
        send(.mouseWheel(vertical: vertical, units: units))
    }

    func key(macKeyCode: UInt16, pressed: Bool) {
        send(.key(code: macKeyCode, pressed: pressed))
    }

    func text(_ text: String) {
        send(.text(text))
    }

    func releaseAll() {
        send(.releaseAll)
    }

    func activateWindow(_ id: UInt32, active: Bool) {
        send(.activateWindow(id: id, active: active))
    }

    func minimizeWindow(_ id: UInt32) {
        send(.minimize(id))
    }

    func restoreWindow(_ id: UInt32) {
        send(.restore(id))
    }

    func closeWindow(_ id: UInt32) {
        send(.close(id))
    }

    func moveWindow(_ id: UInt32, frame: KafesRect) {
        send(.move(id: id, frame: frame))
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
        main.addItem(submenu(name, [
            item("Hide \(name)", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit \(name)", #selector(NSApplication.terminate(_:)), "q"),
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
        if menuItem.action == #selector(minimize(_:)) {
            return windows?.keyWindow != nil
        }
        return true
    }

    @objc private func minimize(_ sender: Any?) {
        if let window = windows?.keyWindow {
            minimizeWindow(window.info.id)
        }
    }
}
