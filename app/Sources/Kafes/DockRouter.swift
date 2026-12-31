import CKafes
import AppKit

@MainActor
protocol DockAppLink: AnyObject {
    var bundleID: String { get }
    func send(_ command: DockCommand)
    /// Returns `false` without room for the picture, which then has to go as pixels.
    func share(_ update: PictureUpdate, id: UInt32, contentWidth: Int, contentHeight: Int) -> Bool
    func replay(_ surface: WindowSurface, id: UInt32)
    func end()
}

extension WindowSurface {
    /// Keep each payload within 16 MiB, even on a large Retina display.
    func sendBands(id: UInt32, to send: (DockCommand) -> Void) {
        sendBands(of: KafesRect(x: 0, y: 0, width: UInt32(width), height: UInt32(height)), id: id) { send(.display($0)) }
    }

    func sendBands(of area: KafesRect, id: UInt32, to send: (WindowEvent) -> Void) {
        let columns = Int(area.x)..<(Int(area.x) + Int(area.width))
        let bottom = Int(area.y) + Int(area.height)
        let bandRows = max((16 << 20) / (columns.count * 4), 1)
        for top in stride(from: Int(area.y), to: bottom, by: bandRows) {
            let rows = top..<min(top + bandRows, bottom)
            let region = KafesRect(x: area.x, y: Int32(top), width: area.width, height: UInt32(rows.count))
            send(.windowPixels(id: id, contentWidth: width, contentHeight: height,
                               region: region, bgra: bgra(rows: rows, columns: columns)))
        }
    }
}

extension RemoteWindowInfo {
    /// Whether the user can get to the window.
    var keepsDockAppOpen: Bool { visible != nil || isMinimized }
}

/// Each Windows application gets its own Dock icon. Kafes shows windows with no
/// application ID and takes back entire groups if their Dock process fails.
@MainActor
final class DockRouter {
    private enum Destination {
        case local
        case app(DockApp)
    }

    private enum Route {
        case pending                 // Waiting for an application ID or an owner.
        case parked(appID: String)   // Hidden helpers don't launch a Dock process.
        case attached(Destination)
    }

    @MainActor private final class Window {
        var route: Route = .pending
        var info: RemoteWindowInfo
        /// Gives up on an application ID that never comes.
        var resolving: DispatchWorkItem?
        /// Whether this may only flash up, and waits to see whether it does.
        var isFlash = false
        var icons: [Bool: WindowEvent] = [:]
        var surface: WindowSurface?
        // A minimized window can report an offscreen sentinel instead of its restore frame.
        var lastPlacement: (frame: KafesRect, visible: KafesRect)?
        /// Where it belongs after full screen, in case its Dock app ends before it is there.
        var home: RemoteWindow.Home?

        init(_ info: RemoteWindowInfo) { self.info = info }

        var app: DockApp? {
            if case let .attached(.app(app)) = route { return app }
            return nil
        }

        var pending: Bool {
            if case .pending = route { return true }
            return false
        }

        // A send can synchronously fail and detach the app, so read the route each time.
        func replay() {
            // Give the proxy the restore geometry before the minimized state and pixels.
            if info.isMinimized, let lastPlacement {
                var placement = info
                placement.showState = UInt32(KAFES_SHOW_NORMAL)
                placement.frame = lastPlacement.frame
                placement.visible = lastPlacement.visible
                app?.send(.windowUpserted(placement))
            }
            app?.send(.windowUpserted(info))
            if let home { app?.link.send(.home(id: info.id, home)) }
            [false, true].compactMap { icons[$0] }.forEach { app?.send($0) }
            icons.removeAll()
            if let surface { app?.link.replay(surface, id: info.id) }
        }
    }

    @MainActor private final class DockApp {
        let appID: String
        let name: String
        let link: DockAppLink
        var pendingEnd: DispatchWorkItem?
        private enum Icon { case small, large }
        private var icon: Icon?
        private(set) var isInterrupted = false

        init(appID: String, name: String, link: DockAppLink) {
            self.appID = appID
            self.name = name
            self.link = link
        }

        func send(_ event: WindowEvent) {
            if case let .windowIcon(_, big, _, _, _) = event {
                // The first icon, then the first big one, becomes the Dock icon.
                guard icon == nil || (big && icon == .small) else { return }
                icon = big ? .large : .small
            }
            if case let .interrupted(state) = event { isInterrupted = state }
            link.send(.display(event))
        }
    }

    var resolveTimeout: TimeInterval = 1
    /// How long a Dock app outlives its last window, so a replacement window can keep it.
    var endGrace: TimeInterval = 0.2
    /// Whether an app's window may only flash up. It has this long to disappear again.
    var mayFlash: (_ appID: String) -> Bool = { _ in false }
    var flashTimeout: TimeInterval = 2
    var recoveryLimit = 256 << 20
    private let local: WindowManager
    private let requestApplicationID: (UInt32) -> Void
    private let makeApp: (_ appID: String, _ name: String) -> DockAppLink?
    private let frontmostBundleID: () -> String?
    private let yieldActivation: @MainActor (_ bundleID: String) -> Void
    private let ownBundleID: String
    private var windows: [UInt32: Window] = [:]
    private var apps: [String: DockApp] = [:]
    private var activeID: UInt32?
    /// The window that had the keyboard in Windows before.
    private var lastActiveID: UInt32?
    private var stacking: [UInt32] = []
    private var cursor: RemoteCursor?
    private var inputArea: KafesRect?
    private var interrupted = false

    init(
        local: WindowManager,
        ownBundleID: String = Bundle.main.bundleIdentifier ?? DockAppBundle.mainBundleID,
        requestApplicationID: @escaping (UInt32) -> Void,
        makeApp: @escaping (_ appID: String, _ name: String) -> DockAppLink?,
        frontmostBundleID: @escaping () -> String? = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier },
        yieldActivation: @escaping @MainActor (_ bundleID: String) -> Void = { DockRouter.yieldOwnActivation(to: $0) }
    ) {
        self.local = local
        self.ownBundleID = ownBundleID
        self.requestApplicationID = requestApplicationID
        self.makeApp = makeApp
        self.frontmostBundleID = frontmostBundleID
        self.yieldActivation = yieldActivation
    }

    var appBundleIDs: [String] { apps.values.map(\.link.bundleID) }

    var openApps: [(appID: String, name: String, link: DockAppLink)] {
        apps.values.map { ($0.appID, $0.name, $0.link) }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func handle(_ event: WindowEvent) {
        switch event {
        case let .windowUpserted(info): upsert(info)
        case let .applicationID(id, appID):
            if let window = windows[id], window.pending {
                let appID = appID.trimmingCharacters(in: .whitespacesAndNewlines)
                if mayFlash(appID) {
                    window.isFlash = true
                    resolve(window, appID: appID, after: flashTimeout)
                    takeKeyboardBack()
                } else {
                    resolve(window, appID: appID)
                }
            }
        case let .windowDeleted(id):
            delete(id)
        case let .windowPixels(id, _, _, _, _), let .windowScroll(id, _, _), let .windowPicture(id, _, _, _),
             let .windowIcon(id, _, _, _, _), let .moveSize(id, _):
            if let window = windows[id] { deliver(event, to: window) }
        case .desktopReset: break // The displays changed; `follow` has the new geometry.
        case let .interrupted(state):
            interrupted = state
            if state {
                // No answer comes any more. Ask again once Windows lists the window.
                for window in windows.values where window.pending {
                    window.resolving?.cancel()
                    window.resolving = nil
                }
            }
            broadcast(event)
        case let .activeWindow(id):
            // A new window may not be known yet, so remember the one that it takes the keyboard from.
            if let last = activeID, last != id, windows[last]?.pending == false { lastActiveID = last }
            activeID = id
            broadcast(event)
            if let id, let app = windows[id]?.app { bringForward(app) }
            takeKeyboardBack()
        case let .zOrder(ids):
            stacking = ids
            broadcast(event)
        case let .cursor(shape):
            cursor = shape
            broadcast(event)
        case let .textInputArea(area):
            inputArea = area
            broadcast(event)
        }
    }

    /// The console of a command from Kafes takes the keyboard when it opens, and keeps it after it
    /// is hidden, for as long as the command runs. What the user types would go there.
    private func takeKeyboardBack() {
        guard let id = activeID, let console = windows[id], console.isFlash, console.pending,
              let last = lastActiveID, last != id, let window = windows[last], !window.pending,
              // One that the user minimized since could come back up.
              window.info.visible != nil else { return }
        activeID = last
        local.control.send(.activateWindow(id: last, active: true))
    }

    func follow(_ geometry: DesktopGeometry) {
        let (dx, dy) = geometry.offset(from: local.geometry)
        // Windows says nothing new about a minimized window, which returns to the same place on the Mac.
        for window in windows.values {
            window.lastPlacement = window.lastPlacement.map {
                ($0.frame.offset(dx: dx, dy: dy), $0.visible.offset(dx: dx, dy: dy))
            }
        }
        local.follow(geometry)
        apps.values.forEach { $0.link.send(.geometry(geometry)) }
    }

    func closeAll() {
        apps.values.forEach { $0.link.end() }
        apps.removeAll()
        windows.removeAll()
        activeID = nil
        lastActiveID = nil
        stacking = []
        cursor = nil
        inputArea = nil
        interrupted = false
        local.closeAll()
    }

    private func upsert(_ info: RemoteWindowInfo) {
        let id = info.id
        let window = windows[id] ?? Window(info)
        let wasOpen = window.info.keepsDockAppOpen
        window.info = info
        if let visible = info.visible { window.lastPlacement = (info.frame, visible) }
        if windows[id] != nil {
            if window.pending, window.resolving == nil { identify(window) }
            if case let .parked(appID) = window.route, info.keepsDockAppOpen {
                attach(window, to: destination(appID, title: info.title))
            } else {
                if let app = window.app, wasOpen != info.keepsDockAppOpen { updateLifetime(app) }
                deliver(.windowUpserted(info), to: window)
            }
            return
        }

        windows[id] = window
        // Dialogs and menus follow their owner, even while it is waiting for an ID.
        switch owner(of: window) {
        case let .attached(destination): return attach(window, to: destination)
        case let .parked(appID): return resolve(window, appID: appID)
        case .pending, nil: identify(window)
        }
    }

    /// Asks which app owns a window, for as long as its owner cannot tell either.
    private func identify(_ window: Window) {
        let id = window.info.id
        if owner(of: window) == nil { requestApplicationID(id) }
        resolve(window, appID: "", after: resolveTimeout)
    }

    private func resolve(_ window: Window, appID: String, after delay: TimeInterval) {
        window.resolving?.cancel()
        let timeout = DispatchWorkItem { [weak self, weak window] in
            guard let self, let window, window.pending, self.windows[window.info.id] === window else { return }
            // A console can stay minimized for as long as its command runs.
            if window.info.visible == nil, self.mayFlash(appID) {
                return self.resolve(window, appID: appID, after: delay)
            }
            self.resolve(window, appID: appID)
        }
        window.resolving = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: timeout)
    }

    private func delete(_ id: UInt32) {
        if activeID == id { activeID = nil }
        if lastActiveID == id { lastActiveID = nil }
        stacking.removeAll { $0 == id }
        guard let window = windows.removeValue(forKey: id) else { return }
        if let app = window.app { updateLifetime(app) }
        deliver(.windowDeleted(id), to: window)
    }

    private func owner(of window: Window) -> Route? {
        let id = window.info.ownerID
        return id == 0 ? nil : windows[id]?.route
    }

    private func waitingChildren(of window: Window) -> [Window] {
        windows.values.filter { $0.pending && $0.info.ownerID == window.info.id }
    }

    private func resolve(_ window: Window, appID: String) {
        if case let .attached(destination) = owner(of: window) { return attach(window, to: destination) }
        let info = window.info
        // A minimize can arrive while waiting for the ID. Keep initially invisible
        // helpers parked, but let a visible dialog start its hidden owner's app.
        if !appID.isEmpty, apps[appID.lowercased()] == nil, info.visible == nil,
           window.lastPlacement == nil || !info.keepsDockAppOpen {
            window.route = .parked(appID: appID)
            if remainingBytes < 0 { window.surface = nil }
            for child in waitingChildren(of: window) where child.pending { resolve(child, appID: appID) }
            return
        }
        attach(window, to: destination(appID, title: info.title))
    }

    private func destination(_ appID: String, title: String) -> Destination {
        guard !appID.isEmpty else { return .local }
        let key = appID.lowercased()
        if let app = apps[key] { return .app(app) }
        let name = DockAppBundle.displayName(title: title, appID: appID)
        guard let link = makeApp(appID, name) else { return .local }
        let app = DockApp(appID: appID, name: name, link: link)
        apps[key] = app
        return .app(app)
    }

    private func attach(_ window: Window, to destination: Destination) {
        // Assign the whole group before sending anything. A synchronous failure can
        // then recover every dialog and parked sibling before restoring focus.
        var group: [Window] = []
        func claim(_ member: Window) {
            member.route = .attached(destination)
            group.append(member)
            waitingChildren(of: member).forEach(claim)
        }
        claim(window)
        guard case let .app(app) = destination else { return group.forEach(showLocally) }
        let key = app.appID.lowercased()
        for sibling in windows.values {
            if case let .parked(id) = sibling.route, id.lowercased() == key { claim(sibling) }
        }
        guard retainSurfaces(for: app) else { return }
        updateLifetime(app)
        // State can arrive before the proxy exists. Replay once for the entire group. The
        // windows come after an interruption, as they would have.
        if interrupted, !app.isInterrupted { app.send(.interrupted(true)) }
        group.forEach { $0.replay() }
        if let cursor { window.app?.send(.cursor(cursor)) }
        if let inputArea { window.app?.send(.textInputArea(inputArea)) }
        if !stacking.isEmpty { window.app?.send(.zOrder(stacking)) }
        guard let activeID, group.contains(where: { $0.info.id == activeID }) else { return }
        window.app?.send(.activeWindow(activeID))
        if window.app === app { bringForward(app) }
    }

    private func showLocally(_ window: Window) {
        let app = window.app
        window.route = .attached(.local)
        // Recovery can start at any dictionary entry. Restore owners before their
        // dialogs, marking the route first so even a cyclic owner chain terminates.
        if let app, window.info.ownerID != 0, let owner = windows[window.info.ownerID], owner.app === app {
            showLocally(owner)
        }
        local.windowUpserted(window.info, surface: window.surface, lastPlacement: window.lastPlacement)
        if let home = window.home { local.returnHome(window.info.id, home) }
        window.home = nil
        window.surface = nil
        window.icons.removeAll()
    }

    func dockAppFailed(bundleID: String) {
        guard let (key, app) = apps.first(where: { $0.value.link.bundleID == bundleID }) else { return }
        apps[key] = nil
        app.link.end()
        local.control.send(.releaseAll)
        local.recover(activeID: activeID) {
            for window in windows.values where window.app === app { showLocally(window) }
        }
    }

    private func deliver(_ event: WindowEvent, to window: Window) {
        if case .attached(.local) = window.route { return local.handle(event) }
        // Maintain one bitmap from the first unresolved paint through recovery.
        switch event {
        case let .windowPixels(_, width, height, region, bgra):
            let resized = window.surface?.matches(width, height) != true
            if resized {
                window.surface = nil
                if case .parked = window.route, height > 0, width > remainingBytes / 4 / height { return }
                window.surface = WindowSurface(width: width, height: height)
            }
            window.surface?.write(region: region, bgra: bgra)
            if resized, let app = window.app, !retainSurfaces(for: app) { return }
            if resized, case .parked = window.route, remainingBytes < 0 { window.surface = nil }
        case let .windowScroll(_, move, rows): window.surface?.scroll(move, rows: rows)
        case let .windowPicture(id, width, height, update):
            guard let surface = window.surface, surface.matches(width, height), let picture = update.picture,
                  surface.show(picture, in: update.regions.map(\.cgRect)), let app = window.app else { return }
            if !app.link.share(update, id: id, contentWidth: width, contentHeight: height) {
                // The bitmap has the picture by now.
                for region in update.regions { surface.sendBands(of: region, id: id) { window.app?.send($0) } }
            }
            return
        case let .windowIcon(_, big, _, _, _) where window.app == nil: window.icons[big] = event
        default: break
        }
        window.app?.send(event)
    }

    // Only consult the budget on allocation or attachment, not on every tile.
    // Pending windows are charged once their destination is known.
    private var remainingBytes: Int {
        windows.values.reduce(recoveryLimit) { $0 - ($1.pending ? 0 : $1.surface?.allocationSize ?? 0) }
    }

    private func retainSurfaces(for app: DockApp) -> Bool {
        var remaining = remainingBytes
        guard remaining < 0 else { return true }
        // Evict dormant pixels only if that will actually make the live group fit.
        var evict: [Window] = []
        for window in windows.values {
            guard case .parked = window.route, let surface = window.surface else { continue }
            remaining += surface.allocationSize
            evict.append(window)
            if remaining >= 0 {
                evict.forEach { $0.surface = nil }
                return true
            }
        }
        dockAppFailed(bundleID: app.link.bundleID)
        return false
    }

    private func broadcast(_ event: WindowEvent) {
        local.handle(event)
        apps.values.forEach { $0.send(event) }
    }

    /// Never take focus from an unrelated Mac app. The app in front must let go first.
    private func bringForward(_ app: DockApp) {
        guard let front = frontmostBundleID(), front != app.link.bundleID else { return }
        if front == ownBundleID {
            yieldActivation(app.link.bundleID)
            app.link.send(.activate)
        } else if let other = apps.values.first(where: { $0.link.bundleID == front }) {
            other.link.send(.yieldActivation(bundleID: app.link.bundleID))
        }
    }

    func homeChanged(_ id: UInt32, _ home: RemoteWindow.Home?) {
        windows[id]?.home = home
    }

    func yielded(to bundleID: String) {
        apps.values.first { $0.link.bundleID == bundleID }?.link.send(.activate)
    }

    private func updateLifetime(_ app: DockApp) {
        if windows.values.contains(where: { $0.app === app && $0.info.keepsDockAppOpen }) {
            app.pendingEnd?.cancel()
            app.pendingEnd = nil
            return
        }
        guard app.pendingEnd == nil else { return }
        // Allow a window replacement before removing the app from the Dock.
        let end = DispatchWorkItem { [weak self, weak app] in
            guard let self, let app, self.apps[app.appID.lowercased()] === app else { return }
            for window in self.windows.values where window.app === app {
                window.route = .parked(appID: app.appID)
            }
            self.apps[app.appID.lowercased()] = nil
            app.link.end()
        }
        app.pendingEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + endGrace, execute: end)
    }

    static func yieldOwnActivation(to bundleID: String) {
        if #available(macOS 14.0, *) {
            NSApp.yieldActivation(toApplicationWithBundleIdentifier: bundleID)
        }
    }
}
