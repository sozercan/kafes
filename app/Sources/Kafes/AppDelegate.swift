import AppKit
import Carbon.HIToolbox
import CKafes

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
    private let connectWindow = ConnectWindowController()
    let startMenu = StartMenu()
    private var latencyTimer: Timer?
    @MainActor private final class Connection {
        let session: RemoteSession
        let windows: WindowManager
        let router: DockRouter?
        var settings: ConnectionSettings
        var preferences: [StartMenuShortcuts.Entry]
        var launchers: ProgramLaunchers?
        let installed: InstalledApps
        let powerShell: PowerShell
        /// The window that has the focus in Windows.
        private(set) var activeWindow: UInt32?
        /// Whether files dropped on a window are on their way.
        var isPasting = false
        var askedForSessions = false
        private(set) var latency = LatencyMeter()
        /// Keeps the Mac awake while it exists.
        private var activity: NSObjectProtocol?
        private var running = RunningApps()
        let tray: TrayIcons?
        let notifications: WindowsNotifications?
        private var desktop: DesktopRequest
        private var workArea: KafesRect?

        init(_ session: RemoteSession, settings: ConnectionSettings, geometry: DesktopGeometry, workArea: KafesRect,
             makeApp: @escaping (String, String) -> DockAppLink?, openApp: @escaping (_ appID: String) -> Void) {
            self.session = session
            self.settings = settings
            self.workArea = workArea
            desktop = DesktopRequest(geometry)
            preferences = StartMenuShortcuts.load(for: settings.persistentPC)
            installed = InstalledApps(for: settings)
            powerShell = PowerShell { [weak session] in session?.launch(.executable($0, arguments: $1)) ?? false }
            windows = WindowManager(
                control: session, geometry: geometry,
                textShortcuts: settings.commandAsControl && Preference.macTextShortcuts.isOn(),
                initialKeyboardSource: session.keyboardSource
            )
            // Only one object can take the clicks.
            let mac = Notifications.system()
            tray = settings.mode == .desktop || !Preference.trayIcons.isOn() ? nil : TrayIcons(
                notifications: mac,
                desktopPoint: { [unowned windows] in windows.geometry.desktopPoint(for: $0) },
                send: { [weak windows] in windows?.send($0) }, notify: { [weak session] in session?.notify($0, $1) }
            )
            notifications = settings.mode == .desktop || !settings.notifications ? nil : WindowsNotifications(
                folder: settings.openedFiles, powerShell: powerShell, notifications: mac,
                onOpen: openApp, onFailure: { AppDelegate.reportNotificationFailure($0) }
            )
            if settings.mode == .desktop {
                windows.onDesktopResize = { [weak session] in session?.resizeDesktop($0) ?? false }
                router = nil
            } else if Preference.dockIconPerApp.isOn() {
                if !settings.insecure { launchers = ProgramLaunchers() }
                router = DockRouter(local: windows, requestApplicationID: session.requestApplicationID, makeApp: makeApp)
            } else {
                router = nil
            }
            router?.mayFlash = { [weak powerShell] in powerShell?.isConsole(appID: $0) ?? false }
            installed.onChange = { [weak self] in self?.updateDockMenus() }
        }

        var shortcuts: StartMenuShortcuts {
            StartMenuShortcuts(saved: ProgramLaunchers.savedPrograms(for: settings.persistentPC), preferences: preferences)
        }

        func save(_ shortcuts: StartMenuShortcuts) {
            shortcuts.save(for: settings)
            preferences = shortcuts.preferences
            updateDockMenus()
        }

        /// What the Start menu calls a running app, if it can start it. Windows supplies the ID or
        /// path, which goes nowhere unless the user keeps the app, and then only to this PC.
        private func choice(appID: String, name: String) -> StartMenuShortcuts.Choice? {
            if let bundle = launchers?.bundle(for: appID), let target = ProgramLaunchers.target(for: bundle.document) {
                return .init(program: target.program, name: StartMenuShortcuts.Entry(program: target.program).name)
            }
            return installed.snapshot.choice(appID: appID, name: name)
        }

        /// Where a click on a notification of an app leads.
        func window(ofAppID appID: String) -> RemoteWindowInfo? { running.window(ofAppID: appID) }

        /// Starting any other app would only fail: some senders of notifications are no programs.
        func canStart(appID: String) -> Bool {
            InstalledApp.isPackaged(appID) || installed.apps.contains { $0.id.lowercased() == appID.lowercased() }
        }

        var openApps: [StartMenuShortcuts.Choice] {
            running.apps.compactMap { choice(appID: $0.appID, name: $0.name) }
        }

        func keep(_ keep: Bool, appID: String, name: String) {
            guard let choice = choice(appID: appID, name: name) else { return }
            var shortcuts = shortcuts
            if keep {
                shortcuts.add(choice.program, title: choice.name)
            } else {
                [choice.program, InstalledApp.program(forAppID: appID)].forEach { shortcuts.remove($0) }
            }
            save(shortcuts)
        }

        /// `shortcuts` reads every launcher from disk, so get them once for all apps.
        func updateDockMenu(of link: DockAppLink, appID: String, name: String, shortcuts: StartMenuShortcuts) {
            // An app with a launcher can also be in the menu by its ID.
            link.send(.startMenu(kept: choice(appID: appID, name: name).map {
                shortcuts.shows($0.program) || shortcuts.shows(InstalledApp.program(forAppID: appID))
            }))
        }

        func updateDockMenus() {
            guard let apps = router?.openApps, !apps.isEmpty else { return }
            let shortcuts = shortcuts
            apps.forEach { updateDockMenu(of: $0.link, appID: $0.appID, name: $0.name, shortcuts: shortcuts) }
        }

        /// The Mac sees no input while someone watches a video in Windows, and would go to sleep.
        func requireDisplay(_ required: Bool) {
            if let activity { ProcessInfo.processInfo.endActivity(activity) }
            activity = required ? ProcessInfo.processInfo.beginActivity(
                options: .idleDisplaySleepDisabled, reason: "A Windows app is playing a video or in a call"
            ) : nil
        }

        func measureLatency() {
            guard let window = running.answeredWindow else { return latency = LatencyMeter() }
            if latency.ask(about: window) { session.requestApplicationID(window) }
        }

        func deliver(_ event: WindowEvent) {
            latency.handle(event)
            switch event {
            case let .activeWindow(id): activeWindow = id
            case .interrupted(true): activeWindow = nil
            case let .desktopReset(width, height) where settings.mode == .apps:
                desktop.size = KafesRect(x: 0, y: 0, width: width, height: height)
                followDesktop()
            default: break
            }
            if let router { router.handle(event) } else { windows.handle(event) }
            tray?.handle(event)
            if settings.mode == .apps { running.handle(event, requestApplicationID: session.requestApplicationID) }
        }

        /// Asks for a desktop that fits the displays. The windows keep to the one they have
        /// until Windows reports the new one.
        func displaysChanged() {
            // A new connection starts with the first work area again, so tell Windows in any case.
            workArea = nil
            guard let geometry = AppDelegate.displayGeometry(scale: windows.geometry.scale) else { return }
            if desktop.want(geometry) { _ = session.resizeDesktop(geometry) }
            followDesktop()
        }

        func reconnecting(_ reason: SessionEvent.Reconnect) {
            if settings.mode == .desktop { return windows.sessionReconnecting(reason) }
            if reason == .resize { desktop.reconnectingToResize() }
            deliver(.interrupted(true))
        }

        private func followDesktop() {
            // Windows cannot be told where its windows go while the connection is down.
            guard !windows.interrupted, let main = NSScreen.screens.first,
                  let geometry = desktop.granted(main: main.frame) else { return }
            if geometry != windows.geometry {
                if let router { router.follow(geometry) } else { windows.follow(geometry) }
            }
            guard let area = AppDelegate.workArea(in: geometry), area != workArea else { return }
            workArea = area
            session.setWorkArea(area)
        }
    }

    /// The main display comes first. Windows Apps can use the others as well.
    private static func displayGeometry(scale: CGFloat? = nil) -> DesktopGeometry? {
        let screens = Preference.useAllDisplays.isOn() ? NSScreen.screens : Array(NSScreen.screens.prefix(1))
        return .covering(screens.map { ($0.frame, $0.backingScaleFactor) }, scale: scale)
    }

    /// Windows maximizes to the main display, without its menu bar and Dock.
    private static func workArea(in geometry: DesktopGeometry) -> KafesRect? {
        NSScreen.screens.first.map { geometry.desktopRect(for: $0.visibleFrame) }
    }

    /// The account stays fixed through sign-in and the delay before a sign-out retry.
    private enum Phase {
        case disconnected
        case signingIn(ConnectionSettings, EntraSignIn)
        case retrying(ConnectionSettings, DispatchWorkItem)
        case connecting(Connection), connected(Connection), reconnecting(Connection)
    }
    /// Other sessions the user did not want to sign out of, by PC and account. Kafes asks once for each.
    private var keptSessions: [String: Set<UInt32>] = [:]
    private var phase = Phase.disconnected {
        didSet { startMenu.invalidate() }
    }
    private var isConnecting: Bool {
        if case .connecting = phase { return true }
        return false
    }
    private var connection: Connection? {
        switch phase {
        case let .connecting(live), let .connected(live), let .reconnecting(live): return live
        case .disconnected, .signingIn, .retrying: return nil
        }
    }
    private var settings: ConnectionSettings? {
        switch phase {
        case let .signingIn(settings, _), let .retrying(settings, _): return settings
        default: return connection?.settings
        }
    }
    private var apps: Connection? {
        guard case let .connected(live) = phase, live.settings.mode == .apps else { return nil }
        return live
    }
    var windows: WindowManager? { connection?.windows }
    /// Keep the host-bound sign-in only for the lifetime of this connection and mode switches.
    private enum Authorization {
        case pending(EntraRequest), active(EntraRequest)

        var request: EntraRequest {
            switch self { case let .pending(request), let .active(request): return request }
        }
    }
    private var authorization: Authorization?
    private var switchingWindow: WorkspaceWindow?
    /// Made when the first Dock app starts.
    private var hub: DockHub?
    private let trustStore = ServerTrustStore()
    /// Replay pending requests once if Windows signs out before showing a window.
    private var retryLaunchers: [ProgramLaunchers.Target]?
    /// Whether Windows showed a window since the last `connect`.
    private var sawWindow = false
    private var displayUpdate: DispatchWorkItem?
    private let files = OpenedFiles()
    private var network: NetworkMonitor?
    private lazy var settingsWindow = SettingsView.makeWindow()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let environment = ProcessInfo.processInfo.environment
        kafes_init_logging(environment["KAFES_LOG"] ?? "warn")
        ProgramLaunchers().refreshDockPins()
        NSApp.mainMenu = Self.makeMainMenu()
        startMenu.install(delegate: self)
        startMenu.onSelect = { [weak self] command in self?.perform(command) }
        connectWindow.onConnect = { [weak self] settings in self?.connect(settings) }
        connectWindow.showWindow(nil)
        files.onProblem = { [weak self] in self?.report($0) }
        // Changes may be left from a session that Kafes did not see end.
        files.watch(false)
        network = NetworkMonitor { [weak self] in self?.connection?.session.networkChanged(online: $0) }
        hasLaunched = true
        refreshShortcuts()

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
        if connection == nil { connectWindow.showWindow(nil) }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let batch = ProgramLaunchers.batch(for: urls, session: settings, pending: connectWindow.pendingLauncher)
        if settings?.mode == .desktop, !batch.matching.isEmpty {
            let files = batch.matching.contains { !$0.files.isEmpty }
            NSAlert.show(files ? "Opening Mac files requires Windows Apps." : "Program launchers require Windows Apps.",
                         "Choose Switch to Windows Apps in the Kafes menu bar, then open the \(files ? "file" : "launcher") again.")
        } else if let apps {
            launch(batch.matching, in: apps)
        } else if !batch.matching.isEmpty {
            connectWindow.prepareLaunchers(batch.matching, connecting: settings != nil)
        }
        if !batch.other.isEmpty {
            let programs = batch.other.map { "\($0.program) as \($0.username) on \($0.host)" }
            NSAlert.show("Some programs require another Windows session.",
                         "Open these separately after disconnecting.\n" + programs.joined(separator: "\n"))
        }
        if !batch.unclaimed.isEmpty {
            NSAlert.show("Kafes can't tell which PC these files are for.",
                         "Open the app from the Start menu, then drop the files on its Dock icon, or drop them on the Kafes icon.")
        }
    }

    /// The user often connects next. This also follows launch.
    func applicationDidBecomeActive(_ notification: Notification) {
        kafes_prepare_connection()
    }

    /// PCs and programs only change while Kafes is in use.
    func applicationDidResignActive(_ notification: Notification) {
        refreshShortcuts()
    }

    private func refreshShortcuts() {
        // Without a bundle, such as in tests, macOS has no shortcuts to refresh.
        if Bundle.main.bundleURL.pathExtension == "app" { KafesShortcuts.updateAppShortcutParameters() }
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        startMenu.makeDockMenu(startMenuState)
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        updateDisplays()
    }

    /// Waits a moment, as plugging in one display can change them several times.
    private func updateDisplays() {
        guard let live = apps else { return }
        displayUpdate?.cancel()
        let update = DispatchWorkItem { [weak self, weak live] in
            guard let self, let live, self.apps === live else { return }
            live.displaysChanged()
        }
        displayUpdate = update
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: update)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if case let .signingIn(_, attempt) = phase { attempt.cancel() }
        connection?.session.close()
        files.finish()
        hub?.removeSocketFile()
    }

    // A closed job can finish after disconnect. Never retain a session for its alert.
    private static var showingPrintFailure = false

    static func reportPrintFailure() {
        guard !showingPrintFailure else { return }
        showingPrintFailure = true
        defer { showingPrintFailure = false }
        NSAlert.show("Couldn’t send a Windows print job to the Mac printer.",
                     "Check your default printer in System Settings → Printers & Scanners. Windows needs the Microsoft Print to PDF driver for Mac Printer.")
    }

    static func reportNotificationFailure(_ reason: String) {
        NSAlert.show("Couldn’t get the notifications of Windows apps.",
                     "\(reason)\n\nEverything else works as before. You can turn this off in Settings.")
    }

    // MARK: Shortcuts

    private var hasLaunched = false

    /// macOS can run an action of an app it just started before that has finished launching.
    static func launched() async throws -> AppDelegate {
        for _ in 0..<100 {
            if let app = NSApp.delegate as? AppDelegate, app.hasLaunched { return app }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw SessionError(message: "Kafes is still starting. Try again.")
    }

    /// Goes on in the connection window if Kafes needs a password or a sign-in.
    func connect(to pc: SavedPC, launching program: String?) throws {
        let target = program.map {
            ProgramLaunchers.Target(host: pc.host, username: pc.username, domain: pc.domain, program: $0)
        }
        guard let settings else {
            Self.activateKafes()
            connectWindow.showWindow(nil)
            guard connectWindow.connect(to: pc, launching: target) else {
                throw SessionError(message: "Answer what Kafes is asking first, then try again.")
            }
            return
        }
        try settings.checkShortcut(to: pc, opensApp: target != nil)
        guard let target else { return }
        if let apps { launch([target], in: apps) } else { connectWindow.prepareLaunchers([target], connecting: true) }
    }

    // MARK: Session

    func connect(_ settings: ConnectionSettings, afterSignOut: Bool = false, switchingIn window: WorkspaceWindow? = nil) {
        endSession(keeping: window)
        if let window {
            window.title = settings.mode == .desktop ? "Windows Desktop — \(settings.host)" : "Kafes"
            window.showProgress(settings.mode == .desktop ? "Switching to Windows Desktop…" : "Switching to Windows Apps…")
            window.makeKeyAndOrderFront(nil)
        }
        sawWindow = false
        retryLaunchers = afterSignOut || settings.insecure || settings.mode == .desktop ? nil : []
        var settings = settings
        // The mock host makes a new certificate each time it starts.
        if !settings.insecure, settings.entraSetup == nil {
            settings.serverTrust = trustStore.trust(host: settings.host)
        }
        if let previous = authorization?.request, previous.isCurrent {
            // Rust checks the PC, tunnel and account again when opening the new connection.
            return startSession(settings, authorization: previous)
        }
        authorization = nil
        guard let tunnel = settings.tunnel, tunnel.entraSetup != nil else { return startSession(settings) }
        if switchingWindow != nil { connectWindow.showWindow(nil) }
        let savedProfile = settings.rememberEntra ? connectWindow.savedProfile(for: settings) : nil
        authenticate(settings, tunnel: tunnel, remember: settings.rememberEntra, savedProfile: savedProfile,
                     status: savedProfile == nil ? nil : "Signing in with Microsoft Entra…") { app, request in
            try app.verifySignIn(request, settings: settings)
        }
    }

    private func authenticate(
        _ settings: ConnectionSettings, tunnel: Tailcat.Tunnel, remember: Bool, savedProfile: String?, status: String?,
        onSuccess: @escaping (AppDelegate, EntraRequest) throws -> Void
    ) {
        guard !settings.insecure, let window = connectWindow.window else {
            return sessionStopped(status: "Microsoft Entra sign-in requires Tailcat.")
        }
        let mode: EntraMode
        do { mode = try EntraMode.configured.get() }
        catch { return sessionStopped(status: error.localizedDescription) }
        let attempt = EntraSignIn(window: window, confirmReplacement: connectWindow.confirmReplacement, mode: mode,
                                  onBrowserReady: { [weak self] in self?.safariOpened() })
        phase = .signingIn(settings, attempt)
        connectWindow.show(status: tunnel.allowNote ?? status ?? mode.status, busy: true)
        attempt.start(host: settings.host, username: settings.username, tunnel: tunnel,
                      remember: remember, savedProfile: savedProfile) { [weak self] result in
            guard let self else { return }
            do { try onSuccess(self, result.get()) }
            catch { self.sessionStopped(status: error.localizedDescription) }
        }
    }

    private func verifySignIn(_ authorization: EntraRequest, settings: ConnectionSettings) throws {
        var verified = settings
        verified.tunnel?.entraSetup = authorization.setup
        verified.tunnel?.previousDevice = nil
        let check = try connectWindow.verifyProfile(authorization.profileID, for: verified, broker: authorization.broker)
        guard let setup = check.verificationSetup, var tunnel = verified.tunnel else {
            verified.entraProfiles = try check.finish()
            return startSession(verified, authorization: authorization)
        }
        // Authenticate the legacy profile without replacing the authorization
        // or saving credentials under the old client.
        tunnel.entraSetup = setup
        authenticate(settings, tunnel: tunnel, remember: false, savedProfile: nil,
                     status: "Verifying the previous Microsoft sign-in…") { app, proof in
            verified.entraProfiles = try check.finish(previousSubject: proof.profileID)
            app.startSession(verified, authorization: authorization)
        }
    }

    private func safariOpened() {
        guard case let .signingIn(_, attempt) = phase else { return }
        connectWindow.show(status: attempt.mode.browserStatus, busy: true)
        guard attempt.mode == .native else { return }
        connectWindow.showSafariPaste { [weak attempt] text in
            try attempt?.pasteSafariURL(text)
        }
    }

    private func startSession(_ settings: ConnectionSettings, authorization: EntraRequest? = nil) {
        guard let screen = NSScreen.screens.first else {
            return sessionStopped(status: "No display is available.")
        }
        let display = DesktopGeometry(screenFrame: screen.frame, scale: screen.backingScaleFactor)
        let geometry = settings.mode == .desktop
            ? switchingWindow?.desktopGeometry ?? display : Self.displayGeometry() ?? display
        let windowedArea = geometry.desktopRect(for: settings.mode == .desktop ? geometry.screenFrame : screen.visibleFrame)
        var settings = settings
        settings.openedFiles = nil
        if Preference.macFiles.isOn(), !settings.insecure, settings.mode == .apps {
            do { settings.openedFiles = try files.folder(for: settings.filesKey) }
            catch { NSLog("Kafes: could not share opened files: %@", error.localizedDescription) }
        }
        do {
            let session = try RemoteSession(
                settings: settings,
                geometry: geometry,
                workArea: windowedArea,
                authorization: authorization
            ) { [weak self] event in self?.handle(event) }
            if self.authorization == nil { self.authorization = authorization.map(Authorization.pending) }
            let connection = Connection(session, settings: settings, geometry: geometry, workArea: windowedArea) { [weak self] in
                self?.startDockApp(appID: $0, name: $1)
            } openApp: { [weak self] in
                self?.openApp(ofNotification: $0)
            }
            if settings.openedFiles != nil {
                connection.windows.onDrop = { [weak self] in self?.paste($0, into: $1) }
            }
            phase = .connecting(connection)
            if let network { session.networkChanged(online: network.isOnline) }
            connectWindow.show(status: settings.tunnel?.allowNote ?? "Connecting to \(settings.host)…", busy: true)
        } catch {
            sessionStopped(status: error.localizedDescription)
        }
    }

    private func startDockApp(appID: String, name: String) -> DockAppLink? {
        if hub == nil, let path = try? DockAppBundle.socketPath() { hub = DockHub(path: path) }
        guard let hub, let connection, let router = connection.router else { return nil }
        do {
            // Two distinct application IDs must never share one running proxy.
            let launcher = connection.launchers?.bundle(for: appID).flatMap {
                router.appBundleIDs.contains($0.bundleID) ? nil : $0
            }
            let app = try hub.start(
                host: connection.settings.host, appID: appID, name: name, geometry: connection.windows.geometry,
                textShortcuts: connection.windows.textShortcuts && !TextShortcut.isTerminal(appID: appID),
                takesFiles: connection.windows.onDrop != nil, control: connection.session, bundle: launcher
            )
            app.onFailure = { [weak router, bundleID = app.bundleID] in router?.dockAppFailed(bundleID: bundleID) }
            app.onYielded = { [weak router] in router?.yielded(to: $0) }
            app.onHomeChanged = { [weak router] in router?.homeChanged($0, $1) }
            app.onDrop = connection.windows.onDrop
            app.onKeep = { [weak connection] in connection?.keep($0, appID: appID, name: name) }
            connection.updateDockMenu(of: app, appID: appID, name: name, shortcuts: connection.shortcuts)
            return app
        } catch {
            NSLog("Kafes: could not prepare a Dock app for %@: %@", appID, error.localizedDescription)
            return nil
        }
    }

    /// Only a mode switch or its one automatic retry keeps the workspace and sign-in.
    private func endSession(keeping window: WorkspaceWindow? = nil) {
        let previous = phase
        phase = .disconnected
        switch previous {
        case .disconnected: break
        case let .signingIn(_, attempt): attempt.cancel()
        case let .retrying(_, retry): retry.cancel()
        case let .connecting(live), let .connected(live), let .reconnecting(live):
            if let router = live.router { router.closeAll() } else { live.windows.closeAll() }
            live.tray?.close()
            live.notifications?.close()
            live.session.close()
            live.requireDisplay(false)
        }
        files.watch(false)
        if window == nil { authorization = nil }
        if switchingWindow !== window { switchingWindow?.disconnect() }
        switchingWindow = window
        window?.onClose = { [weak self] in self?.disconnect(nil) }
        retryLaunchers = nil
    }

    private func rememberEnrollment(_ settings: ConnectionSettings) throws {
        if case .active = authorization { return }
        try connectWindow.rememberEnrollment(for: settings)
        connection?.settings.tunnel?.pendingPairing = nil
        guard case let .pending(request) = authorization else { return }
        authorization = .active(request)
        if !request.remember() {
            NSAlert.show("Couldn’t update the saved Microsoft sign-in", "Windows is connected. Unlock Keychain before you sign in again.")
        }
    }

    private func connected(_ live: Connection) {
        let settings = live.settings
        let firstConnection = isConnecting
        phase = .connected(live)
        if settings.openedFiles != nil { files.watch(true) }
        if firstConnection {
            do { try rememberEnrollment(settings) }
            catch { return sessionStopped(status: error.localizedDescription) }
            guard case .connected(let current) = phase, current === live else { return }
            connectWindow.remember(settings)
        } else if settings.mode == .apps {
            live.deliver(.interrupted(false))
        }
        // The displays may have changed while nothing could follow them. This waits until
        // Windows has listed its windows. A full desktop fits its own window instead.
        updateDisplays()
        let switching = switchingWindow
        switchingWindow = nil
        let signingIn = firstConnection && (connectWindow.window?.isKeyWindow == true || switching != nil)
        connectWindow.show(status: "")
        connectWindow.close()
        if settings.mode == .desktop {
            guard firstConnection else { return }
            let workspace = switching ?? live.windows.takeWorkspace()
            workspace.title = "Windows Desktop — \(settings.host)"
            return live.windows.showDesktop(in: workspace) { [weak self] in self?.disconnect(nil) }
        }
        switching?.disconnect()
        let requests = connectWindow.takeLaunchers(for: settings)
        if !requests.isEmpty { launch(requests, in: live) }
        else if firstConnection && settings.insecure { launch("notepad.exe", in: live) }
        else if signingIn { startMenu.open() }
    }

    private func handle(_ event: SessionEvent) {
        guard let connection else { return }
        let settings = connection.settings
        switch event {
        case .connected: connected(connection)
        case let .reconnecting(detail, reason):
            // Every attempt reports this. Launches made in between are still to come.
            if case .connected = phase {
                connection.powerShell.connectionLost()
                connection.installed.connectionLost()
                connection.launchers?.connectionLost()
                connection.notifications?.connectionLost()
            }
            phase = .reconnecting(connection)
            files.connectionLost()
            connection.reconnecting(reason)
            NSLog("Kafes: connection to %@ interrupted, reconnecting (%@)", settings.host, detail)
        case let .ended(detail):
            let reason = Self.readable(detail)
            sessionStopped(status: reason.isEmpty ? "Disconnected." : "Disconnected: \(reason)")
        case .signedOut:
            signedOut(settings)
        case let .failed(detail):
            let problem = isConnecting ? "Could not connect to" : "Could not stay connected to"
            sessionStopped(status: "\(problem) \(settings.host): \(Self.readable(detail))")
        case let .serverTrusted(trust):
            if !settings.insecure { trustStore.remember(trust, host: settings.host) }
        case let .certificateRefused(sha256):
            certificateRefused(sha256, for: settings)
        case let .launchResult(program, failure): launchResult(program, failure: failure, in: connection)
        case let .display(event):
            if case let .windowUpserted(info) = event, info.visible != nil {
                retryLaunchers = nil
                sawWindow = true
                if settings.mode == .apps {
                    connection.installed.refresh(with: connection.powerShell)
                    connection.notifications?.start()
                    lookForSessions(in: connection)
                }
            }
            connection.deliver(event)
            if case .applicationID = event { startMenu.latency = connection.latency.milliseconds }
        case let .tray(event): connection.tray?.handle(event)
        case let .notification(event): connection.notifications?.handle(event)
        case let .displayRequired(required): connection.requireDisplay(required)
        }
    }

    private func launchResult(_ program: String, failure: String?, in connection: Connection) {
        if connection.powerShell.completed(program, failure: failure) { return }
        do { try connection.launchers?.completed(program, ok: failure == nil, settings: connection.settings) }
        catch { NSLog("Kafes: could not save a launcher: %@", error.localizedDescription) }
        // It also makes a launcher for what is running, which adds the program to the Start menu.
        connection.updateDockMenus()
        if let failure {
            let name = connection.installed.apps.first { $0.id == program }?.name ?? program
            NSAlert.show("Windows could not start “\(name)”.", failure)
        }
    }

    /// Looks once per connection.
    private func lookForSessions(in live: Connection) {
        guard !live.askedForSessions, !live.settings.insecure, let folder = live.settings.openedFiles else { return }
        live.askedForSessions = ask(.list, folder: folder, in: live)
    }

    private func ask(_ request: WindowsSessions.Request, folder: URL, in live: Connection) -> Bool {
        WindowsSessions.run(request, folder: folder, with: live.powerShell) { [weak self, weak live] result in
            guard let self, let live, self.connection === live else { return }
            switch (request, result) {
            case (.signOutHere, .success): break // Signing out ends this connection.
            case let (_, .success(sessions)): self.offerSignOut(sessions, folder: folder, in: live)
            case let (.list, .failure(error)):
                NSLog("Kafes: could not look for other sessions: %@", error.localizedDescription)
            case let (_, .failure(error)): NSAlert.show("Couldn’t sign out of the Windows session.", error.localizedDescription)
            }
        }
    }

    private func offerSignOut(_ sessions: WindowsSessions, folder: URL, in live: Connection) {
        let pc = live.settings.filesKey
        let others = sessions.others.subtracting(keptSessions[pc] ?? [])
        // A new session would get no notifications either while there is another.
        let here = sessions.others.isEmpty && !sessions.getsNotifications && live.settings.notifications
        guard here || !others.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        let request: WindowsSessions.Request
        if here {
            alert.messageText = "Windows sends no notifications to this session on “\(live.settings.host)”."
            alert.informativeText = """
            You were signed in to another session first, and Windows does not pass its notifications on. \
            To get them here, sign out of Windows Apps and connect again.

            Signing out closes all Windows apps. Work that you did not save is lost.
            """
            alert.addButton(withTitle: "Not Now")
            alert.addButton(withTitle: "Sign Out of Windows Apps").hasDestructiveAction = true
            request = .signOutHere
        } else {
            alert.messageText = "You are still signed in to another Windows session on “\(live.settings.host)”."
            alert.informativeText = """
            Windows has a separate session for Windows Desktop and the PC’s own screen. While it is \
            there, some apps may not open here, such as Microsoft Edge, and notifications may not arrive.

            Signing out closes everything in the other session. Work that you did not save there is lost.
            """
            alert.addButton(withTitle: "Keep Session")
            alert.addButton(withTitle: "Sign Out of Other Session").hasDestructiveAction = true
            request = .signOut(others)
        }
        guard alert.runModal() == .alertSecondButtonReturn else {
            keptSessions[pc, default: []].formUnion(others)
            return
        }
        if connection !== live || !ask(request, folder: folder, in: live) {
            NSAlert.show("Couldn’t sign out of the Windows session.", "Check that Kafes is connected and try again.")
        }
    }

    /// Drops the category tag the session puts in front of a reason, such as
    /// "[Protocol independent error] ".
    static func readable(_ detail: String) -> String {
        guard detail.hasPrefix("["), let end = detail.firstIndex(of: "]") else { return detail }
        return detail[detail.index(after: end)...].trimmingCharacters(in: .whitespaces)
    }

    /// Asks whether to trust a PC's new certificate, and connects again if so.
    private func certificateRefused(_ sha256: String, for settings: ConnectionSettings) {
        sessionStopped(status: "Not connected: \(settings.host) presented a certificate Kafes does not trust.")
        let before: String
        if case let .fingerprint(previous) = settings.serverTrust {
            before = "Trusted until now:\n\(ServerTrust.readable(previous))"
        } else {
            before = "Trusted until now: certificates from an authority your Mac trusts."
        }
        let alert = NSAlert("The certificate of “\(settings.host)” has changed.", """
        Kafes stopped before sending your password. Windows presents a new certificate after it is \
        reinstalled or renews its Remote Desktop certificate, but a new certificate can also mean \
        that someone is intercepting the connection.

        \(before)

        Presented now:
        \(ServerTrust.readable(sha256))
        """)
        guard alert.confirm("Trust New Certificate") else { return }
        if !settings.insecure {
            trustStore.remember(.fingerprint(sha256), host: settings.host)
        }
        connect(settings)
    }

    /// Windows signs a RemoteApp session out about 20 seconds after its last program closes:
    /// the normal end of a session, so Kafes ends it quietly. A connection made while that
    /// sign-out was still under way ends before any window shows; Kafes connects once more.
    /// So does a connection to a PC whose user is still signed in there. Windows 11 ends it
    /// after 30 seconds. People who just allowed this Mac are, and may sign out only then.
    private func signedOut(_ settings: ConnectionSettings) {
        var settings = settings
        let pairing = settings.tunnel?.macNumber != nil
        settings.tunnel?.macNumber = nil
        // A plain session can end without the user ever choosing an app.
        guard let batch = retryLaunchers,
              isConnecting || pairing || !batch.isEmpty || connectWindow.pendingLauncher != nil else {
            guard sawWindow || settings.mode == .desktop else {
                return sessionStopped(status: """
                Windows signed you out. If you are still signed in at the PC, sign out there and connect again.
                """)
            }
            endSession()
            connectWindow.show(status: "")
            return
        }
        let window = switchingWindow
        endSession(keeping: window)
        window?.showProgress("Reconnecting to Windows Apps…")
        let retry = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.connectWindow.restoreLaunchers(batch)
            self.connect(settings, afterSignOut: true, switchingIn: self.switchingWindow)
        }
        phase = .retrying(settings, retry)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: retry)
    }

    private func sessionStopped(status: String) {
        endSession()
        connectWindow.show(status: status)
        connectWindow.showWindow(nil)
    }

    // MARK: Menus

    func menuNeedsUpdate(_ menu: NSMenu) {
        startMenu.update(startMenuState)
    }

    /// Measures the latency only while the menu shows it.
    func menuWillOpen(_ menu: NSMenu) {
        startMenu.latency = nil
        apps?.measureLatency()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.apps?.measureLatency()
                // The last app may have closed since.
                if self.apps?.latency.milliseconds == nil { self.startMenu.latency = nil }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        latencyTimer?.invalidate()
        latencyTimer = timer
    }

    func menuDidClose(_ menu: NSMenu) {
        latencyTimer?.invalidate()
        latencyTimer = nil
    }

    private var startMenuState: StartMenu.State {
        switch phase {
        case .disconnected: return .disconnected(SavedPC.all(in: .standard))
        case let .signingIn(settings, _): return .connecting(settings.host)
        case let .retrying(settings, _): return .reconnecting(settings.host)
        case let .connecting(live): return .connecting(live.settings.host)
        case let .reconnecting(live): return .reconnecting(live.settings.host)
        case let .connected(live):
            let settings = live.settings
            return settings.mode == .desktop ? .desktop(settings.host) : .apps(
                settings.host, programs: ProgramLaunchers.savedPrograms(for: settings.persistentPC), preferences: live.preferences,
                installed: live.installed.snapshot
            )
        }
    }

    func perform(_ command: StartMenu.Command) {
        switch command {
        case let .connect(pc):
            guard case .disconnected = phase else { return }
            Self.activateKafes()
            connectWindow.showWindow(nil)
            if let pc { connectWindow.connect(to: pc) }
        case let .launch(program, arguments):
            if let apps { launch(program, arguments: arguments, in: apps) }
        case .runProgram:
            runProgram(nil)
        case .toggleDesktop:
            guard case let .connected(live) = phase else { return }
            Self.activateKafes()
            var settings = live.settings
            settings.mode.toggle()
            connect(settings, switchingIn: live.windows.takeWorkspace())
        case .customize:
            guard let apps else { return }
            Self.activateKafes()
            let shortcuts = apps.shortcuts
            guard var updated = StartMenuEditor.edit(
                shortcuts, account: apps.settings.pc.account, open: apps.openApps, installed: apps.installed
            ) else { return }
            updated.applyChanges(from: shortcuts, to: apps.shortcuts)
            apps.save(updated)
        case .disconnect:
            Self.activateKafes()
            disconnect(nil)
        case .quit:
            NSApp.terminate(nil)
        }
    }

    static func activateKafes() {
        if #available(macOS 14, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    static func makeMainMenu(dockApp: String? = nil) -> NSMenu {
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
        let name = dockApp ?? "Kafes"
        var appItems: [NSMenuItem] = []
        if dockApp == nil {
            appItems = [
                item("About Kafes", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
                .separator(),
                item("Settings…", #selector(showSettings(_:)), ","),
                .separator(),
            ]
        }
        appItems += [
            item("Hide \(name)", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
        ]
        if dockApp == nil { appItems.append(item("Close Window", #selector(closeWindowOrQuit(_:)), "q")) }
        appItems.append(item("Quit \(name)", #selector(NSApplication.terminate(_:)), "q",
                             dockApp == nil ? [.command, .option] : .command))
        main.addItem(submenu(name, appItems))
        // AppKit offers ⌘ keys to the key window's views before the menus, and a Windows window
        // takes ⌘W and the Edit keys in performKeyEquivalent. There, ⌘W closes one tab.
        let close = item("Close", #selector(NSWindow.performClose(_:)), "w")
        main.addItem(submenu("File", dockApp != nil ? [close] : [
            item("Connect to Windows…", #selector(showConnection(_:)), "n"),
            item("Run Program…", #selector(runProgram(_:))),
            item("Customize Start Menu…", #selector(customizeStartMenu(_:))),
            item("Switch to Windows Desktop", #selector(toggleDesktop(_:))),
            item("Disconnect", #selector(disconnect(_:))),
            .separator(),
            close,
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
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
            .separator(),
            item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))),
        ])
        main.addItem(windowMenu)
        NSApp.windowsMenu = windowMenu.submenu
        if dockApp == nil {
            func topic(_ title: String, _ path: String) -> NSMenuItem {
                let link = item(title, #selector(showHelp(_:)))
                link.representedObject = path
                return link
            }
            let help = submenu("Help", [
                topic("Kafes Help", "#readme"),
                topic("Troubleshooting", "blob/main/docs/troubleshooting.md"),
                .separator(),
                topic("Connect to a PC", "blob/main/docs/connecting.md"),
                topic("Set Up Tailcat", "blob/main/docs/tailcat.md"),
                topic("Microsoft Entra Sign-In", "blob/main/docs/entra.md"),
                .separator(),
                topic("Keyboard Shortcuts", "blob/main/docs/using-windows-apps.md#keyboard-shortcuts"),
                topic("Open Mac Files", "blob/main/docs/using-windows-apps.md#open-mac-files"),
                topic("Share Devices", "blob/main/docs/connecting.md#share-devices-with-windows"),
            ])
            main.addItem(help)
            NSApp.helpMenu = help.submenu
        }
        return main
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(runProgram(_:)), #selector(customizeStartMenu(_:)):
            return apps != nil
        case #selector(showConnection(_:)):
            if case .disconnected = phase { return true }
            return false
        case #selector(toggleDesktop(_:)):
            guard case let .connected(live) = phase else { return false }
            menuItem.title = live.settings.mode == .desktop ? "Switch to Windows Apps" : "Switch to Windows Desktop"
            return true
        case #selector(disconnect(_:)):
            return settings != nil
        case #selector(closeWindowOrQuit(_:)):
            // ⌘Q closes the Windows window in front, so the app can still ask to save.
            menuItem.title = windows?.keyWindow == nil ? "Quit Kafes" : "Close Window"
            return true
        default:
            return true
        }
    }

    @objc private func closeWindowOrQuit(_ sender: Any?) {
        if let window = windows?.keyWindow {
            window.performClose(sender)
        } else {
            NSApp.terminate(sender)
        }
    }

    @objc private func showSettings(_ sender: Any?) {
        settingsWindow.makeKeyAndOrderFront(nil)
    }

    @objc private func showConnection(_ sender: Any?) {
        perform(.connect(nil))
    }

    @objc private func toggleDesktop(_ sender: Any?) {
        perform(.toggleDesktop)
    }

    @objc private func customizeStartMenu(_ sender: Any?) {
        perform(.customize)
    }

    @objc private func showHelp(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String,
              let url = URL(string: "https://github.com/sozercan/kafes/" + path) else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func disconnect(_ sender: Any?) {
        sessionStopped(status: "Disconnected.")
    }

    @objc private func runProgram(_ sender: Any?) {
        guard let apps else { return }
        Self.activateKafes()
        guard let program = RunProgramDialog.prompt(host: apps.settings.host), self.apps === apps else { return }
        launch(program, in: apps)
    }

    private func launch(_ program: String, arguments: String = "", in live: Connection) {
        let settings = live.settings
        launch([.init(
            host: settings.host, username: settings.username, domain: settings.domain,
            program: program, arguments: arguments
        )], in: live)
    }

    private func launch(_ targets: [ProgramLaunchers.Target], in live: Connection) {
        // The transport can close before AppKit receives the sign-out event.
        // Retain the whole batch even if the core can no longer queue it.
        retryLaunchers?.append(contentsOf: targets)
        let failed = targets.filter { target in
            guard target.files.isEmpty else {
                open(target, in: live)
                return false
            }
            return !start(target, arguments: target.arguments, in: live)
        }
        if !failed.isEmpty { requestFailed() }
    }

    private func start(_ target: ProgramLaunchers.Target, arguments: String, in live: Connection) -> Bool {
        let launch = WindowsLaunch(target.program, arguments: arguments)
        guard live.session.launch(launch) else { return false }
        guard case let .executable(path, arguments) = launch else { return true }
        live.powerShell.userLaunched(path)
        // Opening a file in a named app still makes a launcher for the app.
        // Explorer opening a document or shell ID must not become a launcher.
        let saveProgram = path == target.program && target.pc != nil
        live.launchers?.requested(path, arguments: saveProgram ? target.arguments : arguments)
        return true
    }

    /// Windows only tells an app which of its notifications was clicked when that happens there.
    private func openApp(ofNotification appID: String) {
        guard let apps else { return }
        Self.activateKafes()
        if let window = apps.window(ofAppID: appID) {
            if window.isMinimized { apps.session.send(.restore(window.id)) }
            apps.session.send(.activateWindow(id: window.id, active: true))
        } else if apps.canStart(appID: appID) {
            launch(InstalledApp.program(forAppID: appID), in: apps)
        }
    }

    private func requestFailed() {
        NSAlert.show("Could not send the program request.", "Check that the session is connected and try again.")
    }

    /// Starts the program once for each file, as Windows programs take one.
    private func open(_ target: ProgramLaunchers.Target, in live: Connection) {
        guard live.settings.openedFiles != nil else {
            return NSAlert.show("Kafes does not share Mac files with this PC.",
                                "Turn on Settings → Open Mac files in Windows apps, then connect again.")
        }
        files.open(target.files, account: live.settings.filesKey) { [weak self, weak live] paths in
            guard let self, let live, self.connection === live else { return }
            var sent = true
            for (file, path) in zip(target.files, paths) {
                switch path {
                case let .success(path): sent = self.start(target, arguments: "\"\(path)\"", in: live) && sent
                case let .failure(error):
                    NSAlert.show("Couldn’t open “\(file.lastPathComponent)” in Windows.", error.localizedDescription)
                }
            }
            if !sent { self.requestFailed() }
        }
    }

    /// Copies files dropped on a window to the PC's clipboard, and pastes them there.
    private func paste(_ dropped: [URL], into window: UInt32) {
        guard let live = connection, let folder = live.settings.openedFiles, !live.isPasting else { return NSSound.beep() }
        live.isPasting = true
        let actions = live.session.userInput.actions
        files.open(dropped, account: live.settings.filesKey) { [weak self, weak live] paths in
            guard let self, let live, self.connection === live else { return }
            do {
                let paths = try paths.map { try $0.get() }
                let asked = DroppedFiles.copy(paths, folder: folder, with: live.powerShell) { [weak self, weak live] result in
                    guard let self, let live, self.connection === live else { return }
                    switch result {
                    case .success: self.paste(into: window, in: live, unless: actions)
                    case let .failure(error):
                        live.isPasting = false
                        self.pasteFailed("\(error.localizedDescription) The PC has to allow PowerShell and drive redirection.")
                    }
                }
                if !asked { throw SessionError(message: "Check that the session is connected and try again.") }
            } catch {
                live.isPasting = false
                self.pasteFailed(error.localizedDescription)
            }
        }
    }

    /// Waits for the window to have the focus: Windows may have given it to any other when the
    /// PowerShell console closed. The files must not end up there, such as in another chat. Nor
    /// in another chat in the same window, if the user did anything there since `actions`.
    private func paste(into window: UInt32, in live: Connection, unless actions: Int, giveUp: Date? = nil) {
        let deadline = giveUp ?? Date() + 2
        guard live.session.userInput.actions == actions, Date() < deadline else {
            live.isPasting = false
            return NSAlert.show("Couldn’t paste the files into this window.",
                                "They are on the Windows clipboard. Paste them where you want them.")
        }
        // A Shift still held would change what this does.
        guard live.activeWindow == window, live.session.userInput.modifiers.isEmpty else {
            if giveUp == nil, live.activeWindow != window { live.session.send(.activateWindow(id: window, active: true)) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak live] in
                guard let self, let live, self.connection === live else { return }
                self.paste(into: window, in: live, unless: actions, giveUp: deadline)
            }
            return
        }
        live.isPasting = false
        let key = live.windows.keyCode(for: "v") ?? UInt16(kVK_ANSI_V)
        for (code, pressed) in [(UInt16(kVK_Control), true), (key, true), (key, false), (UInt16(kVK_Control), false)] {
            live.session.send(.key(code: code, pressed: pressed))
        }
    }

    private func pasteFailed(_ reason: String) {
        NSAlert.show("Couldn’t copy the files to Windows.", reason)
    }

    private func report(_ problem: OpenedFiles.Problem) {
        let alert: NSAlert
        let shown: URL
        switch problem {
        case let .conflict(name, copy):
            shown = copy
            alert = NSAlert("“\(name)” also changed on this Mac.",
                            "Kafes saved the Windows version beside it as “\(copy.lastPathComponent)”. Further changes go there.")
        case let .notSaved(name, copy, reason):
            shown = copy
            alert = NSAlert("Couldn’t save the changes from Windows to “\(name)”.",
                            "\(reason)\n\nKafes keeps the Windows version until the next change saves.")
        case let .unfinished(name, copy):
            shown = copy
            alert = NSAlert("Windows did not finish saving “\(name)”.",
                            "The connection ended first. The file on this Mac is as it was before, and Kafes keeps what Windows had written.")
        }
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Show in Finder")
        Self.activateKafes()
        if alert.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.activateFileViewerSelecting([shown]) }
    }
}

extension NSAlert {
    convenience init(_ title: String, _ detail: String = "") {
        self.init()
        messageText = title
        informativeText = detail
    }

    static func show(_ title: String, _ detail: String = "") {
        NSAlert(title, detail).runModal()
    }

    /// For changes that must default to Cancel.
    func confirm(_ action: String) -> Bool {
        addButton(withTitle: "Cancel")
        addButton(withTitle: action)
        return runModal() == .alertSecondButtonReturn
    }
}
