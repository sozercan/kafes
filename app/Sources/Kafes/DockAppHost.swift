import AppKit

/// The Kafes side of one Dock app: launches it, holds its commands until it connects, and
/// passes its input on to the session.
@MainActor
final class DockAppHost: DockAppLink {
    let bundle: DockAppBundle
    /// Called when the app could not start or went away while still wanted.
    var onFailure: (() -> Void)?
    /// Called when the app let another Dock app, named by bundle ID, come forward.
    var onYielded: ((String) -> Void)?
    /// Called when the app reports where a window belongs after full screen.
    var onHomeChanged: ((UInt32, RemoteWindow.Home?) -> Void)?
    /// Called when the user keeps the app in the Start menu or removes it.
    var onKeep: ((Bool) -> Void)?
    /// Called when the user drops Mac files on a window.
    var onDrop: (([URL], UInt32) -> Void)?
    /// How long the app has to connect after it is launched.
    static let connectTimeout: TimeInterval = 10

    private enum Connection {
        case connecting, ended
        case ready(DockChannel<DockRequest>), writing(DockChannel<DockRequest>)
    }
    private var connection = Connection.connecting
    private weak var control: RemoteControl?
    private var unsent: [DockCommand]
    private var unsentBytes = 0
    /// References to live recovery surfaces, already charged to the router's
    /// budget. Copy one window per write batch once the proxy is ready.
    private var initialSurfaces: [UInt32: WindowSurface] = [:]
    private var activeID: UInt32?
    /// The width of the icon saved into the bundle, to keep the largest.
    private var savedIconWidth = 0

    var bundleID: String {
        bundle.bundleID
    }

    init(bundle: DockAppBundle, geometry: DesktopGeometry, textShortcuts: Bool = true, takesFiles: Bool = false,
         control: RemoteControl) {
        self.bundle = bundle
        self.control = control
        unsent = [.setup(name: bundle.name, geometry: geometry, textShortcuts: textShortcuts, takesFiles: takesFiles)]
    }

    func launch() {
        // A copy left over from an earlier session has nothing to show.
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).forEach { $0.terminate() }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = [DockAppBundle.proxyArgument]
        configuration.activates = false
        configuration.addsToRecentItems = false
        // Without this, Launch Services sees the same executable as Kafes and just
        // activates Kafes.
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: bundle.url, configuration: configuration) { [weak self] _, error in
            guard let error else { return }
            DispatchQueue.main.async { [weak self] in
                NSLog("Kafes: could not start %@: %@", self?.bundle.url.path ?? "", error.localizedDescription)
                self?.fail()
            }
        }
        // An app that starts but never says hello would hold its windows, and their
        // pixels, forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.connectTimeout) { [weak self] in
            guard let self, case .connecting = self.connection else { return }
            NSLog("Kafes: %@ did not connect", self.bundle.url.path)
            self.fail()
        }
    }

    /// Connects the app once it has said who it is.
    func attach(_ channel: DockChannel<DockRequest>) {
        guard case .connecting = connection else {
            channel.close()
            return
        }
        connection = .ready(channel)
        channel.onMessage = { [weak self] request in
            guard let self else { return }
            switch request {
            case let .input(input): control?.send(input)
            case let .yielded(bundleID): onYielded?(bundleID)
            case let .home(id, home): onHomeChanged?(id, home)
            case let .keepInStartMenu(keep): onKeep?(keep)
            case let .dropped(files, window): onDrop?(files, window)
            case .hello: break
            }
        }
        channel.onClose = { [weak self] in self?.fail() }
        flush()
    }

    func replay(_ surface: WindowSurface, id: UInt32) {
        if case .ended = connection { return }
        initialSurfaces[id] = surface
        flush()
    }

    func share(_ update: PictureUpdate, id: UInt32, contentWidth: Int, contentHeight: Int) -> Bool {
        // The replay of the window includes the picture.
        if initialSurfaces[id] != nil { return true }
        let channel: DockChannel<DockRequest>
        switch connection {
        case let .ready(ready), let .writing(ready): channel = ready
        case .connecting: return false
        case .ended: return true
        }
        // A picture that still waits is no use once a newer one shows everywhere that it does.
        if case let .windowPicture(waitingID, width, height, waiting) = unsent.last?.update, waitingID == id,
           width == contentWidth, height == contentHeight, update.covers(waiting) {
            unsent.removeLast()
            unsentBytes -= waiting.layout.bytes
        }
        guard let picture = update.picture, let copy = channel.pictures.copy(picture) else { return false }
        var update = update
        update.slot = copy.slot
        update.layout = copy.layout
        update.copy = copy
        update.picture = nil
        send(.display(.windowPicture(id: id, contentWidth: contentWidth, contentHeight: contentHeight, update)))
        return true
    }

    func send(_ command: DockCommand) {
        if case .ended = connection { return }
        // The router has already applied these deltas. Replaying a scroll
        // again after the initial bitmap would move its rows twice.
        switch command.update {
        case let .windowPixels(id, width, height, region, _):
            if let surface = initialSurfaces[id] {
                if surface.width == width, surface.height == height { return }
                initialSurfaces[id] = nil
            }
            // Only consecutive paints of the same region supersede one another.
            if case let .windowPixels(oldID, w, h, rect, data) = unsent.last?.update,
               oldID == id, w == width, h == height, rect == region {
                unsent.removeLast()
                unsentBytes -= data.count
            }
        case let .windowScroll(id, _, _) where initialSurfaces[id] != nil:
            return
        case let .activeWindow(id):
            activeID = id
        case let .windowDeleted(id):
            if activeID == id { activeID = nil }
            initialSurfaces[id] = nil
        case let .windowIcon(_, _, width, height, rgba) where width > savedIconWidth:
            if let image = DockAppBundle.icon(width: width, height: height, rgba: rgba) {
                savedIconWidth = width
                bundle.setIcon(image)
            }
        default:
            break
        }
        unsent.append(command)
        let cost = command.update?.deliveryBytes ?? 0
        unsentBytes += cost
        // A stalled proxy yields to local rendering. Never discard arbitrary
        // dirty rectangles or block the main thread behind a socket write.
        if unsent.count > 4096 || (unsentBytes > 96 << 20 && unsentBytes > cost) {
            fail()
            return
        }
        flush()
    }

    private func flush() {
        guard case let .ready(channel) = connection, !unsent.isEmpty || !initialSurfaces.isEmpty else { return }
        connection = .writing(channel)
        var activate = false
        for command in unsent {
            if command == .activate {
                activate = true
                continue
            }
            // A later handoff supersedes any activation waiting for pixels.
            if case .yieldActivation = command { activate = false }
            channel.send(command)
        }
        unsent.removeAll()
        unsentBytes = 0
        // Give the active window pixels before bringing the proxy forward.
        // Otherwise its first visible sibling can take keyboard focus.
        let first = activeID.flatMap { initialSurfaces[$0] != nil ? $0 : nil } ?? initialSurfaces.keys.first
        if let id = first, let surface = initialSurfaces.removeValue(forKey: id) {
            surface.sendBands(id: id, to: channel.send)
        }
        if activate { channel.send(.activate) }
        channel.afterWrites { [weak self] in
            guard let self, case let .writing(channel) = self.connection else { return }
            self.connection = .ready(channel)
            self.flush()
        }
    }

    func end() {
        switch connection {
        case let .ready(channel), let .writing(channel):
            channel.onMessage = nil
            channel.close()
        case .connecting, .ended: break
        }
        connection = .ended
        unsent.removeAll()
        initialSurfaces.removeAll()
    }

    private func fail() {
        if case .ended = connection { return }
        end()
        onFailure?()
    }
}

/// Listens for Dock apps and hands each connection to the host of the app that sent it.
@MainActor
final class DockHub {
    private let path: String
    private let listener: DispatchSourceRead
    private var hosts: [String: DockAppHost] = [:]

    init?(path: String) {
        self.path = path
        unlink(path)
        guard let fd = dockSocket(path, Darwin.bind) else { return nil }
        guard chmod(path, 0o600) == 0, listen(fd, 16) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            Darwin.close(fd)
            unlink(path)
            return nil
        }
        listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
        listener.acceptConnections { [weak self] client in
            DispatchQueue.main.async { [weak self] in
                guard let self else { Darwin.close(client); return }
                self.accept(DockChannel(fd: client))
            }
        }
    }

    deinit { listener.cancel() }

    /// Prepares the bundle for a Windows app and starts it.
    func start(
        host: String, appID: String, name: String, geometry: DesktopGeometry, textShortcuts: Bool,
        takesFiles: Bool, control: RemoteControl, bundle: DockAppBundle? = nil
    ) throws -> DockAppHost {
        let bundle = try bundle ?? DockAppBundle.prepare(host: host, appID: appID, name: name)
        let app = DockAppHost(bundle: bundle, geometry: geometry, textShortcuts: textShortcuts, takesFiles: takesFiles, control: control)
        hosts[bundle.bundleID] = app
        app.launch()
        return app
    }

    func removeSocketFile() { unlink(path) }

    private func accept(_ channel: DockChannel<DockRequest>) {
        // The first message says which app is calling; until then the channel keeps itself.
        channel.onMessage = { [weak self, unowned channel] request in
            guard case let .hello(key) = request, let host = self?.hosts.removeValue(forKey: key) else {
                channel.close()
                return
            }
            host.attach(channel)
        }
        channel.start()
    }
}
