import AppKit
import CKafes

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
    private let connectWindow = ConnectWindowController()
    private let startMenu = StartMenu()
    private var startMenuPreferences: [StartMenuShortcuts.Entry] = []
    private var session: RemoteSession?
    private var signIn: EntraSignIn?
    /// Keep the host-bound sign-in only for the lifetime of this connection and mode switches.
    private var activeAuthorization: EntraRequest?
    private var pendingAuthorization: EntraRequest?
    private var switchingWindow: WorkspaceWindow?
    private var returnToSingleWindow = false
    private var state = ConnectionState.disconnected {
        didSet { startMenu.invalidate() }
    }
    /// Kafes' own windows: those whose Windows app is unknown, or all of them when Dock
    /// apps are off.
    private(set) var windows: WindowManager?
    /// Sends each Windows app's windows to a Dock app of its own.
    private var router: DockRouter?
    /// Made when the first Dock app starts.
    private var hub: DockHub?
    private var launchers: ProgramLaunchers?
    private var clipboardTimer: Timer?
    private var host = ""
    /// The settings of the last connection, to connect again with.
    private var settings: ConnectionSettings?
    private let trustStore = ServerTrustStore()
    /// Replay pending requests once if Windows signs out before showing a window.
    private var retryLaunchers: [ProgramLaunchers.Target]?
    /// Connecting once more after such a sign-out; any other connection or disconnection
    /// cancels it.
    private var pendingRetry: DispatchWorkItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let environment = ProcessInfo.processInfo.environment
        kafes_init_logging(environment["KAFES_LOG"] ?? "warn")
        ProgramLaunchers().refreshDockPins()
        NSApp.mainMenu = makeMainMenu()
        startMenu.install(delegate: self)
        startMenu.onSelect = { [weak self] command in self?.perform(command) }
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

    func application(_ application: NSApplication, open urls: [URL]) {
        // The account stays fixed during the delay before an automatic retry.
        let connecting = state != .disconnected
        let batch = ProgramLaunchers.batch(
            for: urls, session: connecting ? settings : nil, pending: connectWindow.pendingLauncher
        )
        if connecting, settings?.fullDesktop == true, !batch.matching.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Program launchers require Windows Apps."
            alert.informativeText = "Choose Switch to Windows Apps in the Kafes menu bar, then open the launcher again."
            alert.runModal()
        } else if state == .connected {
            launch(batch.matching)
        } else if !batch.matching.isEmpty {
            connectWindow.prepareLaunchers(batch.matching, connecting: connecting)
        }
        if !batch.other.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Some programs require another Windows session."
            let programs = batch.other.map { "\($0.program) as \($0.username) on \($0.host)" }
            alert.informativeText = "Open these separately after disconnecting.\n" + programs.joined(separator: "\n")
            alert.runModal()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        signIn?.cancel()
        session?.close()
        hub?.removeSocketFile()
    }

    // A closed job can finish after disconnect. Never retain a session for its alert.
    @MainActor private static var showingPrintFailure = false

    @MainActor static func reportPrintFailure() {
        guard !showingPrintFailure else { return }
        showingPrintFailure = true
        defer { showingPrintFailure = false }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Couldn’t send a Windows print job to the Mac printer."
        alert.informativeText = "Check your default printer in System Settings → Printers & Scanners. Windows needs the Microsoft Print to PDF driver for Mac Printer."
        alert.runModal()
    }

    // MARK: Session

    func connect(_ settings: ConnectionSettings, afterSignOut: Bool = false, switchingIn window: WorkspaceWindow? = nil) {
        endSession(keeping: window)
        if let window {
            window.title = settings.fullDesktop ? "Windows Desktop — \(settings.host)" : "Kafes"
            window.showProgress(settings.fullDesktop ? "Switching to Windows Desktop…" : "Switching to Windows Apps…")
            window.makeKeyAndOrderFront(nil)
        }
        retryLaunchers = afterSignOut || settings.insecure || settings.fullDesktop ? nil : []
        var settings = settings
        // The mock host makes a new certificate each time it starts.
        if !settings.insecure, settings.entraSetup == nil {
            settings.serverTrust = trustStore.trust(host: settings.host)
        }
        self.settings = settings
        if let previous = activeAuthorization ?? pendingAuthorization, previous.isCurrent {
            // Rust checks the PC, tunnel and account again when opening the new connection.
            return startSession(settings, authorization: previous)
        }
        activeAuthorization = nil
        pendingAuthorization = nil
        if let tunnel = settings.tunnel, tunnel.entraSetup != nil {
            guard !settings.insecure, let window = connectWindow.window else {
                return sessionStopped(status: "Microsoft Entra sign-in requires Tailcat.")
            }
            if switchingWindow != nil { connectWindow.showWindow(nil) }
            let attempt = EntraSignIn(
                window: window, confirmReplacement: connectWindow.confirmReplacement,
                onBrowserReady: { [weak self] in self?.safariOpened() })
            signIn = attempt
            host = settings.host
            state = .connecting
            let savedProfile = settings.rememberEntra ? connectWindow.savedProfile(for: settings) : nil
            connectWindow.show(status: savedProfile == nil ? EntraSignIn.status : "Signing in with Microsoft Entra…", busy: true)
            attempt.start(
                host: settings.host, username: settings.username, tunnel: tunnel,
                remember: settings.rememberEntra, savedProfile: savedProfile
            ) { [weak self] result in
                guard let self else { return }
                self.signIn = nil
                do {
                    try self.verifySignIn(result.get(), settings: settings, window: window)
                } catch {
                    self.sessionStopped(status: error.localizedDescription)
                }
            }
        } else {
            startSession(settings)
        }
    }

    private func verifySignIn(_ authorization: EntraRequest, settings: ConnectionSettings, window: NSWindow) throws {
        var verified = settings
        verified.tunnel?.entraSetup = authorization.setup
        verified.tunnel?.previousDevice = nil
        let check = try connectWindow.verifyProfile(authorization.profileID, for: verified, broker: authorization.broker)
        guard let setup = check.verificationSetup, var tunnel = verified.tunnel else {
            verified.entraProfiles = try check.finish()
            self.settings = verified
            return startSession(verified, authorization: authorization)
        }
        // Authenticate the legacy profile without replacing the authorization
        // or saving credentials under the old client.
        tunnel.entraSetup = setup
        let proof = EntraSignIn(
            window: window, confirmReplacement: connectWindow.confirmReplacement,
            onBrowserReady: { [weak self] in self?.safariOpened() })
        signIn = proof
        connectWindow.show(status: "Verifying the previous Microsoft sign-in…", busy: true)
        proof.start(
            host: settings.host, username: settings.username, tunnel: tunnel, remember: false, savedProfile: nil
        ) { [weak self] result in
            guard let self else { return }
            self.signIn = nil
            do {
                verified.entraProfiles = try check.finish(previousSubject: result.get().profileID)
                self.settings = verified
                self.startSession(verified, authorization: authorization)
            } catch {
                self.sessionStopped(status: error.localizedDescription)
            }
        }
    }

    private func safariOpened() {
        connectWindow.show(status: EntraSignIn.browserStatus, busy: true)
        guard EntraSignIn.usesNativeCallback() else { return }
        connectWindow.showSafariPaste { [weak self] text in
            guard let signIn = self?.signIn else { return }
            try signIn.pasteSafariURL(text)
        }
    }

    private func startSession(_ settings: ConnectionSettings, authorization: EntraRequest? = nil) {
        guard let screen = NSScreen.screens.first else {
            return sessionStopped(status: "No display is available.")
        }
        let geometry = DesktopGeometry(screenFrame: screen.frame, scale: screen.backingScaleFactor)
        let windowedArea = geometry.desktopRect(for: screen.visibleFrame)
        do {
            let session = try RemoteSession(
                settings: settings,
                geometry: geometry,
                workArea: windowedArea,
                authorization: authorization
            ) { [weak self] event in self?.handle(event) }
            self.session = session
            if activeAuthorization == nil { pendingAuthorization = authorization }
            let windows = WindowManager(control: session, geometry: geometry)
            self.windows = windows
            host = settings.host
            startMenuPreferences = StartMenuShortcuts.load(for: settings)
            state = .connecting
            if !settings.fullDesktop, UserDefaults.standard.object(forKey: "dockIconPerApp") as? Bool ?? true {
                if !settings.insecure {
                    launchers = ProgramLaunchers()
                }
                router = DockRouter(
                    local: windows,
                    requestApplicationID: { [weak session] id in session?.requestApplicationID(id) },
                    makeApp: { [weak self, weak session] appID, name in
                        guard let self, let session else { return nil }
                        return self.startDockApp(appID: appID, name: name, geometry: geometry, session: session)
                    }
                )
            }
            windows.onGroupingChanged = { [weak router] grouped in router?.setGrouped(grouped) }
            if !settings.fullDesktop {
                windows.onWorkAreaChanged = { [weak session] area in session?.setWorkArea(area ?? windowedArea) }
            }
            if settings.clipboard != .off, !settings.insecure {
                clipboardTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak session] _ in
                    session?.pollClipboard()
                }
            }
            connectWindow.show(status: "Connecting to \(settings.host)…", busy: true)
        } catch {
            sessionStopped(status: error.localizedDescription)
        }
    }

    private func startDockApp(appID: String, name: String, geometry: DesktopGeometry, session: RemoteSession) -> DockAppLink? {
        if hub == nil {
            hub = DockHub()
        }
        guard let hub else { return nil }
        do {
            // Two distinct application IDs must never share one running proxy.
            let launcher = launchers?.bundle(for: appID).flatMap {
                router?.appBundleIDs.contains($0.bundleID) == true ? nil : $0
            }
            let app = try hub.start(
                host: host, appID: appID, name: name, geometry: geometry, control: session, bundle: launcher
            )
            app.onFailure = { [weak self, bundleID = app.bundleID] in
                self?.router?.dockAppFailed(bundleID: bundleID)
            }
            app.onYielded = { [weak self] bundleID in
                self?.router?.yielded(to: bundleID)
            }
            return app
        } catch {
            NSLog("Kafes: could not prepare a Dock app for %@: %@", appID, error.localizedDescription)
            return nil
        }
    }

    /// Only a mode switch or its one automatic retry keeps the workspace and sign-in.
    private func endSession(keeping window: WorkspaceWindow? = nil) {
        state = .disconnected
        signIn?.cancel()
        signIn = nil
        if window == nil {
            activeAuthorization = nil
            pendingAuthorization = nil
        }
        if switchingWindow !== window { switchingWindow?.disconnect() }
        switchingWindow = window
        window?.onClose = { [weak self] in self?.disconnect(nil) }
        retryLaunchers = nil
        pendingRetry?.cancel()
        pendingRetry = nil
        clipboardTimer?.invalidate()
        clipboardTimer = nil
        router?.closeAll()
        router = nil
        launchers = nil
        windows?.closeAll()
        windows = nil
        session?.close()
        session = nil
    }

    private func handle(_ event: SessionEvent) {
        switch event {
        case .connected:
            let firstConnection = state == .connecting
            state = .connected
            if !firstConnection { windows?.updateWorkArea() }
            guard let settings else { return }
            if firstConnection, activeAuthorization == nil {
                do {
                    try connectWindow.rememberEnrollment(for: settings)
                } catch {
                    return sessionStopped(status: error.localizedDescription)
                }
                self.settings?.tunnel?.pendingPairing = nil
                let saved = pendingAuthorization?.remember()
                activeAuthorization = pendingAuthorization
                pendingAuthorization = nil
                if saved == false {
                    let alert = NSAlert()
                    alert.messageText = "Couldn’t update the saved Microsoft sign-in"
                    alert.informativeText = "Windows is connected. Unlock Keychain before you sign in again."
                    alert.runModal()
                    guard state == .connected else { return }
                }
            }
            let switching = switchingWindow
            switchingWindow = nil
            let signingIn = firstConnection && (connectWindow.window?.isKeyWindow == true || switching != nil)
            connectWindow.show(status: "")
            connectWindow.close()
            if settings.fullDesktop {
                if firstConnection, let windows {
                    let workspace = switching ?? windows.takeWorkspace()
                    workspace.title = "Windows Desktop — \(host)"
                    windows.showDesktop(in: workspace) { [weak self] in self?.disconnect(nil) }
                }
                return
            }
            if let switching {
                if returnToSingleWindow { windows?.group(in: switching) }
                else { switching.disconnect() }
            }
            let requests = connectWindow.takeLaunchers(for: settings)
            if !requests.isEmpty {
                launch(requests)
            } else if firstConnection && settings.insecure {
                // The development mock always opens a sample window.
                launch("notepad.exe")
            } else if signingIn {
                startMenu.open()
            }
        case let .reconnecting(detail):
            state = .reconnecting
            windows?.sessionReconnecting()
            NSLog("Kafes: connection to %@ interrupted, reconnecting (%@)", host, detail)
        case let .ended(detail):
            let reason = Self.readable(detail)
            sessionStopped(status: reason.isEmpty ? "Disconnected." : "Disconnected: \(reason)")
        case .signedOut:
            signedOut()
        case let .failed(detail):
            sessionStopped(status: "Could not stay connected to \(host): \(Self.readable(detail))")
        case let .serverTrusted(trust):
            if let settings, !settings.insecure {
                trustStore.remember(trust, host: settings.host)
            }
        case let .certificateRefused(sha256):
            certificateRefused(sha256)
        case let .launchResult(program, ok, detail):
            if let settings {
                do {
                    try launchers?.completed(program, ok: ok, settings: settings)
                } catch {
                    NSLog("Kafes: could not save a launcher: %@", error.localizedDescription)
                }
            }
            if !ok {
                let alert = NSAlert()
                alert.messageText = "Windows could not start “\(program)”."
                alert.informativeText = detail
                alert.runModal()
            }
        case .windowUpserted, .windowDeleted, .windowPixels, .windowScroll, .activeWindow, .zOrder, .cursor,
             .applicationID, .windowIcon, .moveSize, .textInputArea:
            if case let .windowUpserted(info) = event, info.visible != nil {
                retryLaunchers = nil
            }
            if let router {
                router.handle(event)
            } else {
                windows?.handle(event)
            }
        }
    }

    /// Drops the category tag the session puts in front of a reason, such as
    /// "[Protocol independent error] ".
    static func readable(_ detail: String) -> String {
        guard detail.hasPrefix("["), let end = detail.firstIndex(of: "]") else { return detail }
        return detail[detail.index(after: end)...].trimmingCharacters(in: .whitespaces)
    }

    /// Asks whether to trust a PC's new certificate, and connects again if so.
    private func certificateRefused(_ sha256: String) {
        sessionStopped(status: "Not connected: \(host) presented a certificate Kafes does not trust.")
        guard let settings else { return }
        let before: String
        if case let .fingerprint(previous) = settings.serverTrust {
            before = "Trusted until now:\n\(ServerTrust.readable(previous))"
        } else {
            before = "Trusted until now: certificates from an authority your Mac trusts."
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "The certificate of “\(settings.host)” has changed."
        alert.informativeText = """
        Kafes stopped before sending your password. Windows presents a new certificate after it is \
        reinstalled or renews its Remote Desktop certificate, but a new certificate can also mean \
        that someone is intercepting the connection.

        \(before)

        Presented now:
        \(ServerTrust.readable(sha256))
        """
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Trust New Certificate")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        if !settings.insecure {
            trustStore.remember(.fingerprint(sha256), host: settings.host)
        }
        connect(settings)
    }

    /// Windows signs a RemoteApp session out about 20 seconds after its last program closes:
    /// the normal end of a session, so Kafes ends it quietly. A connection made while that
    /// sign-out was still under way ends before any window shows; Kafes connects once more.
    private func signedOut() {
        // A plain session can end without the user ever choosing an app.
        guard let settings, let batch = retryLaunchers,
              state == .connecting || !batch.isEmpty || connectWindow.pendingLauncher != nil else {
            endSession()
            connectWindow.show(status: "")
            return
        }
        // The sign-out can arrive before or just after the apps window is reattached.
        var window = switchingWindow
        if let windows, windows.windowMode == .single {
            window = windows.takeWorkspace()
            returnToSingleWindow = true
        }
        endSession(keeping: window)
        window?.showProgress("Reconnecting to Windows Apps…")
        let retry = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.connectWindow.restoreLaunchers(batch)
            self.connect(settings, afterSignOut: true, switchingIn: self.switchingWindow)
        }
        pendingRetry = retry
        state = .reconnecting
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: retry)
    }

    private func sessionStopped(status: String) {
        endSession()
        connectWindow.show(status: status)
        connectWindow.showWindow(nil)
    }

    // MARK: Menus

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === NSApp.windowsMenu {
            updateWindowMenu(menu)
            return
        }
        let programs = canLaunch ? settings.map { ProgramLaunchers.savedPrograms(for: $0) } : nil
        startMenu.update(state, host: host, programs: programs ?? [:], preferences: startMenuPreferences,
                         windowMode: windows?.windowMode ?? .separate)
    }

    /// Embedded windows have no individual Dock tiles. Keep covered and
    /// minimized apps reachable from the same Window menu as native windows.
    private func updateWindowMenu(_ menu: NSMenu) {
        let action = #selector(selectWindow(_:))
        for item in menu.items where item.action == action { menu.removeItem(item) }
        guard let windows, windows.workspace != nil else { return }
        // AppKit manages the trailing list of native windows and its separator.
        var index = menu.items.firstIndex(where: \.isSeparatorItem) ?? menu.numberOfItems
        for window in windows.remoteWindows.sorted(by: { $0.title < $1.title }) {
            let info = window.info
            let minimized = info.showState == RemoteWindowInfo.showMinimized
            guard !info.isTransient, info.visible != nil || minimized else { continue }
            let title = info.title.isEmpty ? windows.appName : info.title
            let item = menu.insertItem(withTitle: title, action: action, keyEquivalent: "", at: index)
            index += 1
            item.target = self
            item.representedObject = info.id
            if minimized {
                item.image = NSImage(systemSymbolName: "minus.diamond", accessibilityDescription: "Minimized")
            } else if window === windows.keyWindow {
                item.state = .on
            }
        }
    }

    @objc private func selectWindow(_ sender: NSMenuItem) {
        guard let windows, let workspace = windows.workspace, let id = sender.representedObject as? UInt32,
              let window = windows.remoteWindows.first(where: { $0.info.id == id }) else { return }
        workspace.makeKeyAndOrderFront(nil)
        windows.focus(window)
    }

    private var canLaunch: Bool { state == .connected && settings?.fullDesktop == false }

    func perform(_ command: StartMenu.Command) {
        switch command {
        case .connect:
            guard state == .disconnected else { return }
            activateKafes()
            connectWindow.showWindow(nil)
        case let .launch(program, arguments):
            guard canLaunch else { return }
            launch(program, arguments: arguments)
        case .runProgram:
            runProgram(nil)
        case .toggleDesktop:
            guard state == .connected, var settings, let windows, windows.windowMode != .transitioning else { return }
            activateKafes()
            if !settings.fullDesktop { returnToSingleWindow = windows.windowMode == .single }
            settings.fullDesktop.toggle()
            connect(settings, switchingIn: windows.takeWorkspace())
        case .toggleWindowMode:
            guard let windows, canLaunch || (state == .reconnecting && windows.windowMode == .single)
            else { return }
            activateKafes()
            windows.toggleWindowMode()
        case .customize:
            guard canLaunch, let session, let settings else { return }
            activateKafes()
            let shortcuts = StartMenuShortcuts(
                saved: ProgramLaunchers.savedPrograms(for: settings), preferences: startMenuPreferences
            )
            let account = Keychain.account(host: host, username: settings.username, domain: settings.domain)
            guard let updated = StartMenuEditor.edit(shortcuts, account: account) else { return }
            updated.save(for: settings)
            if self.session === session { startMenuPreferences = updated.preferences }
        case .disconnect:
            activateKafes()
            disconnect(nil)
        case .quit:
            NSApp.terminate(nil)
        }
    }

    private func activateKafes() {
        if #available(macOS 14, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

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
        windowMenu.submenu?.delegate = self
        return main
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(runProgram(_:)):
            return canLaunch
        case #selector(disconnect(_:)):
            return state != .disconnected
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
        if let window = NSApp.keyWindow as? RemoteWindow {
            session?.minimizeWindow(window.info.id)
        } else {
            NSApp.keyWindow?.performMiniaturize(sender)
        }
    }

    @objc private func disconnect(_ sender: Any?) {
        sessionStopped(status: "Disconnected.")
    }

    @objc private func runProgram(_ sender: Any?) {
        guard canLaunch, let session else { return }
        activateKafes()
        guard let program = RunProgramDialog.prompt(host: host),
              state == .connected, self.session === session else { return }
        launch(program)
    }

    private func launch(_ program: String, arguments: String = "") {
        guard let settings else { return }
        launch([.init(
            host: settings.host, username: settings.username, domain: settings.domain,
            program: program, arguments: arguments
        )])
    }

    private func launch(_ targets: [ProgramLaunchers.Target]) {
        guard let session else { return }
        // The transport can close before AppKit receives the sign-out event.
        // Retain the whole batch even if the core can no longer queue it.
        retryLaunchers?.append(contentsOf: targets)
        var failed = false
        for target in targets {
            if session.launch(program: target.program, arguments: target.arguments) {
                launchers?.requested(target.program, arguments: target.arguments)
            } else {
                failed = true
            }
        }
        if failed {
            let alert = NSAlert()
            alert.messageText = "Could not send the program request."
            alert.informativeText = "Check that the session is connected and try again."
            alert.runModal()
        }
    }
}
