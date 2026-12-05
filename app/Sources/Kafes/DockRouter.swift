import CKafes
import AppKit

/// Where the router sends one Windows app's windows: a Dock app process, or a fake in tests.
protocol DockAppLink: AnyObject {
    var bundleID: String { get }
    func send(_ command: DockCommand, payload: Data)
    /// Stops the Dock app; it quits once it sees the connection close.
    func end()
}

extension SessionEvent {
    /// The window event a Dock app applies for `command`, if it is one.
    init?(_ command: DockCommand, payload: Data) {
        switch command {
        case let .window(info):
            self = .windowUpserted(info)
        case let .deleted(id):
            self = .windowDeleted(id)
        case let .pixels(id, contentWidth, contentHeight, region):
            self = .windowPixels(
                id: id, contentWidth: contentWidth, contentHeight: contentHeight, region: region, bgra: payload
            )
        case let .active(id):
            self = .activeWindow(id)
        case let .zOrder(ids):
            self = .zOrder(ids)
        case .standardCursor:
            self = .cursor(.standard)
        case .hiddenCursor:
            self = .cursor(.hidden)
        case let .bitmapCursor(width, height, hotspotX, hotspotY):
            self = .cursor(.bitmap(width: width, height: height, hotspotX: hotspotX, hotspotY: hotspotY, rgba: payload))
        case let .moveSize(id, request):
            self = .moveSize(id: id, request)
        case .setup, .icon, .activate, .yieldActivation:
            return nil
        }
    }
}

extension DockCommand {
    /// The command that carries a window event to a Dock app, with its payload.
    static func carrying(_ event: SessionEvent) -> (DockCommand, Data)? {
        switch event {
        case let .windowUpserted(info):
            return (.window(info), Data())
        case let .windowDeleted(id):
            return (.deleted(id), Data())
        case let .windowPixels(id, contentWidth, contentHeight, region, bgra):
            return (.pixels(id: id, contentWidth: contentWidth, contentHeight: contentHeight, region: region), bgra)
        case let .activeWindow(id):
            return (.active(id), Data())
        case let .zOrder(ids):
            return (.zOrder(ids), Data())
        case .cursor(.standard):
            return (.standardCursor, Data())
        case .cursor(.hidden):
            return (.hiddenCursor, Data())
        case let .cursor(.bitmap(width, height, hotspotX, hotspotY, rgba)):
            return (.bitmapCursor(width: width, height: height, hotspotX: hotspotX, hotspotY: hotspotY), rgba)
        case let .windowIcon(_, _, width, height, rgba):
            return (.icon(width: width, height: height), rgba)
        case let .moveSize(id, request):
            return (.moveSize(id: id, request), Data())
        case .connected, .reconnecting, .ended, .signedOut, .failed, .serverTrusted, .certificateRefused,
             .launchResult, .applicationID:
            return nil
        }
    }
}

/// Sends each Windows app's windows to a Dock app of its own, so every app gets its own
/// Dock icon, app menu and place in the app switcher.
///
/// A new top-level window waits until the server says which application owns it. Windows
/// whose application stays unknown are shown by Kafes itself.
final class DockRouter {
    private enum Destination {
        case local
        case app(DockApp)
    }

    private final class DockApp {
        let appID: String
        let link: DockAppLink
        var windows: Set<UInt32> = []
        var hasIcon = false
        var hasBigIcon = false
        /// Bumped whenever the app gains a window, so a pending shutdown can tell.
        var generation = 0

        init(appID: String, link: DockAppLink) {
            self.appID = appID
            self.link = link
        }
    }

    /// How long a new window waits for its application before Kafes shows it.
    var resolveTimeout: TimeInterval = 1
    /// How long an app with no windows left keeps its Dock icon, in case another opens.
    var emptyAppGrace: TimeInterval = 3

    private let local: WindowManager
    private let requestApplicationID: (UInt32) -> Void
    private let makeApp: (_ appID: String, _ name: String) -> DockAppLink?
    private let frontmostBundleID: () -> String?
    private let yieldActivation: (_ bundleID: String) -> Void
    private let ownBundleID: String

    private var destinations: [UInt32: Destination] = [:]
    private var pending: [UInt32: [SessionEvent]] = [:]
    /// Pending windows whose application is known but has no Dock app, and that are not
    /// shown, such as the hidden windows of the RemoteApp shell. They start a Dock app
    /// once shown, so a hidden window never adds an icon to the Dock.
    private var parked: [UInt32: String] = [:]
    /// The last state of every window, to name new apps and to recover from a lost one.
    private var infos: [UInt32: RemoteWindowInfo] = [:]
    private var apps: [String: DockApp] = [:]

    init(
        local: WindowManager,
        ownBundleID: String = Bundle.main.bundleIdentifier ?? "dev.kafes.Kafes",
        requestApplicationID: @escaping (UInt32) -> Void,
        makeApp: @escaping (_ appID: String, _ name: String) -> DockAppLink?,
        frontmostBundleID: @escaping () -> String? = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier },
        yieldActivation: @escaping (_ bundleID: String) -> Void = DockRouter.yieldOwnActivation
    ) {
        self.local = local
        self.ownBundleID = ownBundleID
        self.requestApplicationID = requestApplicationID
        self.makeApp = makeApp
        self.frontmostBundleID = frontmostBundleID
        self.yieldActivation = yieldActivation
    }

    /// The bundle IDs of the running Dock apps.
    var appBundleIDs: [String] {
        apps.values.map(\.link.bundleID)
    }

    /// Applies an event that concerns windows; other events are left to the caller.
    func handle(_ event: SessionEvent) {
        switch event {
        case let .windowUpserted(info):
            infos[info.id] = info
            if pending[info.id] != nil {
                if parked[info.id] != nil {
                    // Only the latest state of a hidden window matters.
                    pending[info.id]?.removeAll { if case .windowUpserted = $0 { true } else { false } }
                }
                pending[info.id]?.append(event)
                if let appID = parked[info.id], info.visible != nil {
                    resolve(info.id, appID: appID)
                }
            } else if let destination = destinations[info.id] {
                deliver(event, to: destination, window: info.id)
            } else if info.ownerID != 0, let destination = destinations[info.ownerID] {
                // Dialogs and menus belong with the window that owns them.
                destinations[info.id] = destination
                deliver(event, to: destination, window: info.id)
            } else {
                pending[info.id] = [event]
                requestApplicationID(info.id)
                DispatchQueue.main.asyncAfter(deadline: .now() + resolveTimeout) { [weak self] in
                    self?.resolve(info.id, appID: nil)
                }
            }
        case let .applicationID(window, appID):
            resolve(window, appID: appID)
        case let .windowDeleted(id):
            infos[id] = nil
            parked[id] = nil
            if pending.removeValue(forKey: id) != nil { return }
            guard let destination = destinations.removeValue(forKey: id) else { return }
            deliver(event, to: destination, window: id)
            if case let .app(app) = destination {
                app.windows.remove(id)
                if app.windows.isEmpty {
                    endWhenStillEmpty(app)
                }
            }
        case let .windowPixels(id, _, _, _, _), let .windowIcon(id, _, _, _, _):
            if pending[id] != nil {
                pending[id]?.append(event)
            } else if let destination = destinations[id] {
                deliver(event, to: destination, window: id)
            }
        case let .moveSize(id, _):
            // A window still waiting for its app is not shown, so nobody is dragging it.
            if let destination = destinations[id] {
                deliver(event, to: destination, window: id)
            }
        case let .activeWindow(id):
            broadcast(event)
            if let id, case let .app(app)? = destinations[id] {
                bringForward(app)
            }
        case .zOrder, .cursor:
            broadcast(event)
        case .connected, .reconnecting, .ended, .signedOut, .failed, .serverTrusted, .certificateRefused,
             .launchResult:
            break
        }
    }

    /// Stops every Dock app and closes Kafes' own windows.
    func closeAll() {
        apps.values.forEach { $0.link.end() }
        apps.removeAll()
        destinations.removeAll()
        pending.removeAll()
        parked.removeAll()
        infos.removeAll()
        local.closeAll()
    }

    /// Shows a Dock app's windows in Kafes instead, for when the app could not start or
    /// went away. `unsent` are the commands it never got. A window appears once Kafes has
    /// its pixels: from `unsent`, or when the server next paints it.
    func dockAppFailed(bundleID: String, unsent: [(DockCommand, Data)]) {
        guard let (key, app) = apps.first(where: { $0.value.link.bundleID == bundleID }) else { return }
        apps[key] = nil
        for id in app.windows.sorted() {
            destinations[id] = .local
            if let info = infos[id] {
                local.handle(.windowUpserted(info))
            }
        }
        // Window states above are the latest; replay everything else in order.
        for (command, payload) in unsent {
            if case .window = command { continue }
            if let event = SessionEvent(command, payload: payload) {
                local.handle(event)
            }
        }
    }

    /// The Dock app in front let another one come forward; tell that one to.
    func yielded(to bundleID: String) {
        apps.values.first { $0.link.bundleID == bundleID }?.link.send(.activate, payload: Data())
    }

    // MARK: Routing

    private func resolve(_ id: UInt32, appID: String?) {
        guard pending[id] != nil else { return }
        // The wait for the application ended long ago for a parked window.
        if appID == nil, parked[id] != nil { return }
        let key = appID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if !key.isEmpty, apps[key] == nil, infos[id]?.visible == nil {
            parked[id] = appID
            return
        }
        parked[id] = nil
        guard let events = pending.removeValue(forKey: id) else { return }
        let destination = destination(appID: appID, title: infos[id]?.title ?? "")
        destinations[id] = destination
        for event in events {
            deliver(event, to: destination, window: id)
        }
    }

    private func destination(appID: String?, title: String) -> Destination {
        let appID = appID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !appID.isEmpty else { return .local }
        let key = appID.lowercased()
        if let app = apps[key] {
            return .app(app)
        }
        guard let link = makeApp(appID, DockAppBundle.displayName(title: title, appID: appID)) else {
            return .local
        }
        let app = DockApp(appID: appID, link: link)
        apps[key] = app
        return .app(app)
    }

    private func deliver(_ event: SessionEvent, to destination: Destination, window id: UInt32) {
        switch destination {
        case .local:
            local.handle(event)
        case let .app(app):
            if case .windowUpserted = event, app.windows.insert(id).inserted {
                app.generation += 1
            }
            if case let .windowIcon(_, big, _, _, _) = event {
                // The first icon, then the first big one, is the app's Dock icon.
                if app.hasBigIcon || (app.hasIcon && !big) { return }
                app.hasIcon = true
                app.hasBigIcon = big
            }
            if let (command, payload) = DockCommand.carrying(event) {
                app.link.send(command, payload: payload)
            }
        }
    }

    private func broadcast(_ event: SessionEvent) {
        local.handle(event)
        guard let (command, payload) = DockCommand.carrying(event) else { return }
        apps.values.forEach { $0.link.send(command, payload: payload) }
    }

    /// Windows activated one of `app`'s windows. Bring the app forward if the user is in
    /// Kafes or another Dock app, but never take the focus from an unrelated Mac app.
    /// The app in front must let go first, or macOS ignores the request.
    private func bringForward(_ app: DockApp) {
        guard let front = frontmostBundleID(), front != app.link.bundleID else { return }
        if front == ownBundleID {
            yieldActivation(app.link.bundleID)
            app.link.send(.activate, payload: Data())
        } else if let other = apps.values.first(where: { $0.link.bundleID == front }) {
            // It answers once it has let go, and `yielded(to:)` brings `app` forward.
            other.link.send(.yieldActivation(bundleID: app.link.bundleID), payload: Data())
        }
    }

    private func endWhenStillEmpty(_ app: DockApp) {
        let generation = app.generation
        DispatchQueue.main.asyncAfter(deadline: .now() + emptyAppGrace) { [weak self, weak app] in
            guard let self, let app, app.windows.isEmpty, app.generation == generation,
                  self.apps[app.appID.lowercased()] === app
            else {
                return
            }
            self.apps[app.appID.lowercased()] = nil
            app.link.end()
        }
    }

    static func yieldOwnActivation(to bundleID: String) {
        if #available(macOS 14.0, *) {
            NSApp.yieldActivation(toApplicationWithBundleIdentifier: bundleID)
        }
    }
}
