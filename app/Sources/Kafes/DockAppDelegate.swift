import AppKit

/// Runs this process as a Dock app: one Windows app's windows, with its own Dock icon,
/// menus and place in the app switcher. The windows come from the Kafes process that holds
/// the session, and input goes back to it.
@MainActor
final class DockAppDelegate: NSObject, NSApplicationDelegate {
    private var channel: DockChannel<DockCommand>?
    private var windows: WindowManager?
    private var keyMonitor: Any?
    /// Files that opened this launcher. They arrive before it finishes launching.
    private var files: [URL] = []
    private var launched = false
    /// Whether the Start menu of Kafes has this app, if it can.
    private var kept: Bool?

    func applicationDidFinishLaunching(_ notification: Notification) {
        launched = true
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Windows App"
        NSApp.mainMenu = AppDelegate.makeMainMenu(dockApp: name)
        // Only a proxy launched by the hub has a pending socket handshake. A user
        // opening this same bundle in Spotlight or the Dock is asking to run it.
        guard CommandLine.arguments.contains(DockAppBundle.proxyArgument) else {
            openKafes(quitAfterOpening: true)
            return
        }
        guard let path = try? DockAppBundle.socketPath(),
              let key = Bundle.main.bundleIdentifier,
              let channel = DockChannel<DockCommand>.connect(path: path)
        else {
            NSApp.terminate(nil)
            return
        }
        self.channel = channel
        channel.onMessage = { [weak self] command in self?.handle(command) }
        channel.onClose = { [weak self] in
            self?.channel = nil
            NSApp.terminate(nil)
        }
        channel.start()
        channel.send(.hello(key: key))
        if isLauncher, !files.isEmpty { openKafes(quitAfterOpening: false) }
    }

    /// Files dropped on this app's Dock icon, or opened with it from Finder.
    func application(_ application: NSApplication, open urls: [URL]) {
        files += urls.filter(\.isFileURL)
        if launched, isLauncher, !files.isEmpty { openKafes(quitAfterOpening: false) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Quitting closes the app's windows on Windows, so it can still ask to save, and
        // Kafes ends this process once the last one is gone. Hidden windows, as tray apps
        // keep, do not hold it open, and logging out or restarting is never held up.
        guard let channel, let windows, !Self.isSystemQuit() else { return .terminateNow }
        let open = windows.remoteWindows.filter {
            $0.info.ownerID == 0 && !$0.info.isTransient && ($0.isVisible || $0.isMiniaturized)
        }
        guard !open.isEmpty else { return .terminateNow }
        open.forEach { channel.send(.close($0.info.id)) }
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

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // A proxy can outlive its last window during the Dock icon grace period.
        if let windows, !hasVisibleWindows, windows.remoteWindows.allSatisfy({ $0.info.visible == nil && !$0.isMiniaturized }),
           isLauncher {
            openKafes(quitAfterOpening: false)
            return false
        }
        return true
    }

    private func handle(_ command: DockCommand) {
        switch command {
        case let .setup(name, geometry, textShortcuts, takesFiles):
            guard let channel else { return }
            windows = WindowManager(control: channel, geometry: geometry, appName: name, textShortcuts: textShortcuts)
            windows?.onHomeChanged = { [weak channel] in channel?.send(.home(id: $0, $1)) }
            if takesFiles { windows?.onDrop = { [weak channel] in channel?.send(.dropped($0, window: $1)) } }
            keyMonitor = windows?.monitorMenuKeys()
        case let .geometry(geometry):
            windows?.follow(geometry)
        case let .display(.windowIcon(_, _, width, height, rgba)):
            if let image = DockAppBundle.icon(width: width, height: height, rgba: rgba) {
                NSApp.applicationIconImage = image
            }
        case let .display(event):
            windows?.handle(event)
        case let .home(id, home):
            windows?.returnHome(id, home)
        case let .startMenu(kept):
            self.kept = kept
        case .activate:
            AppDelegate.activateKafes()
        case let .yieldActivation(bundleID):
            DockRouter.yieldOwnActivation(to: bundleID)
            channel?.send(.yielded(bundleID: bundleID))
        }
    }

    private var isLauncher: Bool {
        Bundle.main.object(forInfoDictionaryKey: DockAppBundle.launchableKey) as? Bool == true
            || Bundle.main.bundleIdentifier?.hasPrefix(DockAppBundle.launcherPrefix) == true
    }

    private func openKafes(quitAfterOpening: Bool) {
        let workspace = NSWorkspace.shared
        let finish: @Sendable (NSRunningApplication?, Error?) -> Void = { _, error in
            DispatchQueue.main.async {
                if let error { NSApp.presentError(error) }
                if quitAfterOpening { NSApp.terminate(nil) }
            }
        }
        guard let main = DockAppBundle.mainApplication(info: Bundle.main.infoDictionary ?? [:]) else {
            let alert = NSAlert()
            alert.messageText = "Open Kafes once to register it on this Mac."
            alert.runModal()
            if quitAfterOpening { NSApp.terminate(nil) }
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.addsToRecentItems = false
        // This app and Kafes share an executable. Don't reactivate this launcher.
        configuration.createsNewApplicationInstance = !main.running
        if isLauncher {
            let document = Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist")
            workspace.open([document] + files, withApplicationAt: main.url, configuration: configuration, completionHandler: finish)
            files = []
        } else {
            workspace.openApplication(at: main.url, configuration: configuration, completionHandler: finish)
        }
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        Self.dockMenu(target: self, opensNewWindows: isLauncher, kept: channel == nil ? nil : kept)
    }

    /// Only a launcher knows which program to start again.
    static func dockMenu(target: DockAppDelegate, opensNewWindows: Bool, kept: Bool?) -> NSMenu? {
        let menu = NSMenu()
        if opensNewWindows {
            menu.addItem(withTitle: "New Window", action: #selector(newWindow(_:)), keyEquivalent: "").target = target
        }
        if let kept {
            menu.addItem(withTitle: kept ? "Remove from Start Menu" : "Keep in Start Menu",
                         action: #selector(toggleKept(_:)), keyEquivalent: "").target = target
        }
        return menu.items.isEmpty ? nil : menu
    }

    @objc private func toggleKept(_ sender: Any?) {
        // Kafes answers with the new state.
        if let kept { channel?.send(.keepInStartMenu(!kept)) }
    }

    @objc private func newWindow(_ sender: Any?) {
        openKafes(quitAfterOpening: false)
    }
}

extension DockChannel: RemoteControl where Incoming == DockCommand {
    func send(_ input: RemoteInput) { send(.input(input)) }
}
