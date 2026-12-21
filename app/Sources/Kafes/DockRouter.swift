import CKafes
import AppKit

/// Where the router sends one Windows app's windows: a Dock app process, or a fake in tests.
protocol DockAppLink: AnyObject {
    var bundleID: String { get }
    func send(_ command: DockCommand, payload: Data)
    /// Start this window with the router's current recovery bitmap.
    func replay(_ surface: WindowSurface, id: UInt32)
    /// Stops the Dock app; it quits once it sees the connection close.
    func end()
}

extension WindowSurface {
    /// Keep each payload within 16 MiB, even on a large Retina display.
    func sendBands(id: UInt32, to send: (DockCommand, Data) -> Void) {
        let bandRows = max((16 << 20) / (width * 4), 1)
        for top in stride(from: 0, to: height, by: bandRows) {
            let rows = top..<min(top + bandRows, height)
            let region = KafesRect(x: 0, y: Int32(top), width: UInt32(width), height: UInt32(rows.count))
            send(.pixels(id: id, contentWidth: width, contentHeight: height, region: region), bgra(rows: rows))
        }
    }
}

private extension RemoteWindowInfo {
    var keepsDockAppOpen: Bool {
        visible != nil || (showState == Self.showMinimized && !isTransient)
    }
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
        case let .scroll(id, move):
            self = .windowScroll(id: id, move: move, rows: payload)
        case let .active(id):
            self = .activeWindow(id)
        case let .zOrder(ids):
            self = .zOrder(ids)
        case let .textInputArea(area):
            self = .textInputArea(area)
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
        case let .windowScroll(id, move, rows):
            return (.scroll(id: id, move: move), rows)
        case let .activeWindow(id):
            return (.active(id), Data())
        case let .zOrder(ids):
            return (.zOrder(ids), Data())
        case let .textInputArea(area):
            return (.textInputArea(area), Data())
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

    /// Accumulate one bitmap while waiting for an app. Once attached, keep the
    /// same bitmap current so the window can move back to Kafes without a repaint.
    private final class BufferedWindow {
        var appID = ""
        var icons: [Bool: SessionEvent] = [:]
        var surface: WindowSurface?
        var surfaceBytes: Int { surface?.allocationSize ?? 0 }
        // A minimized window can report an offscreen sentinel instead of its restore frame.
        var lastPlacement: (frame: KafesRect, visible: KafesRect)?

        func absorb(_ event: SessionEvent) {
            switch event {
            case let .windowIcon(_, big, _, _, _):
                icons[big] = event
            case let .windowPixels(_, contentWidth, contentHeight, region, bgra):
                if surface?.width != contentWidth || surface?.height != contentHeight {
                    surface = WindowSurface(width: contentWidth, height: contentHeight)
                }
                surface?.write(region: region, bgra: bgra)
            case let .windowScroll(_, move, rows):
                surface?.scroll(move, rows: rows)
            default:
                break
            }
        }

        func replayMetadata(_ info: RemoteWindowInfo?, to deliver: (SessionEvent) -> Void) {
            if let info {
                // Give a new proxy the restore geometry before the minimized state.
                // Pixels follow both updates, so the window never appears as open.
                if info.showState == RemoteWindowInfo.showMinimized, !info.isTransient, let lastPlacement {
                    var placement = info
                    placement.showState = UInt32(KAFES_SHOW_NORMAL)
                    placement.frame = lastPlacement.frame
                    placement.visible = lastPlacement.visible
                    deliver(.windowUpserted(placement))
                }
                deliver(.windowUpserted(info))
            }
            [false, true].compactMap { icons[$0] }.forEach(deliver)
        }
    }

    private final class DockApp {
        let appID: String
        let link: DockAppLink
        var windows: [UInt32: BufferedWindow] = [:]
        var hasIcon = false
        var hasBigIcon = false
        var pendingEnd: DispatchWorkItem?

        init(appID: String, link: DockAppLink) {
            self.appID = appID
            self.link = link
        }
    }

    /// How long a new window waits for its application before Kafes shows it.
    var resolveTimeout: TimeInterval = 1
    /// Allow a window replacement without keeping a closed app in the Dock for seconds.
    private let emptyAppGrace: TimeInterval = 0.2
    /// Shared bitmap budget for running Dock apps and parked windows.
    var recoveryLimit = 256 << 20
    private var recoveryBytes = 0

    private let local: WindowManager
    private let requestApplicationID: (UInt32) -> Void
    private let makeApp: (_ appID: String, _ name: String) -> DockAppLink?
    private let frontmostBundleID: () -> String?
    private let yieldActivation: (_ bundleID: String) -> Void
    private let ownBundleID: String

    private var destinations: [UInt32: Destination] = [:]
    private var pending: [UInt32: BufferedWindow] = [:]
    private var activeID: UInt32?
    private var stacking: [UInt32] = []
    private var cursor: RemoteCursor?
    private var inputArea: KafesRect?
    /// Windows whose application is known but has no Dock app, and that are not shown,
    /// such as the hidden windows of the RemoteApp shell. Each goes to its application's
    /// Dock app once shown or once that app starts, so a hidden window never adds an icon
    /// to the Dock.
    private var parked: [UInt32: BufferedWindow] = [:]
    /// The last state of every window, to name new apps and to recover from a lost one.
    private var infos: [UInt32: RemoteWindowInfo] = [:]
    private var apps: [String: DockApp] = [:]
    /// While grouped, Kafes owns the live surfaces. Keep just the information
    /// needed to give these windows back to their Dock apps.
    private var grouped: [UInt32: BufferedWindow]?

    init(
        local: WindowManager,
        ownBundleID: String = Bundle.main.bundleIdentifier ?? DockAppBundle.mainBundleID,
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
            let previous = infos.updateValue(info, forKey: info.id)
            if parked[info.id] != nil {
                if info.keepsDockAppOpen {
                    unpark(info.id)
                }
            } else if let window = pending[info.id] {
                // A minimize can replace the only visible placement before replay.
                if let previous, let visible = previous.visible {
                    window.lastPlacement = (previous.frame, visible)
                }
                return
            } else if let destination = destinations[info.id] {
                deliver(event, to: destination, window: info.id)
            } else if info.ownerID != 0, let destination = destinations[info.ownerID] {
                // Dialogs and menus belong with the window that owns them.
                route(info.id, BufferedWindow(), owner: destination)
            } else {
                let window = BufferedWindow()
                let id = info.id
                pending[id] = window
                if info.ownerID != 0, let owner = parked[info.ownerID] {
                    resolve(id, appID: owner.appID)
                    return
                }
                if info.ownerID == 0 || pending[info.ownerID] == nil {
                    requestApplicationID(id)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + resolveTimeout) { [weak self, weak window] in
                    guard let self, let window, self.pending[id] === window else { return }
                    self.resolve(id, appID: nil)
                }
            }
        case let .applicationID(window, appID):
            resolve(window, appID: appID)
        case let .windowDeleted(id):
            infos[id] = nil
            grouped?[id] = nil
            if activeID == id { activeID = nil }
            stacking.removeAll { $0 == id }
            if takeParked(id) != nil { return }
            if pending.removeValue(forKey: id) != nil { return }
            guard let destination = destinations.removeValue(forKey: id) else { return }
            if case let .app(app) = destination {
                recoveryBytes -= app.windows.removeValue(forKey: id)?.surfaceBytes ?? 0
                endWhenStillEmpty(app)
            }
            deliver(event, to: destination, window: id)
        case let .windowPixels(id, _, _, _, _), let .windowScroll(id, _, _), let .windowIcon(id, _, _, _, _):
            if let buffer = parked[id] {
                recoveryBytes -= buffer.surfaceBytes
                // Avoid allocating an oversized hidden bitmap for every incoming
                // tile. Check the actual allocation, including row padding, below.
                if case let .windowPixels(_, width, height, _, _) = event, height > 0,
                   width > (recoveryLimit - recoveryBytes) / 4 / height {
                    buffer.surface = nil
                    return
                }
                buffer.absorb(event)
                cacheParkedSurface(buffer)
            } else if pending[id] != nil {
                pending[id]?.absorb(event)
            } else if let destination = destinations[id] {
                if case .windowScroll = event, case let .app(app) = destination {
                    app.windows[id]?.absorb(event)
                }
                if case .windowPixels = event, case let .app(app) = destination, let buffer = app.windows[id] {
                    recoveryBytes -= buffer.surfaceBytes
                    buffer.absorb(event)
                    if !retainForRecovery(buffer, in: app) {
                        dockAppFailed(bundleID: app.link.bundleID)
                        return
                    }
                }
                deliver(event, to: destination, window: id)
            }
        case let .moveSize(id, _):
            // A window still waiting for its app is not shown, so nobody is dragging it.
            if let destination = destinations[id] {
                deliver(event, to: destination, window: id)
            }
        case let .activeWindow(id):
            activeID = id
            broadcast(event)
            if let id, case let .app(app)? = destinations[id] {
                bringForward(app)
            }
        case let .zOrder(ids):
            stacking = ids
            broadcast(event)
        case let .cursor(shape):
            cursor = shape
            broadcast(event)
        case let .textInputArea(area):
            inputArea = area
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
        recoveryBytes = 0
        activeID = nil
        stacking = []
        cursor = nil
        inputArea = nil
        destinations.removeAll()
        pending.removeAll()
        grouped = nil
        parked.removeAll()
        infos.removeAll()
        local.closeAll()
    }

    /// Closing a proxy link lets it quit without telling Windows to close the app.
    func setGrouped(_ enabled: Bool) {
        guard enabled != (grouped != nil) else { return }
        local.control.releaseAll()
        local.recover(activeID: activeID) {
            if let grouped {
                self.grouped = nil
                restoreDockApps(grouped)
            } else {
                grouped = [:]
                for app in apps.values {
                    moveToKafes(app)
                }
                apps.removeAll()
            }
        }
    }

    private func moveToKafes(_ app: DockApp) {
        app.link.end()
        for (id, buffer) in app.windows {
            recoveryBytes -= buffer.surfaceBytes
            buffer.appID = app.appID
            attach(id, buffer, to: .local)
        }
    }

    private func restoreDockApps(_ grouped: [UInt32: BufferedWindow]) {
        for window in local.remoteWindows {
            let id = window.info.id
            guard let buffer = grouped[id] else { continue }
            buffer.surface = window.remoteView.surface
            local.handle(.windowDeleted(id))
            destinations[id] = nil
            pending[id] = buffer
        }
        // Resolve owners first so dialogs follow them. Each window also keeps
        // its own app ID in case its owner closed or changed while grouped.
        for (id, buffer) in grouped where infos[id]?.ownerID == 0 {
            resolve(id, appID: buffer.appID, restoring: true)
        }
        for (id, buffer) in grouped where pending[id] != nil {
            resolve(id, appID: buffer.appID, restoring: true)
        }
        local.handle(.zOrder(stacking))
    }

    /// Recover the complete contents, including pixels sent long before the
    /// proxy fell behind. The server may never repaint a static window.
    func dockAppFailed(bundleID: String) {
        guard let (key, app) = apps.first(where: { $0.value.link.bundleID == bundleID }) else { return }
        apps[key] = nil
        local.control.releaseAll()
        local.recover(activeID: activeID) {
            moveToKafes(app)
            attachParkedWindows(for: key, to: .local)
        }
    }

    /// The Dock app in front let another one come forward; tell that one to.
    func yielded(to bundleID: String) {
        apps.values.first { $0.link.bundleID == bundleID }?.link.send(.activate, payload: Data())
    }

    // MARK: Routing

    private func resolve(_ id: UInt32, appID: String?, restoring: Bool = false) {
        guard let window = pending.removeValue(forKey: id), let info = infos[id] else { return }
        if info.ownerID != 0, let owner = destinations[info.ownerID] {
            route(id, window, owner: owner)
            return
        }
        window.appID = appID ?? ""
        let key = Self.key(window.appID)
        // Park initially invisible helpers. A minimized window returning from
        // full screen already had a Dock tile, even without a prior placement.
        if !key.isEmpty, apps[key] == nil, info.visible == nil,
           (!restoring && window.lastPlacement == nil) || !info.keepsDockAppOpen {
            parked[id] = window
            cacheParkedSurface(window)
            // A visible dialog can be the first visible window of a hidden app.
            for child in waitingChildren(of: id) {
                resolve(child, appID: appID, restoring: restoring)
            }
            return
        }
        route(id, window)
    }

    private func waitingChildren(of id: UInt32) -> [UInt32] {
        pending.keys.filter { infos[$0]?.ownerID == id }
    }

    /// Keep the window's routing information even when its hidden bitmap won't fit.
    private func cacheParkedSurface(_ window: BufferedWindow) {
        if window.surfaceBytes > recoveryLimit - recoveryBytes {
            window.surface = nil
        }
        recoveryBytes += window.surfaceBytes
    }

    private func takeParked(_ id: UInt32) -> BufferedWindow? {
        guard let window = parked.removeValue(forKey: id) else { return nil }
        recoveryBytes -= window.surfaceBytes
        return window
    }

    /// Prefer a live app over cached pixels from dormant apps. During attachment
    /// its own parked windows are about to join it and must recover as a group.
    private func retainForRecovery(_ window: BufferedWindow, in app: DockApp) -> Bool {
        recoveryBytes += window.surfaceBytes
        guard recoveryBytes > recoveryLimit else { return true }
        guard window.surfaceBytes <= recoveryLimit else { return false }
        let key = Self.key(app.appID)
        for buffer in parked.values where buffer.surface != nil && Self.key(buffer.appID) != key {
            recoveryBytes -= buffer.surfaceBytes
            buffer.surface = nil
            if recoveryBytes <= recoveryLimit { return true }
        }
        return false
    }

    private func unpark(_ id: UInt32) {
        guard let window = takeParked(id) else { return }
        route(id, window)
    }

    private func route(_ id: UInt32, _ window: BufferedWindow, owner: Destination? = nil) {
        // Only replay focus if this group supplies the missing active window.
        let waitingForFocus = activeID.flatMap { destinations[$0] == nil ? $0 : nil }
        let destination = owner ?? destination(appID: window.appID, title: infos[id]?.title ?? "")
        attach(id, window, to: destination)
        if owner == nil, case .app = destinations[id] {
            attachParkedWindows(for: Self.key(window.appID), to: destination)
        }

        // Any attachment or send can synchronously move the group back to Kafes.
        // Only hand off activation after every dialog and parked window is ready.
        guard let focus = waitingForFocus, activeID == focus,
              case let .app(app) = destinations[focus] else { return }
        deliver(.activeWindow(focus), to: .app(app), window: focus)
        if case let .app(current) = destinations[focus], current === app {
            bringForward(app)
        }
    }

    private func attachParkedWindows(for key: String, to destination: Destination) {
        let ids = parked.compactMap { Self.key($0.value.appID) == key ? $0.key : nil }
        for id in ids {
            // Attaching one window can trigger recovery and drain the rest.
            if let buffer = takeParked(id) {
                attach(id, buffer, to: destination)
            }
        }
    }

    private func attach(_ id: UInt32, _ window: BufferedWindow, to destination: Destination) {
        if case let .app(app) = destination, apps[Self.key(app.appID)] === app {
            destinations[id] = destination
            app.windows[id] = window
            if !retainForRecovery(window, in: app) {
                dockAppFailed(bundleID: app.link.bundleID)
                return
            }
            window.replayMetadata(infos[id]) { event in
                if case .app = destinations[id] { deliver(event, to: destination, window: id) }
            }
            if case .app = destinations[id], let surface = window.surface {
                app.link.replay(surface, id: id)
            }
            window.icons.removeAll()
        } else {
            destinations[id] = .local
            if let info = infos[id] {
                local.windowUpserted(info, surface: window.surface, lastPlacement: window.lastPlacement)
                if grouped != nil {
                    if let owner = grouped?[info.ownerID] { window.appID = owner.appID }
                    if !Self.key(window.appID).isEmpty {
                        window.surface = nil
                        if let visible = info.visible { window.lastPlacement = (info.frame, visible) }
                        grouped?[id] = window
                    }
                }
            }
        }
        // State may have arrived before the proxy existed.
        if case .app = destinations[id] {
            if let cursor { deliver(.cursor(cursor), to: destination, window: id) }
            if let inputArea { deliver(.textInputArea(inputArea), to: destination, window: id) }
            if !stacking.isEmpty { deliver(.zOrder(stacking), to: destination, window: id) }
        }
        for child in waitingChildren(of: id) {
            if let buffer = pending.removeValue(forKey: child) {
                attach(child, buffer, to: destinations[id] ?? .local)
            }
        }
    }

    private static func key(_ appID: String) -> String {
        appID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func destination(appID: String?, title: String) -> Destination {
        let appID = appID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard grouped == nil, !appID.isEmpty else { return .local }
        let key = Self.key(appID)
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
            if let buffer = grouped?[id] {
                if case let .windowUpserted(info) = event, let visible = info.visible {
                    buffer.lastPlacement = (info.frame, visible)
                }
                if case .windowIcon = event { buffer.absorb(event) }
            }
            local.handle(event)
        case let .app(app):
            if case let .windowUpserted(info) = event {
                if let visible = info.visible {
                    app.windows[id]?.lastPlacement = (info.frame, visible)
                }
                if info.keepsDockAppOpen {
                    app.pendingEnd?.cancel()
                    app.pendingEnd = nil
                } else {
                    endWhenStillEmpty(app)
                }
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
        guard app.pendingEnd == nil,
              !app.windows.keys.contains(where: { infos[$0]?.keepsDockAppOpen == true }) else { return }
        let end = DispatchWorkItem { [weak self, weak app] in
            guard let self, let app, self.apps[Self.key(app.appID)] === app else { return }
            // Tray helpers may outlive the last window. Keep their contents in case
            // Windows shows them again without sending a fresh bitmap or app ID.
            for (id, window) in app.windows {
                self.destinations[id] = nil
                // The surface stays charged as it moves into the parked cache.
                window.appID = app.appID
                self.parked[id] = window
            }
            self.apps[Self.key(app.appID)] = nil
            app.link.end()
        }
        app.pendingEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + emptyAppGrace, execute: end)
    }

    static func yieldOwnActivation(to bundleID: String) {
        if #available(macOS 14.0, *) {
            NSApp.yieldActivation(toApplicationWithBundleIdentifier: bundleID)
        }
    }
}
