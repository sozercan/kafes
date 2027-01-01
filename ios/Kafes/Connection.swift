import AVFoundation
import CKafes
import Combine
import Network
import UIKit

/// A window on the PC. The full desktop is one too, with the ID 0.
@MainActor
final class RemoteWindow {
    var info: RemoteWindowInfo
    var surface: WindowSurface?
    /// Older PCs send crops of the composited desktop, which cannot be shared privately.
    var independent = false
    /// How often Windows changed the picture.
    var paints = 0
    /// Windows can decline a size. Ask only once per frame, and restore before moving.
    enum Placement: Equatable { case idle, restoring, requested(KafesRect) }
    var placement = Placement.idle
    /// The column this was last placed in.
    var slot: CGRect?
    /// The border of a window that keeps its size. Windows leaves it out of the frame that it
    /// reports, but takes it off the size with every move. Zero until Kafes saw that.
    var border = CGSize.zero
    /// The size that such a window has to have after a move, and when that was asked for.
    fileprivate var expected: (size: CGSize, since: Date)?
    /// How much larger than a column of this size the window is at its smallest.
    fileprivate var excess: (slot: CGSize, factor: CGFloat)?
    /// Some programs insist on maximizing. Limit restore attempts in each column.
    var restores = 0
    /// Whether this is from before the connection was lost. Windows may have closed or changed
    /// it since, so it takes no input until Windows lists or paints it again.
    var isStale = false
    /// An app user model ID or a path, once Windows told it.
    var appID: String?
    /// Whether this waits for the ID: it can be the console of a command that Kafes runs.
    var isHeld = false
    /// The launch that this was taken for.
    fileprivate var launch: Connection.Launch?

    /// Ask again, in the same column or another one.
    func forgetPlace() {
        placement = .idle
        slot = nil
        restores = 0
    }

    init(_ info: RemoteWindowInfo) {
        self.info = info
    }
}

/// A PC that a shortcut connects to.
@MainActor
final class ConnectRequest {
    let pc: SavedPC
    /// Whether the shortcut opens an app there, once connected.
    let opensApp: Bool
    weak var window: AppWindow?
    enum State { case waiting, preparing, finished }
    var state = State.waiting

    init(pc: SavedPC, opensApp: Bool, window: AppWindow) {
        (self.pc, self.opensApp, self.window) = (pc, opensApp, window)
    }
}

/// One window of this app, and what it shows of the PC.
@MainActor
final class AppWindow: ObservableObject, Identifiable {
    let id = UUID()
    /// Both panes belong to a single scene. Keeping them alive while folded preserves
    /// their column, scroll position, and any launch still being resolved by Windows.
    @Published fileprivate(set) var companion: AppWindow?
    fileprivate weak var parent: AppWindow?
    var primary: AppWindow { parent ?? self }
    @Published var expanded = false
    weak var canvas: RemoteCanvas?
    /// The Windows app shown here.
    @Published fileprivate(set) var windowID: UInt32?
    /// Whether a program was asked for here and has no window yet.
    @Published fileprivate(set) var isLaunching = false
    /// The app that the user connected for, until it is here. The list of apps would look as if
    /// nothing had come of the tap.
    @Published fileprivate(set) var opening: Program?
    /// The Windows app that was here when Windows took it off its list, and when that was.
    fileprivate var lost: (id: UInt32, since: Date)?
    fileprivate var hasJustLost: Bool { lost.map { $0.since.timeIntervalSinceNow > -5 } == true }
    /// A minimized app that was chosen here, until it is back.
    fileprivate var restoring: UInt32?
    /// The size of the picture area in pixels.
    fileprivate(set) var size = PixelSize(width: 0, height: 0)
    /// The size with the margins. The start screen has others than the picture of Windows.
    var whole = PixelSize(width: 0, height: 0)

    fileprivate func reset() {
        windowID = nil
        isLaunching = false
        (restoring, opening, lost) = (nil, nil, nil)
    }
}

/// The connection to a PC, shared by all windows of this app.
@MainActor
final class Connection: ObservableObject {
    enum Phase: Equatable {
        case disconnected, connecting, connected
        /// The connection was lost and is being made again.
        case interrupted
    }

    struct Problem: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        /// Keep the password only until the user answers the certificate question.
        var retry: (certificate: String, settings: ConnectionSettings)?
    }

    static let shared = Connection()

    @Published private(set) var phase = Phase.disconnected
    @Published var problem: Problem? {
        didSet { if problem == nil { showNextProblem() } }
    }
    /// What happened to files, of which the user has to hear each.
    private var laterProblems: [Problem] = []
    /// The Windows apps that are open, the most recently used first.
    @Published private(set) var apps: [RemoteWindowInfo] = []
    @Published private(set) var savedPCs: [SavedPC]
    /// What each PC gets until Kafes ends.
    @Published private var extras: [String: Choices.Extras] = [:]
    /// What a shortcut leaves to the start screen of an app window.
    @Published private(set) var request: ConnectRequest?
    /// How often each PC got a new Tailcat address. It can be another PC since.
    @Published var replacements: [String: Int] = [:]
    private(set) var settings: ConnectionSettings?
    private(set) var windows: [UInt32: RemoteWindow] = [:]
    /// Topmost first.
    private var stacking: [UInt32] = []
    /// The window that has the keyboard in Windows, and the last one that was not a console of Kafes.
    private(set) var active: UInt32?
    private var lastActive: UInt32?
    private(set) var cursor = RemoteCursor.standard
    /// The focused text control or caret.
    private(set) var textArea: CGRect?
    private(set) var desktop = PixelSize(width: 0, height: 0)
    /// The window that Windows lets the app move or resize.
    private var moving: (id: UInt32, request: MoveSizeRequest)?

    private var session: RemoteSession?
    /// The sign-in with a work account, which a new connection to the same PC can use too.
    private var authorization: EntraRequest?
    /// The pairing code of a connection that did not succeed, for another try.
    private var unsaved: (host: String, username: String, pairing: String)?
    private var pasteboard: SharedPasteboard?
    private let files: OpenedFiles
    /// The copies that Windows was asked to open, of which some still are.
    private var openedPaths: Set<String> = []
    /// Files to open in Windows once there is a connection.
    @Published private(set) var waitingFiles: [URL] = []
    private var sharedFolder: URL?
    /// Keeps a broadcast of the screen going while there is a connection.
    private var sharing: Timer?
    @Published private(set) var presenting: RemoteWindow?
    private var presentation: Timer?
    /// The apps on the connected PC.
    @Published private(set) var installed: InstalledApps?
    private var powerShell: PowerShell?
    private var notifications: WindowsNotifications?
    /// The app of a notification that the user tapped before its PC was connected, or while the
    /// connection was interrupted.
    private var pendingApp: (id: String, pc: String)?
    private var columns = Columns(side: 0)
    /// The first one shows the full desktop.
    @Published private(set) var appWindows: [AppWindow] = []
    /// The app window used last.
    @Published private(set) var focused: AppWindow?
    private let canvases = NSHashTable<RemoteCanvas>.weakObjects()
    private let defaults: UserDefaults
    private let network = NWPathMonitor()
    private var resizing: Task<Void, Never>?
    private(set) var requestedDesktop: PixelSize?
    /// What each connection starts with: the size of the first one, or of the last that a resize took.
    private var firstDesktop = PixelSize(width: 0, height: 0)
    /// Whether the PC gave less than Kafes asked for. Asking for more then changes nothing, which takes another connection.
    private var isLimited = false
    /// While Windows signs in, it ignores another size for the desktop of its apps. Kafes would have to connect again.
    static var settling: TimeInterval = 5
    private var settled = Date.distantPast
    /// Programs that were asked for and have no window yet, in that order.
    private var launches: [Launch] = []
    /// Windows that Windows took off its list. It lists all of them again some seconds after
    /// a connection starts, and whenever its desktop changes.
    private var gone: [UInt32: (window: RemoteWindow, since: Date)] = [:]
    /// Those that are back on the list, but not in `apps` yet.
    private var returned: Set<UInt32> = []
    /// Those that Windows has yet to answer. It does so in their order.
    private var unanswered: [Launch] = []
    /// What Windows was last told that maximized windows cover.
    private var workArea: CGRect?
    private var background = UIBackgroundTaskIdentifier.invalid
    private var wasSuspended = false
    private var isHidden = false

    @MainActor
    fileprivate final class Launch {
        enum Target {
            case app(String)
            /// Ignore windows with the same title from before this file opened.
            case file(String, excluding: Set<UInt32>)
        }

        /// Windows echoes the executable or app ID, even when Explorer opened a file.
        let program: String
        let target: Target
        weak var window: AppWindow?
        var hasFailed = false

        init(_ program: String, _ target: Target, in window: AppWindow) {
            (self.program, self.target, self.window) = (program, target, window)
        }

        func isFor(_ window: RemoteWindow) -> Bool {
            guard case let .app(app) = target, let id = window.appID, !id.isEmpty else { return false }
            return Program.isSame(app, as: id)
        }
    }

    init(defaults: UserDefaults = .standard, files: OpenedFiles = OpenedFiles()) {
        self.defaults = defaults
        self.files = files
        savedPCs = SavedPC.all(in: defaults)
        files.onProblem = { [weak self] in self?.report($0) }
        // Changes may be left from a session that Kafes did not see end.
        files.watch(false)
        network.pathUpdateHandler = { [weak self] path in
            let online = path.status != .unsatisfied
            MainActor.assumeIsolated { self?.session?.networkChanged(online: online) }
        }
        network.start(queue: .main)
    }

    var isDesktop: Bool { settings?.mode == .desktop }

    // MARK: Connecting

    func connect(_ settings: ConnectionSettings, authorization: EntraRequest? = nil, from window: AppWindow) {
        // The question about another certificate was for the last one.
        if problem?.retry != nil { problem = nil }
        disconnect()
        self.authorization = authorization
        focused = window.primary
        if !settings.insecure {
            AudioSession.start(playback: settings.choices.audio, microphone: settings.choices.capture.microphone,
                               removesEcho: settings.choices.removesEcho)
        }
        // Also if the connection fails.
        if !settings.savesPassword, !settings.insecure, settings.entraSetup == nil {
            Keychain.reconcileSavedAccounts(defaults: defaults, forgetting: settings.pc.account)
        }
        if settings.choices.extras.screen {
            let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
                // There is none while it waits for an app window to start again. The broadcast then ends by itself.
                MainActor.assumeIsolated { if self?.session != nil { kafes_screen_connected() } }
            }
            // Also while the user scrolls.
            RunLoop.main.add(timer, forMode: .common)
            sharing = timer
        }
        self.settings = settings
        // Access lasts until the connection ends.
        if let folder = settings.choices.extras.folder, folder.startAccessingSecurityScopedResource() { sharedFolder = folder }
        start()
    }

    private func start() {
        guard var settings, let window = isDesktop ? desktopWindow : focused ?? appWindows.first else { return }
        columns = Columns(side: defaults.double(forKey: "desktopSide"))
        for window in appWindows { fitColumns(for: window, settings) }
        columns.fit(windows: appWindows.count)
        let screen = UIScreen.main.nativeBounds.size
        _ = columns.fit(PixelSize(width: screen.width, height: screen.height))
        desktop = isDesktop ? window.size : columns.start
        (firstDesktop, requestedDesktop) = (desktop, desktop)
        isLimited = false
        phase = .connecting
        workArea = slot(of: window)
        settings.openedFiles = nil
        if !isDesktop, !settings.insecure {
            do { settings.openedFiles = try files.folder(for: settings.filesKey) }
            catch { NSLog("Kafes could not share opened files: \(error.localizedDescription)") }
        }
        do {
            session = try RemoteSession(
                settings: settings, trust: settings.insecure ? .firstUse : ServerTrustStore(defaults: defaults).trust(host: settings.host),
                authorization: authorization,
                desktop: desktop, workArea: isDesktop ? desktop.rect : KafesRect(slot(of: window))
            ) { [weak self] in self?.handle($0) }
            if !isDesktop { startCommands(settings) }
            if let session, settings.choices.clipboard != .off, !settings.insecure {
                let pasteboard = SharedPasteboard(session: session, sharesImages: settings.choices.clipboard == .full)
                session.onClipboardReady = { [weak pasteboard] in pasteboard?.update() }
                self.pasteboard = pasteboard
            }
        } catch {
            finish(Problem(title: "Could not connect to \(settings.host)", message: error.localizedDescription))
        }
    }

    private func fitColumns(for window: AppWindow, _ settings: ConnectionSettings) {
        for size in [window.size, window.whole, Columns.room(on: window.size, scalePercent: settings.choices.scalePercent)] { _ = columns.fit(size) }
        // A larger desktop can take a new connection, so the next one starts with it.
        defaults.set(Double(min(columns.side, Columns.largestRoom)), forKey: "desktopSide")
    }

    /// What Kafes runs on the PC by itself, once a Windows app is open.
    private func startCommands(_ settings: ConnectionSettings) {
        let powerShell = self.powerShell ?? PowerShell { [weak self] program, arguments in
            MainActor.assumeIsolated { self?.session?.launch(.executable(program, arguments: arguments)) ?? false }
        }
        self.powerShell = powerShell
        // A new one asks this connection for the list, and starts with the last one.
        let installed = InstalledApps(for: settings, defaults: defaults)
        // Siri knows the apps by name.
        installed.onChange = { [weak self] in
            KafesShortcuts.updateAppShortcutParameters()
            MainActor.assumeIsolated { self?.openPendingApp() }
        }
        self.installed = installed
        guard settings.notifications, notifications == nil else { return }
        notifications = WindowsNotifications(
            folder: settings.openedFiles, powerShell: powerShell, notifications: Notifications(pc: settings.destination),
            onFailure: { [weak self] reason in
                self?.problem = Problem(title: "Windows notifications are not available", message: reason)
            }
        )
    }

    private func openPendingApp() {
        // The list of apps can come during an interruption, after which this runs again.
        guard phase == .connected, let (id, pc) = pendingApp else { return }
        pendingApp = nil
        guard pc == settings?.destination else { return }
        Task { [weak self, weak session] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self, let session, self.session === session else { return }
            openApp(id: id, on: pc)
        }
    }

    /// Shows the app of a notification, or starts it.
    func openApp(id: String, on pc: String) {
        guard !id.isEmpty else { return }
        // Not before the user connects to that PC, or Windows is back, and has listed what is open.
        guard phase == .connected, let window = focused ?? appWindows.first else { return pendingApp = (id, pc) }
        guard pc == settings?.destination else { return }
        guard !isDesktop else {
            problem = Problem(title: "The notification is from a Windows app", message: "Switch to Windows apps to open it.")
            return
        }
        if let open = apps.first(where: { windows[$0.id]?.appID?.caseInsensitiveCompare(id) == .orderedSame }) {
            let shown = appWindows.first { $0.windowID == open.id }
            show(open.id, in: shown ?? window)
        } else if InstalledApp.isPackaged(id) || InstalledApp.builtInPrograms[id.lowercased()] != nil
            || installed?.apps.contains(where: { $0.id.lowercased() == id.lowercased() }) == true {
            launch(InstalledApp.program(forAppID: id), in: window)
        } else if installed?.answered == false {
            // The list says how to start it.
            pendingApp = (id, pc)
        }
    }

    /// Leaves the programs running on the PC.
    func disconnect() {
        finish(nil)
    }

    private func finish(_ problem: Problem?) {
        stopPresenting()
        // Also one that could not start, as its sound did before it.
        let hadSession = settings != nil
        if let settings { unsaved = settings.tunnel?.pendingPairing.map { (settings.host, settings.username, $0) } }
        pasteboard = nil
        endCommands()
        installed = nil
        if hadSession {
            // One from before can wait for the connection that starts now.
            pendingApp = nil
            sharing?.invalidate()
            sharing = nil
            // Whether or not the next connection shares the screen. First, as the session can
            // take a while to close, and iOS goes on with the broadcast until this.
            kafes_screen_clear(true)
        }
        settings = nil
        authorization = nil
        closeSession()
        phase = .disconnected
        UIApplication.shared.isIdleTimerDisabled = false
        if hadSession {
            AudioSession.stop()
            files.connectionLost()
            files.watch(false)
        }
        sharedFolder?.stopAccessingSecurityScopedResource()
        sharedFolder = nil
        if let problem { self.problem = problem }
    }

    private func endCommands() {
        notifications?.close()
        notifications = nil
        powerShell = nil
    }

    private func closeSession() {
        session?.close(waits: phase == .connected)
        session = nil
        for pane in appWindows where pane.parent != nil { remove(pane) }
        resizing?.cancel()
        forgetFingers()
        // Switching modes can reuse the canvas, but not its held keys or gestures.
        for canvas in canvases.allObjects { canvas.releaseInput() }
        windows.removeAll()
        stacking.removeAll()
        launches.removeAll()
        gone.removeAll()
        returned.removeAll()
        unanswered.removeAll()
        openedPaths.removeAll()
        apps.removeAll()
        (active, lastActive, moving, textArea, cursor) = (nil, nil, nil, nil, .standard)
        held.removeAll()
        for window in appWindows { window.reset() }
        updateCanvases()
    }

    /// Windows cannot change this while connected.
    func switchMode() {
        guard let window = focused ?? appWindows.first else { return }
        reconnect(from: window) { [defaults] settings in
            settings.mode.toggle()
            // The desktop shows its own.
            settings.choices.notifications = defaults.bool(forKey: "windowsNotifications")
        }
    }

    /// Nor most of these.
    func reconnect(with choices: Choices, from window: AppWindow) {
        reconnect(from: window) { $0.choices = choices }
    }

    private func reconnect(from window: AppWindow, _ change: (inout ConnectionSettings) -> Void) {
        guard var settings else { return }
        // Keep the connection, as another one could not start.
        guard authorization?.isCurrent != false else {
            problem = Problem(title: "Sign in again to reconnect",
                              message: "The sign-in to \(settings.host) expired. Disconnect, then connect again.")
            return
        }
        change(&settings)
        connect(settings, authorization: authorization, from: window)
    }

    func extras(host: String, tailcat: Bool) -> Choices.Extras {
        extras[Self.extrasKey(host, tailcat)] ?? .init()
    }

    func setExtras(_ value: Choices.Extras, host: String, tailcat: Bool) {
        extras[Self.extrasKey(host, tailcat)] = value
    }

    /// The same name can lead to another PC through Tailcat. No name has a line break.
    private static func extrasKey(_ host: String, _ tailcat: Bool) -> String {
        (tailcat ? "tailcat\n" : "direct\n") + host.lowercased()
    }

    /// Accepts the certificate the user was asked about.
    func trust(_ certificate: String, settings: ConnectionSettings, from window: AppWindow) {
        ServerTrustStore(defaults: defaults).remember(.fingerprint(certificate), host: settings.host)
        connect(settings, from: window)
    }

    /// With a user name, only if it was for that one.
    func unsavedPairing(for host: String, username: String? = nil) -> String? {
        guard let unsaved, unsaved.host.lowercased() == host.lowercased(),
              username == nil || unsaved.username.lowercased() == username?.lowercased() else { return nil }
        return unsaved.pairing
    }

    func forget(_ pc: SavedPC) {
        do { try WorkAccount.forget(pc, defaults: defaults) } catch {
            // Keep the PC while its sign-in is still there, to try again.
            problem = Problem(title: "Could not remove \(pc.host)", message: error.localizedDescription)
            return
        }
        pc.remove(from: defaults)
        AppPair.forget(pc, defaults: defaults)
        // Tries again later if the Keychain is locked. Until then, the password is not used.
        Keychain.reconcileSavedAccounts(defaults: defaults, forgetting: pc.account)
        savedPCs = SavedPC.all(in: defaults)
        // Another PC can get this name later. Another user of this one goes on with what it gets.
        if !savedPCs.contains(where: { $0.host.lowercased() == pc.host.lowercased() }) {
            Choices.forget(host: pc.host, defaults: defaults)
            for tailcat in [false, true] { setExtras(.init(), host: pc.host, tailcat: tailcat) }
        }
        RecentApp.updateMenu(defaults: defaults)
    }

    // MARK: Background

    /// iOS suspends the app soon after it leaves the screen, except during a call or other
    /// sound. Ask for the time it takes to look something up in another app and come back.
    func enteredBackground() {
        stopPresenting()
        PictureRenderer.isInBackground = true
        releasePictures()
        // Also for a connection that starts while iOS asks for the microphone.
        isHidden = true
        guard session != nil else { return }
        releaseInput()
        session?.setVisible(false)
        guard background == .invalid else { return }
        background = UIApplication.shared.beginBackgroundTask(withName: "Windows connection") { [weak self] in
            MainActor.assumeIsolated { self?.willSuspend() }
        }
    }

    func willSuspend() {
        wasSuspended = true
        // Some can have arrived since.
        releasePictures()
        endBackgroundTask()
    }

    /// A suspended app should not hold the memory of the decoder.
    private func releasePictures() {
        for window in windows.values { window.surface?.settlePictures() }
    }

    func becameActive() {
        PictureRenderer.isInBackground = false
        Keychain.reconcileSavedAccounts(defaults: defaults)
        kafes_screen_clear(false)
        endBackgroundTask()
        if isHidden { session?.setVisible(true) }
        isHidden = false
        // The network can look the same after a suspension that the connection did not survive.
        session?.networkChanged(online: network.currentPath.status != .unsatisfied)
    }

    private func endBackgroundTask() {
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }

    // MARK: App windows

    var canOpenWindow: Bool {
        !isDesktop && appWindows.filter { $0.parent == nil }.count < Columns.most
    }

    /// A new scene takes over the companion itself. Launches, file opens, timeouts
    /// and focus all refer to this object, even before Windows gives it an ID.
    func add(_ window: AppWindow) -> AppWindow {
        guard !appWindows.contains(where: { $0 === window }) else { return window }
        if window.parent == nil, let pane = appWindows.first(where: { $0.parent != nil }) {
            pane.canvas?.releaseInput()
            objectWillChange.send()
            pane.parent?.companion = nil
            pane.parent = nil
            pane.whole = window.whole
            return pane
        }
        appWindows.append(window)
        // The connection may have outlasted its last scene while the first program was waiting.
        if appWindows.count == 1, phase == .connected {
            openStartProgram()
        }
        if phase == .interrupted, session == nil {
            startAgain()
            return window
        }
        // A new app window takes a Windows app that no other shows.
        if window.windowID == nil { window.windowID = nextApp() }
        // It can need the other column, also with the size of the one before.
        if !isDesktop { followSizes() }
        arrange()
        // A tap on a notification can come first.
        if phase == .connected { openPendingApp() }
        return window
    }

    @discardableResult
    func split(_ window: AppWindow) -> AppWindow? {
        let primary = window.primary
        guard !isDesktop, phase == .connected, appWindows.contains(where: { $0 === primary }) else { return nil }
        primary.expanded = false
        if let other = primary.companion { return window === primary ? other : primary }
        guard appWindows.count < Columns.most else { return nil }
        let pane = AppWindow()
        pane.parent = primary
        pane.size = primary.size
        primary.companion = pane
        return add(pane)
    }

    func swapPanes(in window: AppWindow) {
        let left = window.primary
        guard let right = left.companion, !left.isLaunching, !right.isLaunching else { return }
        left.canvas?.releaseInput()
        right.canvas?.releaseInput()
        (left.windowID, right.windowID) = (right.windowID, left.windowID)
        (left.restoring, right.restoring) = (right.restoring, left.restoring)
        (left.lost, right.lost) = (right.lost, left.lost)
        focus(window === left ? right : left)
        arrange()
    }

    /// The last attempt to reconnect can have failed while there was no app window to size a new
    /// session for. The size of one can come after it, and Windows takes no empty desktop.
    private func startAgain() {
        guard !isDesktop || (desktopWindow?.size.width ?? 0) > 0 else { return }
        start()
    }

    func remove(_ window: AppWindow) {
        if let pane = window.companion { remove(pane) }
        window.parent?.companion = nil
        window.canvas?.releaseInput()
        appWindows.removeAll { $0 === window }
        // SwiftUI can bring it back after another window took its app.
        window.reset()
        if focused === window { focused = appWindows.first }
        if holder === window, !held.isEmpty { releaseInput() }
        // Also those whose window came: it can turn out to be for another one, which still waits.
        for launch in launches + windows.values.compactMap(\.launch) where launch.window === window { launch.window = focused }
        // Another one may show the desktop now.
        followSizes()
        arrange()
    }

    func resize(_ window: AppWindow, to size: PixelSize) {
        guard window.size != size else { return }
        window.size = size
        if phase == .interrupted, session == nil { return startAgain() }
        guard session != nil else { return }
        // Follow a window that is dragged larger, or a display that unfolds, once it stops.
        resizing?.cancel()
        resizing = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            self?.followSizes()
        }
    }

    private func followSizes() {
        guard phase == .connected, let settings else { return }
        let wanted: PixelSize
        if isDesktop {
            guard let window = desktopWindow else { return }
            wanted = window.size
        } else {
            for window in appWindows { fitColumns(for: window, settings) }
            columns.fit(windows: appWindows.count)
            wanted = columns.desktop
            arrange()
        }
        // The PC may choose another size. Ask once for each.
        guard let asked = requestedDesktop, wanted != asked,
              isDesktop || !isLimited || wanted.width < asked.width || wanted.height < asked.height else { return }
        let wait = settled.timeIntervalSinceNow
        guard isDesktop || wait <= 0 else {
            resizing?.cancel()
            resizing = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(wait * 1e9))
                guard !Task.isCancelled else { return }
                self?.followSizes()
            }
            return
        }
        requestedDesktop = wanted
        _ = session?.resizeDesktop(wanted, scalePercent: settings.choices.scalePercent)
    }

    /// Only one app window can decide the size of the desktop.
    var desktopWindow: AppWindow? { appWindows.first }

    func focus(_ window: AppWindow) {
        guard focused !== window else { return }
        focused = window
        updateWorkArea()
    }

    /// Lets a window that is maximized fill the column of the app window in use.
    private func updateWorkArea() {
        guard let session, phase == .connected, !isDesktop, let window = focused ?? appWindows.first else { return }
        let area = area(of: window.windowID.flatMap { windows[$0] }, in: slot(of: window))
        guard area != workArea else { return }
        workArea = area
        session.setWorkArea(KafesRect(area))
    }

    func slot(of window: AppWindow) -> CGRect {
        let slot = columns.slot(appWindows.firstIndex { $0 === window } ?? 0, size: window.size)
        // The desktop can still be without the other column, or a PC gave less than both.
        let all = desktop.rect.cgRect
        return (slot.maxX <= all.maxX ? slot : columns.slot(0, size: window.size)).intersection(all)
    }

    /// What a Windows app gets to fill `slot`. One that does not get as small is shown smaller, so
    /// it needs more of the other side.
    private func area(of window: RemoteWindow?, in slot: CGRect) -> CGRect {
        guard let excess = window?.excess, excess.slot == slot.size else { return slot }
        return CGRect(x: slot.minX, y: slot.minY, width: min(columns.side, (slot.width * excess.factor).rounded()),
                      height: min(columns.side, (slot.height * excess.factor).rounded())).intersection(desktop.rect.cgRect)
    }

    // MARK: Windows apps

    /// Under the name that the PC has for it.
    func program(_ id: String) -> Program {
        if AppPair.isPair(id), let pc = settings?.persistentPC,
           let pair = AppPair.find(id, on: pc, defaults: defaults) { return pair.program }
        let program = Program.named(id)
        return program.listed(in: installed?.apps ?? []) ?? program
    }

    func icon(for id: UInt32) -> String {
        guard let app = windows[id]?.appID else { return "macwindow" }
        return Program.builtIn.first { Program.isSame($0.id, as: app) }?.symbol ?? "macwindow"
    }

    /// Returns whether Windows was asked for it.
    @discardableResult
    func launch(_ program: String, in window: AppWindow) -> Bool {
        guard let session, phase == .connected, !isDesktop else { return false }
        focus(window)
        (window.opening, window.lost) = (nil, nil)
        let target = WindowsLaunch(program)
        guard session.launch(target) else {
            problem = Problem(title: "Could not open \(self.program(program).title)", message: "The connection is busy. Try again.")
            return false
        }
        powerShell?.userLaunched(target.program)
        track(Launch(target.program, .app(program), in: window))
        remember(program)
        return true
    }

    /// Shows a program that is open already, or starts it.
    @discardableResult
    func open(_ program: String, in window: AppWindow) -> Bool {
        if AppPair.isPair(program) {
            guard let pc = settings?.persistentPC, let pair = AppPair.find(program, on: pc, defaults: defaults) else { return false }
            return openPair(pair, in: window)
        }
        let open = apps.first { windows[$0.id]?.appID.map { Program.isSame(program, as: $0) } == true }
        guard let open, phase == .connected, !isDesktop else { return launch(program, in: window) }
        show(open.id, in: window)
        remember(program)
        return true
    }

    func openPair(_ pair: AppPair, in window: AppWindow) -> Bool {
        let primary = window.primary
        guard let other = split(primary) ?? appWindows.first(where: { $0 !== primary }) else { return false }
        let first = openExpected(pair.first, in: primary)
        let second = openExpected(pair.second, in: other)
        focus(primary)
        return first && second
    }

    /// Shows that this one comes, before Windows can be asked for it.
    func expect(_ program: String, in window: AppWindow) {
        window.opening = self.program(program)
    }

    /// Opens what the user connected for, and shows nothing else until it is there.
    @discardableResult
    func openExpected(_ program: String, in window: AppWindow) -> Bool {
        window.opening = nil
        guard open(program, in: window) else { return false }
        if AppPair.isPair(program) { return true }
        guard launches.contains(where: { $0.window === window }) else { return true }
        expect(program, in: window)
        Task { [weak self, weak window] in
            // Not every window can be told by its program. Do not cover one for long.
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            while let self, let window, window.opening?.id == Program.named(program).id {
                if window.windowID != nil || !launches.contains(where: { $0.window === window }) { return window.opening = nil }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        return true
    }

    /// Goes to the list of apps instead. What Windows starts already still comes.
    func stopWaiting(in window: AppWindow) {
        settings?.startup = nil
        showLauncher(in: window)
    }

    /// For the menu of the icon on the Home Screen.
    private func remember(_ program: String) {
        // A pending startup program would open over the user's choice.
        settings?.startup = nil
        guard let settings, !settings.insecure else { return }
        RecentApp.add(self.program(program), on: settings.pc, defaults: defaults)
    }

    /// Lets the start screen of `window` connect, with whatever it takes to sign in. Returns once it is done with that.
    func connectFromStartScreen(to pc: SavedPC, opensApp: Bool, in window: AppWindow) async throws {
        let request = ConnectRequest(pc: pc, opensApp: opensApp, window: window)
        self.request = request
        defer { if self.request === request { self.request = nil } }
        // The user can leave the page of the sign-in open.
        let deadline = Date(timeIntervalSinceNow: 300)
        while request.state != .finished {
            guard Date() < deadline else { throw SessionError(message: "Kafes is still signing in to \(pc.host).") }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        guard phase != .disconnected else {
            throw SessionError(message: problem?.message ?? "Kafes did not connect to \(pc.host). Sign in there first.")
        }
    }

    /// Goes straight to the app that the user connects for. Only once, but an interruption
    /// before that does not count.
    private func openStartProgram() {
        guard waitingFiles.isEmpty else { return openWaitingFiles() }
        guard let startup = settings?.startup, !isDesktop, let window = focused ?? appWindows.first else { return }
        window.isLaunching = true
        if case let .requested(program) = startup { expect(program, in: window) }
        // Windows may still be listing what is open from before.
        Task { [weak self, weak session] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            // Another connection, maybe to another PC, has a program of its own.
            guard let self, let session, self.session === session else { return }
            window.isLaunching = launches.contains { $0.window === window }
            window.opening = nil
            guard phase == .connected, settings?.startup == startup,
                  let target = appWindows.contains(where: { $0 === window }) ? window : focused else { return }
            settings?.startup = nil
            // The user can have chosen another one by now.
            guard launches.isEmpty else { return }
            switch startup {
            case let .requested(program): openExpected(program, in: target)
            case let .automatic(program): if apps.isEmpty { launch(program, in: target) }
            }
        }
    }

    // MARK: Files

    /// Opens files with the programs that Windows uses for them, now or once connected.
    func open(_ urls: [URL], in window: AppWindow) {
        guard !urls.isEmpty else { return }
        if isDesktop, phase != .disconnected {
            problem = Problem(title: "Files open in Windows apps", message: "Switch to Windows apps, then open the file again.")
            return
        }
        waitingFiles += urls.map { Self.changeable($0) }
        focused = window
        if phase == .connected { openWaitingFiles() }
    }

    /// iOS puts files that other apps copy to this one, such as from Mail, where it can read and
    /// delete them but not change them. So they move to the folder of Kafes in the Files app.
    static func changeable(_ url: URL, documents: URL = .documentsDirectory) -> URL {
        guard url.deletingLastPathComponent().resolvingSymlinksInPath().path
            == documents.appendingPathComponent("Inbox").resolvingSymlinksInPath().path else { return url }
        let (name, suffix) = (url.deletingPathExtension().lastPathComponent, url.pathExtension)
        for number in 1...1000 {
            var target = documents.appendingPathComponent(number == 1 ? name : "\(name) \(number)")
            if !suffix.isEmpty { target.appendPathExtension(suffix) }
            do {
                try FileManager.default.moveItem(at: url, to: target)
                return target
            } catch CocoaError.fileWriteFileExists {
            } catch { break }
        }
        return url
    }

    private func openWaitingFiles() {
        guard !waitingFiles.isEmpty, let settings, let session, let window = focused ?? appWindows.first, !isDesktop else { return }
        let urls = waitingFiles
        waitingFiles = []
        // They are what the user wants now, also if the program was about to start.
        self.settings?.startup = nil
        window.opening = nil
        window.isLaunching = true
        files.open(urls, account: settings.filesKey) { [weak self, weak session] paths in
            guard let self else { return }
            guard let session, self.session === session else {
                let names = urls.map(\.lastPathComponent).formatted()
                self.later(Problem(title: "Could not open “\(names)”", message: "The connection ended first. Open it again."))
                return
            }
            // Another program can still be on its way.
            window.isLaunching = self.launches.contains { $0.window === window }
            // The app window can be closed by now.
            guard let window = self.appWindows.contains(where: { $0 === window }) ? window : self.focused ?? self.appWindows.first else {
                let names = urls.map(\.lastPathComponent).formatted()
                self.later(Problem(title: "Could not open “\(names)”", message: "The window closed first. Open it again."))
                return
            }
            for (url, path) in zip(urls, paths) {
                switch path {
                case let .success(path):
                    // Explorer hands the file to its program. The path cannot hold a quote.
                    guard session.launch(.executable("explorer.exe", arguments: "\"\(path)\"")) else {
                        self.later(Problem(title: "Could not open “\(url.lastPathComponent)”", message: "The connection is busy. Try again."))
                        continue
                    }
                    let name = OpenedFiles.windowsName(url.lastPathComponent)
                    let others = self.openedPaths.insert(path).inserted
                        ? Set(self.windows.values.filter { Self.title($0.info.title, names: name) }.map(\.info.id)) : []
                    self.track(Launch("explorer.exe", .file(url.lastPathComponent, excluding: others), in: window))
                case let .failure(error):
                    self.later(Problem(title: "Could not open “\(url.lastPathComponent)”", message: error.localizedDescription))
                }
            }
            // One that is open already changes nothing in Windows.
            self.windowsChanged()
        }
    }

    private func report(_ problem: OpenedFiles.Problem) {
        switch problem {
        case let .conflict(name, copy):
            later(Problem(
                title: "“\(name)” also changed on this device",
                message: "Kafes saved the Windows version as “\(copy.lastPathComponent)” in its folder in the Files app. Further changes go there."
            ))
        case let .notSaved(name, _, reason):
            later(Problem(
                title: "Could not save the changes from Windows to “\(name)”",
                message: "\(reason)\n\nKafes keeps the Windows version until the next change saves."
            ))
        case let .unfinished(name, copy):
            let isReachable = copy.deletingLastPathComponent().lastPathComponent == "Documents"
            later(Problem(
                title: "Windows did not finish saving “\(name)”",
                message: "The connection ended first. The file is as it was before. "
                    + (isReachable ? "What Windows had written is in “\(copy.lastPathComponent)”, in the folder of Kafes in the Files app."
                        : "Kafes keeps what Windows had written.")
            ))
        }
    }

    func printingFailed(_ reason: String) {
        later(Problem(title: "Could not print a document from Windows", message: "\(reason) Print it again in Windows."))
    }

    private func later(_ problem: Problem) {
        laterProblems.append(problem)
        showNextProblem()
    }

    private func showNextProblem() {
        guard problem == nil, !laterProblems.isEmpty else { return }
        Task { [weak self] in
            // SwiftUI shows no alert while it takes another one away.
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard let self, problem == nil, !laterProblems.isEmpty else { return }
            problem = laterProblems.removeFirst()
        }
    }

    private func track(_ launch: Launch) {
        launches.append(launch)
        unanswered.append(launch)
        launch.window?.isLaunching = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            launch.hasFailed = true
            self?.end(launch)
        }
    }

    /// A program can have one window only, such as Teams. When it is open already, no other comes.
    private func showOpen(_ launch: Launch) {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, launches.contains(where: { $0 === launch }), let window = launch.window,
                  let open = apps.first(where: { self.windows[$0.id].map(launch.isFor) == true }) else { return }
            end(launch)
            if window.windowID != open.id { show(open.id, in: window) }
        }
    }

    private func launchResult(_ program: String, failure: String?) {
        if powerShell?.completed(program, failure: failure) == true { return }
        let index = unanswered.firstIndex { $0.program.caseInsensitiveCompare(program) == .orderedSame }
        let launch = unanswered.isEmpty ? nil : unanswered.remove(at: index ?? 0)
        guard let failure else {
            if let launch { showOpen(launch) }
            return
        }
        if let launch {
            launch.hasFailed = true
            end(launch)
        }
        // Each of several files gets its message.
        let name = switch launch?.target {
        case let .file(file, _): "“\(file)”"
        case let .app(app): self.program(app).title
        case nil: self.program(program).title
        }
        later(Problem(title: "Could not open \(name)", message: failure))
    }

    private func end(_ launch: Launch) {
        // Its time also runs out if its window came long ago. Nothing changes then.
        let isPending = launches.contains { $0 === launch }
        launches.removeAll { $0 === launch || $0.window == nil }
        guard let window = launch.window else { return }
        let isLaunching = launches.contains { $0.window === window }
        if window.isLaunching != isLaunching { window.isLaunching = isLaunching }
        if launch.hasFailed, isPending { window.opening = nil }
    }

    func show(_ id: UInt32, in window: AppWindow) {
        guard let app = windows[id] else { return }
        // Two app windows cannot show the same one, so they swap.
        appWindows.first { $0.windowID == id && $0 !== window }?.windowID = window.windowID
        window.windowID = id
        (window.opening, window.lost) = (nil, nil)
        app.restores = 0
        window.restoring = app.info.isMinimized ? id : nil
        if app.info.isMinimized { session?.send(.restore(id)) }
        focus(window)
        activate(window)
        arrange()
    }

    /// Goes back to the list of programs, and leaves the Windows app open.
    func showLauncher(in window: AppWindow) {
        window.windowID = nil
        window.restoring = nil
        (window.opening, window.lost) = (nil, nil)
        updateCanvases()
    }

    func closeApp(in window: AppWindow) {
        if let id = window.windowID { session?.send(.close(id)) }
    }

    /// Follows owners from a menu or dialog to its Windows app.
    private func root(of id: UInt32) -> UInt32 {
        var id = id
        // A server could report a cycle.
        for _ in 0..<16 {
            guard let owner = windows[id]?.info.ownerID, owner != 0, windows[owner] != nil else { break }
            id = owner
        }
        return id
    }

    private func isApp(_ window: RemoteWindow) -> Bool {
        let info = window.info
        return !window.isHeld && !info.isTransient && (info.visible != nil || info.isMinimized) && !info.title.isEmpty && root(of: info.id) == info.id
    }

    private func nextApp() -> UInt32? {
        let shown = Set(appWindows.compactMap(\.windowID))
        return apps.first { !shown.contains($0.id) && !$0.isMinimized }?.id
    }

    /// Windows gives the keyboard to its active window, which another app window may show.
    private func activate(_ window: AppWindow) {
        guard let id = window.windowID, active.map(root(of:)) != id else { return }
        // A dialog has the focus of the app that it blocks.
        let target = stacking.first { root(of: $0) == id && windows[$0]?.info.isTransient == false } ?? id
        active = target
        session?.send(.activateWindow(id: target, active: true))
    }

    /// Whether a title such as "*Notes.txt - Notepad" or "Notes - Word" is that of `file`.
    static func title(_ title: String, names file: String) -> Bool {
        let title = title.drop { "*● ".contains($0) }.lowercased()
        return [file, (file as NSString).deletingPathExtension].map { $0.lowercased() }.contains { name in
            title == name || [" - ", " – ", " — "].contains { title.hasPrefix(name + $0) }
        }
    }

    private func windowsChanged() {
        let order = Dictionary(stacking.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let open = windows.values.filter { $0.info.id != 0 && isApp($0) }.map(\.info).sorted {
            (order[$0.id] ?? .max, $0.id) < (order[$1.id] ?? .max, $1.id)
        }
        let known = Set(apps.filter { !$0.isMinimized }.map(\.id))
        if open != apps { apps = open }
        for window in appWindows {
            // What was closed or minimized makes room for what is behind it.
            guard let id = window.windowID else { continue }
            let app = open.first { $0.id == id }
            if app?.isMinimized == false { window.restoring = nil }
            if app == nil || app?.isMinimized == true && window.restoring != id { window.windowID = nextApp() }
        }
        // A program can open a file in a window that it has already, such as Notepad in another tab.
        for launch in launches {
            guard case let .file(file, others) = launch.target, let window = launch.window,
                  let app = open.first(where: { !others.contains($0.id) && Self.title($0.title, names: OpenedFiles.windowsName(file)) })
            else { continue }
            end(launch)
            // Also if another app window shows it: the user is looking at this one.
            if window.windowID != app.id { show(app.id, in: window) }
        }
        var taken: [RemoteWindow] = []
        for app in open where !app.isMinimized && !known.contains(app.id)
            && !appWindows.contains(where: { $0.windowID == app.id }) {
            guard !returned.contains(app.id) else {
                // Not a new one, so it goes where it was, or stands in for one that is not back yet.
                let place = appWindows.first { $0.hasJustLost && $0.lost?.id == app.id }
                    ?? appWindows.first { $0.windowID == nil && $0.hasJustLost }
                place?.windowID = app.id
                if place?.lost?.id == app.id { place?.lost = nil }
                continue
            }
            let launch = launches.first { $0.window != nil }
            let target = launch?.window ?? appWindows.first { $0.windowID == nil } ?? focused ?? appWindows.first
            target?.windowID = app.id
            target?.lost = nil
            if let launch, let window = windows[app.id] {
                window.launch = launch
                end(launch)
                taken.append(window)
            }
        }
        returned.subtract(open.map(\.id))
        // The ID can have come before the title.
        taken.forEach(settle)
        endOpening()
        arrange()
    }

    /// Once the app that the user connected for is there.
    private func endOpening() {
        for window in appWindows {
            guard let program = window.opening, let appID = window.windowID.flatMap({ windows[$0]?.appID }),
                  Program.isSame(program.id, as: appID) else { continue }
            window.opening = nil
        }
    }

    /// Windows also takes windows off its list to list them again.
    private func forget(_ id: UInt32) {
        if presenting?.info.id == id { stopPresenting() }
        stacking.removeAll { $0 == id }
        if active == id { active = nil }
        if lastActive == id { lastActive = nil }
        if moving?.id == id { moving = nil }
        guard let window = windows.removeValue(forKey: id) else { return }
        let now = Date()
        gone = gone.filter { $0.value.since.timeIntervalSince(now) > -5 }
        // It gets a new picture.
        window.surface = nil
        gone[id] = (window, now)
        returned.remove(id)
        // The next one is only there because the first went, and can go as well.
        for appWindow in appWindows where appWindow.windowID == id && !appWindow.hasJustLost { appWindow.lost = (id, now) }
    }

    /// The window with this number from a moment ago, if Windows only lists it again.
    private func comeBack(_ id: UInt32) -> RemoteWindow? {
        guard let (window, since) = gone.removeValue(forKey: id), since.timeIntervalSinceNow > -5 else { return nil }
        window.isStale = true
        window.forgetPlace()
        returned.insert(id)
        windows[id] = window
        return window
    }

    /// Windows says which app a window belongs to only once the window is there. If it was for
    /// another launch than the one it was taken for, they change places, whether the other one
    /// still waits or got the wrong window as well. A window that the user has put elsewhere since
    /// stays there.
    private func settle(_ window: RemoteWindow) {
        guard let taken = window.launch, !taken.isFor(window) else { return }
        let id = window.info.id
        if let index = launches.firstIndex(where: { $0.isFor(window) }), let target = launches[index].window {
            let right = launches[index]
            if taken.hasFailed { launches.remove(at: index) } else { launches[index] = taken }
            window.launch = right
            let holder = appWindows.first { $0.windowID == id }
            if holder == nil || holder === taken.window {
                holder?.windowID = nil
                target.windowID = id
            }
            if !taken.hasFailed { taken.window?.isLaunching = true }
            end(right)
        } else if let other = windows.values.first(where: { $0 !== window && $0.launch?.isFor(window) == true && $0.launch?.isFor($0) == false }) {
            let right = other.launch
            (window.launch, other.launch) = (right, taken)
            if let first = taken.window, let second = right?.window, first.windowID == id, second.windowID == other.info.id {
                (first.windowID, second.windowID) = (other.info.id, id)
            }
        } else {
            return
        }
        arrange()
    }

    /// Asks Windows to put each app in the column of the app window that shows it.
    private func arrange() {
        defer { updateCanvases() }
        guard let session, phase == .connected, !isDesktop else { return }
        updateWorkArea()
        for appWindow in appWindows {
            guard let id = appWindow.windowID, let window = windows[id], !window.isStale else { continue }
            let slot = slot(of: appWindow)
            place(window, in: slot, session)
            let area = area(of: window, in: slot)
            for dialog in windows.values where dialog !== window && !dialog.info.isTransient && root(of: dialog.info.id) == id {
                let frame = dialog.info.frame.cgRect
                // Once for each column, so that the user can move it afterwards.
                guard dialog.info.visible != nil, !dialog.isStale else { continue }
                guard dialog.slot != area else {
                    keepSize(of: dialog, session)
                    continue
                }
                dialog.slot = area
                if !area.contains(frame) { move(dialog, to: centered(frame.size, in: area), session) }
            }
        }
    }

    private func place(_ window: RemoteWindow, in slot: CGRect, _ session: RemoteSession) {
        let info = window.info
        guard info.visible != nil, moving?.id != info.id else { return }
        if window.slot != slot {
            window.forgetPlace()
            window.slot = slot
        }
        if info.isMaximized {
            // One that fills the column is fine.
            let frame = info.frame.cgRect
            let area = area(of: window, in: slot)
            guard !fills(area, frame) || abs(frame.midX - area.midX) > 32,
                  window.placement != .restoring, window.restores < 3 else { return }
            window.placement = .restoring
            window.restores += 1
            session.send(.restore(info.id))
            return
        }
        // Windows without a sizing border keep their size. Once for each column, as they can
        // answer each move with another size.
        if !info.canResize, case .requested = window.placement { return keepSize(of: window, session) }
        let target = info.canResize ? KafesRect(area(of: window, in: slot)) : KafesRect(centered(info.frame.cgRect.size, in: slot))
        guard window.placement != .requested(target) else { return }
        window.placement = .requested(target)
        guard info.frame != target else { return }
        move(window, to: target.cgRect, session)
        if info.canResize, target == KafesRect(slot) { measure(window, in: slot) }
    }

    /// Finds out whether a window that was asked to fill `slot` stays larger.
    private func measure(_ window: RemoteWindow, in slot: CGRect) {
        let (id, before) = (window.info.id, window.info.frame)
        Task { [weak self] in
            // Windows answers in steps, and not at all if nothing changes.
            for seconds in [1, 2] as [UInt64] {
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                if window.info.frame != before { break }
            }
            guard let self, windows[id] === window, window.slot == slot, window.placement == .requested(KafesRect(slot)),
                  !window.isStale, window.info.visible != nil, !window.info.isMaximized, moving?.id != id else { return }
            let frame = window.info.frame.cgRect
            guard frame.width > slot.width + 64 || frame.height > slot.height + 64 else { return }
            window.excess = (slot.size, max(frame.width / slot.width, frame.height / slot.height))
            window.placement = .idle
            arrange()
        }
    }

    /// One that is larger starts at the top left corner.
    private func centered(_ size: CGSize, in slot: CGRect) -> CGRect {
        CGRect(x: slot.minX + max(0, (slot.width - size.width) / 2), y: slot.minY + max(0, (slot.height - size.height) / 2),
               width: size.width, height: size.height)
    }

    private func move(_ window: RemoteWindow, to frame: CGRect, _ session: RemoteSession) {
        guard !window.info.canResize else { return session.send(.move(id: window.info.id, frame: KafesRect(frame))) }
        window.expected = (frame.size, Date())
        // Windows has it at both sides and at the bottom.
        session.send(.move(id: window.info.id, frame: KafesRect(CGRect(
            x: frame.minX - window.border.width / 2, y: frame.minY,
            width: frame.width + window.border.width, height: frame.height + window.border.height
        ))))
    }

    /// Gives a window back what the first move took off its size.
    private func keepSize(of window: RemoteWindow, _ session: RemoteSession) {
        let frame = window.info.frame.cgRect
        guard let expected = window.expected, frame.size != expected.size, moving?.id != window.info.id else { return }
        window.expected = nil
        let lost = CGSize(width: expected.size.width - frame.width, height: expected.size.height - frame.height)
        // Its program can change the size, too.
        guard window.border == .zero, expected.since.timeIntervalSinceNow > -5,
              (0...64).contains(lost.width), (0...64).contains(lost.height) else { return }
        window.border = lost
        move(window, to: CGRect(origin: CGPoint(x: frame.minX - lost.width / 2, y: frame.minY), size: expected.size), session)
    }

    /// What `appWindow` draws, from back to front, and the part of the desktop it covers.
    /// Menus and dialogs can reach further, which `reach` includes.
    func picture(for appWindow: AppWindow) -> (windows: [RemoteWindow], source: CGRect, reach: CGRect) {
        if isDesktop {
            guard appWindow === desktopWindow, let window = windows[0], let surface = window.surface else { return ([], .zero, .zero) }
            let source = CGRect(x: 0, y: 0, width: surface.width, height: surface.height)
            return ([window], source, source)
        }
        guard let id = appWindow.windowID, let app = windows[id] else { return ([], .zero, .zero) }
        let slot = area(of: app, in: slot(of: appWindow))
        var order: [UInt32: Int] = [:]
        for (index, id) in stacking.enumerated() { order[id] = index }
        let shown = windows.values.filter { window in
            guard let visible = window.info.visible, window.surface != nil, !window.isHeld else { return false }
            // Windows closes menus and tooltips when it loses the connection.
            if window.isStale, window.info.isTransient { return false }
            if root(of: window.info.id) == id { return true }
            // Menus and tooltips that name no owner belong to where they are.
            return root(of: window.info.id) == window.info.id && !isApp(window) && slot.intersects(visible.cgRect)
        }.sorted {
            // Windows reports a new window before its place in the order, which is the top.
            let (a, b) = (order[$0.info.id] ?? -1, order[$1.info.id] ?? -1)
            return a == b ? $0.info.id < $1.info.id : a > b
        }
        // An app that did not take the size of its column is shown whole.
        let frame = app.info.frame.cgRect
        let source = fills(slot, frame) ? frame : slot.union(frame)
        // Also a menu that names no owner, or the rest of it would stay out of view.
        let open = shown.filter { $0.info.isTransient || root(of: $0.info.id) == id }.compactMap { $0.info.visible?.cgRect }
        return (shown, source, open.reduce(source) { $0.union($1) })
    }

    /// Whether a window has the size of its column, give or take the borders.
    private func fills(_ slot: CGRect, _ frame: CGRect) -> Bool {
        abs(frame.width - slot.width) < 64 && abs(frame.height - slot.height) < 64
    }

    // MARK: Canvases

    func register(_ canvas: RemoteCanvas) {
        canvases.add(canvas)
    }

    private func updateCanvases() {
        for canvas in canvases.allObjects { canvas.setNeedsFrame() }
    }

    // MARK: Events

    private func connected() {
        phase = .connected
        wasSuspended = false
        // A new connection sends pictures, also when it was made in the background.
        if isHidden { session?.setVisible(false) }
        remember()
        // The PC gives less if it has a limit.
        if !isDesktop { (requestedDesktop, isLimited) = (firstDesktop, desktop.isSmaller(than: firstDesktop)) }
        settled = Date(timeIntervalSinceNow: Self.settling)
        followSizes()
        arrange()
        if !isDesktop { files.watch(true) }
        openPendingApp()
        if isDesktop, !waitingFiles.isEmpty {
            // They stay for the next connection.
            problem = Problem(title: "Files open in Windows apps", message: "Switch to Windows apps to open what is waiting.")
        }
        openStartProgram()
    }

    private func interrupted() {
        stopPresenting()
        // Every attempt reports this. Launches made in between are still to come.
        if phase != .interrupted { unanswered.removeAll() }
        phase = .interrupted
        kafes_screen_invite(false)
        files.connectionLost()
        powerShell?.connectionLost()
        notifications?.connectionLost()
        installed?.connectionLost()
        forgetFingers()
        // What is let go meanwhile must not stay held in Windows.
        for canvas in canvases.allObjects { canvas.releaseInput() }
        releaseInput()
        for window in windows.values {
            window.forgetPlace()
            window.isStale = true
            // Metadata alone can revive a reused ID. Keep the last picture for
            // display only; the first independent paint must start a new surface.
            window.independent = false
        }
        (workArea, lastActive, active) = (nil, nil, nil)
    }

    func handle(_ event: SessionEvent) {
        switch event {
        case .connected: connected()
        case let .reconnecting(_, reason):
            if reason == .resize, let requestedDesktop { firstDesktop = requestedDesktop }
            interrupted()
        case .signedOut, .ended(""): finish(nil)
        case let .ended(message): finish(Problem(title: "Disconnected", message: message))
        case let .failed(message):
            // The attempts to reconnect can run out while iOS keeps the app from running.
            let host = settings?.host ?? "the PC"
            guard wasSuspended, phase == .interrupted else {
                return finish(Problem(title: "Could not connect to \(host)", message: message))
            }
            wasSuspended = false
            guard authorization?.isCurrent != false else {
                return finish(Problem(title: "Sign in again",
                                      message: "The sign-in to \(host) expired while Kafes was not on the screen."))
            }
            // Keep commands and notifications for the next session.
            pasteboard = nil
            closeSession()
            start()
        case let .certificateRefused(certificate):
            finish(Problem(
                title: "The PC’s certificate changed",
                message: "This happens when Windows is installed again. It could also mean that someone is intercepting the connection. Your password was not sent.\n\nNew fingerprint:\n\(ServerTrust.readable(certificate))",
                retry: settings.map { (certificate, $0) }
            ))
        case let .serverTrusted(trust):
            if let pc = settings?.persistentPC { ServerTrustStore(defaults: defaults).remember(trust, host: pc.host) }
        case let .launchResult(program, failure): launchResult(program, failure: failure)
        case let .displayRequired(required): UIApplication.shared.isIdleTimerDisabled = required
        case let .notification(event): notifications?.handle(event)
        case let .touchAvailable(available):
            if !available {
                // With the modifiers that go with a finger.
                for canvas in canvases.allObjects { canvas.releaseInput() }
                forgetFingers()
            }
            takesTouch = available
            updateCanvases()
        case let .display(update): handle(update)
        }
    }

    func handle(_ event: WindowEvent) {
        switch event {
        case let .desktopReset(width, height):
            desktop = PixelSize(width: CGFloat(width), height: CGFloat(height))
            let wasLimited = isLimited
            if let asked = requestedDesktop { isLimited = desktop.isSmaller(than: asked) }
            // Windows can have kept a window on the old desktop when it was asked to move.
            for window in windows.values { window.forgetPlace() }
            arrange()
            // It was only slow to answer. What Kafes did not ask for meanwhile can still be needed.
            if !isDesktop, wasLimited, !isLimited { followSizes() }
        case let .windowUpserted(info): upsert(info)
        case let .windowDeleted(id):
            forget(id)
            windowsChanged()
        case let .windowPixels(id, width, height, region, bgra):
            paint(id, width: width, height: height, region: region, bgra: bgra, independent: id != 0)
        case let .desktopCrop(id, width, height, region, bgra):
            paint(id, width: width, height: height, region: region, bgra: bgra, independent: false)
        case let .windowScroll(id, move, rows):
            guard let surface = windows[id]?.surface, surface.scroll(move, rows: rows) else { break }
            painted(id, move.region, isNew: false)
        case let .windowPicture(id, width, height, update):
            guard let surface = windows[id]?.surface, surface.matches(width, height), let picture = update.picture,
                  surface.show(picture, in: update.regions.map(\.cgRect)) else { break }
            for region in update.regions { painted(id, region, isNew: false) }
        case let .activeWindow(id):
            // The new window may not be listed or identified yet. Remember the one losing
            // the keyboard now that we know whether it was a console.
            if let previous = active, previous != id, windows[previous]?.isHeld == false { lastActive = previous }
            active = id
            takeKeyboardBack()
        case let .zOrder(ids):
            stacking = ids
            windowsChanged()
        case let .cursor(cursor):
            self.cursor = cursor
            for canvas in canvases.allObjects { canvas.cursorChanged() }
        case let .textInputArea(area):
            textArea = area?.cgRect
            for canvas in canvases.allObjects { canvas.textAreaChanged() }
        case let .moveSize(id, request):
            // On a slow connection the release can have gone out before the request arrived.
            guard request == nil || held.contains(.left) || !fingers.isEmpty else { return }
            moving = request.map { (id, $0) }
            if moving == nil { arrange() }
        case let .applicationID(id, appID): identified(id, as: appID)
        }
    }

    private func upsert(_ info: RemoteWindowInfo) {
        if let window = windows[info.id] ?? comeBack(info.id) {
            guard window.info != info || window.isStale else { return }
            if window === presenting && (info.visible == nil || info.isMinimized || info.ownerID != window.info.ownerID) {
                stopPresenting()
            }
            // After an interruption or removal, another app can have got this number.
            if window.isStale, !isDesktop { session?.requestApplicationID(info.id) }
            if window.info.visible == nil { window.forgetPlace() }
            window.info = info
            window.isStale = false
        } else {
            let window = RemoteWindow(info)
            windows[info.id] = window
            identify(window)
        }
        windowsChanged()
        if info.visible != nil, !info.isTransient, !isDesktop, let powerShell {
            installed?.refresh(with: powerShell)
            notifications?.start()
        }
    }

    private func identify(_ window: RemoteWindow) {
        // Some programs own their main window with one that Windows does not list.
        guard !isDesktop, !window.info.isTransient, root(of: window.info.id) == window.info.id else { return }
        session?.requestApplicationID(window.info.id)
        // PowerShell opens a console for a moment, which must not take over the screen.
        guard powerShell?.isRunning == true else { return }
        window.isHeld = true
        Task { [weak self, weak window] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            // Without an answer, or if the console stayed, the user can deal with it.
            if let window, window.isHeld { self?.release(window) }
        }
    }

    private func identified(_ id: UInt32, as appID: String) {
        guard let window = windows[id] else { return }
        let name = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        if name != window.appID { objectWillChange.send() }
        window.appID = name
        // The command can be done by now, but its console is still there for a moment.
        if window.isHeld, !PowerShell.isConsole(appID: appID) { release(window) }
        takeKeyboardBack()
        settle(window)
        endOpening()
        // The app of a tapped notification can turn out to be open.
        if pendingApp?.id.caseInsensitiveCompare(name) == .orderedSame { openPendingApp() }
    }

    /// The console of a command from Kafes takes the keyboard when it opens, and keeps it after it is
    /// hidden, for as long as the command runs. What the user types would go there.
    private func takeKeyboardBack() {
        guard let id = active, let console = windows[id], console.isHeld, let appID = console.appID, PowerShell.isConsole(appID: appID),
              let last = lastActive, last != id, windows[last]?.isStale == false else { return }
        active = last
        session?.send(.activateWindow(id: last, active: true))
    }

    private func release(_ window: RemoteWindow) {
        window.isHeld = false
        if windows[window.info.id] === window { windowsChanged() }
    }

    private func paint(_ id: UInt32, width: Int, height: Int, region: KafesRect, bgra: Data, independent: Bool) {
        if id == 0, windows[0] == nil {
            windows[0] = RemoteWindow(RemoteWindowInfo(id: 0, ownerID: 0, style: 0, extendedStyle: 0, showState: 0,
                                                       title: "", frame: KafesRect(), visible: nil))
        }
        guard let window = windows[id] else { return }
        let isNew = window.surface?.matches(width, height) != true || window.independent != independent
        if !independent && window === presenting { stopPresenting() }
        if window.independent != independent { objectWillChange.send() }
        window.independent = independent
        if isNew { window.surface = WindowSurface(width: width, height: height) }
        if id == 0 {
            window.isStale = false
            window.info.frame = KafesRect(x: 0, y: 0, width: UInt32(width), height: UInt32(height))
            window.info.visible = window.info.frame
        }
        window.surface?.write(region: region, bgra: bgra)
        painted(id, region, isNew: isNew)
    }

    // MARK: Present one Windows app

    @discardableResult
    func present(_ window: RemoteWindow) -> Bool {
        guard phase == .connected, !isDesktop, !isHidden, settings?.choices.extras.screen == true,
              window.independent, windows[window.info.id] === window, isApp(window),
              let picture = window.presentationImage() else { return false }
        stopPresenting()
        guard kafes_screen_window(picture) else { return false }
        presenting = window
        var paints = window.paints
        var visible = window.info.visible
        let timer = Timer(timeInterval: 1.0 / 15, repeats: true) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window, self.presenting === window else { return }
                guard window.info.visible != nil, !window.isStale, !window.info.isMinimized else { return self.stopPresenting() }
                guard window.paints != paints || window.info.visible != visible else { return }
                guard let image = window.presentationImage() else { return self.stopPresenting() }
                paints = window.paints
                visible = window.info.visible
                kafes_screen_window(image)
            }
        }
        presentation = timer
        RunLoop.main.add(timer, forMode: .common)
        return true
    }

    func stopPresenting() {
        guard presenting != nil else { return }
        presentation?.invalidate()
        presentation = nil
        kafes_screen_window(nil)
        presenting = nil
    }

    private func painted(_ id: UInt32, _ region: KafesRect, isNew: Bool) {
        windows[id]?.paints += 1
        for canvas in canvases.allObjects {
            if isNew { canvas.setNeedsFrame() }
            canvas.painted(id, region)
        }
    }

    private func remember() {
        guard let settings, !settings.insecure else { return }
        // A direct connection says nothing about the pairing.
        if settings.tunnel != nil { TailcatRoute.setUnpaired(false, host: settings.host, defaults: defaults) }
        do {
            if try !WorkAccount.remember(settings, authorization, defaults: defaults) {
                problem = Problem(title: "Could not save the Microsoft sign-in", message: "Windows is connected. You need to sign in again next time.")
            }
            self.settings?.tunnel?.pendingPairing = nil
        } catch {
            problem = Problem(title: "Could not save this PC", message: error.localizedDescription)
        }
        settings.pc.save(in: defaults)
        savedPCs = SavedPC.all(in: defaults)
        KafesShortcuts.updateAppShortcutParameters()
        // A work account has no password here. One from before still belongs to the same account.
        guard settings.entraSetup == nil else { return }
        if settings.savesPassword {
            // What was to be deleted goes first, or it would take this one with it later.
            Keychain.reconcileSavedAccounts(defaults: defaults)
            let saved = !Keychain.isPendingAccount(settings.pc.account, defaults: defaults)
                && Keychain.save(password: settings.password, account: settings.pc.account)
            // Each reconnection comes here, also with a locked screen, which locks the Keychain.
            if !saved, UIApplication.shared.isProtectedDataAvailable {
                problem = Problem(title: "Could not save the password", message: "Windows is connected. Keychain could not save the password for \(settings.host).")
            }
        }
    }

    // MARK: Input

    /// The session, if what `window` shows can take input. The pointer and keys of an app
    /// window must not reach what another one shows.
    private func session(for window: AppWindow) -> RemoteSession? {
        guard phase == .connected else { return nil }
        let id = isDesktop ? (window === desktopWindow ? 0 : nil) : window.windowID
        guard let id, let shown = windows[id], !shown.isStale else { return nil }
        return session
    }

    /// The same for keys, which go to the active window.
    private func keyboard(for window: AppWindow) -> RemoteSession? {
        guard let session = session(for: window) else { return nil }
        focus(window)
        if !isDesktop { activate(window) }
        return session
    }

    func point(_ position: CGPoint) -> DesktopPoint {
        func clamp(_ value: CGFloat, _ length: Int) -> UInt16 { UInt16(min(max(value, 0), CGFloat(max(length - 1, 0)))) }
        return DesktopPoint(x: clamp(position.x, desktop.width), y: clamp(position.y, desktop.height))
    }

    private func releaseInput() {
        session?.send(.releaseAll)
        held.removeAll()
        moving = nil
    }

    private enum Hit {
        /// The margin around a small window can be where another app window has its Windows app.
        /// Around a desktop of another shape, there is nothing at all.
        case nothing
        /// Something that another app window shows is above it in Windows, such as a dialog that
        /// was dragged there.
        case covered
        case shown
    }

    /// What of `window` is at `position` in Windows.
    private func hit(_ window: AppWindow, at position: CGPoint) -> Hit {
        if isDesktop {
            // The size of the desktop is rounded, and a pointer at the edge of the screen is on it.
            return desktop.rect.cgRect.insetBy(dx: -4, dy: -4).contains(position) ? .shown : .nothing
        }
        let isHere = { (window: RemoteWindow) in window.info.visible?.cgRect.contains(position) == true }
        let shown = Set(picture(for: window).windows.filter(isHere).map(\.info.id))
        guard !shown.isEmpty else { return .nothing }
        // Windows reports a new window before its place in the order, which is the top.
        guard shown.isSubset(of: stacking), let top = stacking.first(where: { windows[$0].map(isHere) == true }) else { return .shown }
        return shown.contains(top) ? .shown : .covered
    }

    func mouseMove(to position: CGPoint, in window: AppWindow) {
        guard let session = session(for: window) else { return }
        // A drag goes on wherever the pointer is.
        guard held.isEmpty ? hit(window, at: position) == .shown : holder === window else {
            if pointed === window { pointed = nil }
            return
        }
        // During a local move Windows wants the final frame before the next pointer position.
        guard moving == nil else { return }
        pointed = window
        let point = point(position)
        session.send(.mouseMove(x: point.x, y: point.y))
    }

    /// Windows sends both clicks and touches to the topmost window.
    private func beginPress(_ hit: Hit, in window: AppWindow, session: RemoteSession) -> Bool {
        guard hit != .nothing else { return false }
        if hit == .covered, let id = window.windowID {
            active = id
            session.send(.activateWindow(id: id, active: true))
        }
        focus(window)
        return true
    }

    func mouseButton(_ button: RemoteInput.Button, pressed: Bool, at position: CGPoint, in window: AppWindow) {
        guard let session = pressed ? session(for: window) : session else { return }
        let point = point(position)
        if pressed {
            let hit = held.isEmpty ? hit(window, at: position) : holder === window ? .shown : .nothing
            guard beginPress(hit, in: window, session: session) else { return }
            held.insert(button)
            holder = window
            // The press takes it there, so that the wheel works without another move.
            pointed = window
        } else {
            guard holder === window, held.remove(button) != nil else { return }
            if button == .left { finishMove(at: point, in: window) }
        }
        if button == .left { grabbed = pressed ? point : nil }
        session.send(.mouseButton(x: point.x, y: point.y, button: button, pressed: pressed))
    }

    /// Windows takes the frame from here. The Windows app of this app window stays where it is, and
    /// so does the size of everything. Its dialogs can be moved.
    private func finishMove(at point: DesktopPoint, in window: AppWindow) {
        defer { moving = nil }
        guard let session, let moving, let moved = windows[moving.id] else { return }
        var frame = moved.info.frame
        if case .move = moving.request, moving.id != window.windowID, let grabbed {
            frame = frame.offset(dx: Int32(point.x) - Int32(grabbed.x), dy: Int32(point.y) - Int32(grabbed.y))
        }
        move(moved, to: frame.cgRect, session)
    }

    // MARK: Fingers

    struct Finger {
        /// Raw values match KAFES_TOUCH_* in kafes.h.
        enum Phase: UInt32 { case started, moved, ended, canceled }
        let id: UInt64
        let phase: Phase
        let position: CGPoint
        /// Since the device started, in seconds.
        let time: TimeInterval
    }

    /// Whether Windows acts on fingers itself, as on a tablet. Otherwise they work as a mouse.
    private(set) var takesTouch = false
    /// Those that are down, on all app windows.
    private var fingers: [UInt64: (window: AppWindow, point: DesktopPoint)] = [:]
    private var holding: Timer?

    /// Returns whether this took the last finger off `window`. Calls `first` before the first one there
    /// goes to Windows, which does not get those beside the picture.
    @discardableResult
    func touch(_ changes: [Finger], in window: AppWindow, first: () -> Void = {}) -> Bool {
        var sent: [KafesTouch] = []
        var isUp = false
        for change in changes {
            let point = self.point(change.position)
            if change.phase == .started {
                guard takesTouch, let session = session(for: window),
                      beginPress(hit(window, at: change.position), in: window, session: session) else { continue }
                if fingers.isEmpty { grabbed = point }
                if !fingers.values.contains(where: { $0.window === window }) { first() }
            } else if fingers[change.id]?.window !== window {
                continue
            }
            isUp = change.phase == .ended || change.phase == .canceled
            // During a local move Windows wants the final frame first.
            if moving != nil, change.phase == .moved { continue }
            fingers[change.id] = isUp ? nil : (window, point)
            if fingers.isEmpty {
                finishMove(at: point, in: window)
                grabbed = nil
            }
            sent.append(KafesTouch(id: change.id, time: UInt64(change.time * 1_000_000), x: Int32(point.x), y: Int32(point.y),
                                   phase: change.phase.rawValue))
        }
        if !sent.isEmpty { session?.touch(sent) }
        hold()
        return isUp && !fingers.values.contains { $0.window === window }
    }

    /// Windows takes a finger that it hears nothing of for gone, and iOS only tells of those that move.
    private func hold() {
        if fingers.isEmpty {
            holding?.invalidate()
            holding = nil
        } else if holding == nil {
            let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let time = UInt64(CACurrentMediaTime() * 1_000_000)
                    self.session?.touch(self.fingers.map { id, finger in
                        KafesTouch(id: id, time: time, x: Int32(finger.point.x), y: Int32(finger.point.y),
                                   phase: Finger.Phase.moved.rawValue)
                    })
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            holding = timer
        }
    }

    /// Takes back what the fingers on `window` do.
    func cancelFingers(in window: AppWindow) {
        touch(fingers.filter { $0.value.window === window }.map { id, finger in
            Finger(id: id, phase: .canceled, position: CGPoint(x: Int(finger.point.x), y: Int(finger.point.y)),
                   time: CACurrentMediaTime())
        }, in: window)
    }

    /// The next connection knows of none.
    private func forgetFingers() {
        takesTouch = false
        fingers.removeAll()
        hold()
        session?.forgetTouches()
    }

    /// The buttons that are down in Windows.
    private var held: Set<RemoteInput.Button> = []
    /// The app window that holds them. Fingers can be on two at once.
    private weak var holder: AppWindow?
    /// The app window that the pointer of Windows is in.
    private weak var pointed: AppWindow?
    /// Where the button went down.
    private var grabbed: DesktopPoint?

    func wheel(vertical: Int16, horizontal: Int16, in window: AppWindow) {
        // Windows scrolls what is under its pointer.
        guard pointed === window, let session = session(for: window) else { return }
        if vertical != 0 { session.send(.mouseWheel(vertical: true, units: vertical)) }
        if horizontal != 0 { session.send(.mouseWheel(vertical: false, units: horizontal)) }
    }

    func key(_ code: UInt16, pressed: Bool, in window: AppWindow) {
        (pressed ? keyboard(for: window) : session)?.send(.key(code: code, pressed: pressed))
    }

    /// Repeats a key that went down while `window` showed `id`. Returns false once keys go to
    /// something else, such as what was behind an app that this key closed.
    func repeatKey(_ code: UInt16, for id: UInt32?, in window: AppWindow) -> Bool {
        guard focused === window, window.windowID == id, let session = session(for: window),
              isDesktop || active.map(root(of:)) == id else { return false }
        session.send(.key(code: code, pressed: true))
        return true
    }

    func text(_ text: String, in window: AppWindow) {
        keyboard(for: window)?.send(.text(text))
    }
}
