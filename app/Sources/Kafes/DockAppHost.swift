import CKafes
import AppKit

/// The Kafes side of one Dock app: launches it, holds its commands until it connects, and
/// passes its input on to the session.
final class DockAppHost: DockAppLink {
    let bundle: DockAppBundle
    /// Called when the app could not start or went away while still wanted.
    var onFailure: (() -> Void)?
    /// Called when the app let another Dock app, named by bundle ID, come forward.
    var onYielded: ((String) -> Void)?
    /// How long the app has to connect after it is launched.
    static let connectTimeout: TimeInterval = 10

    private weak var control: RemoteControl?
    private var channel: DockChannel<DockRequest>?
    private var unsent: [(DockCommand, Data)]
    private var unsentBytes = 0
    private var writing = false
    private var ended = false
    /// The width of the icon saved into the bundle, to keep the largest.
    private var savedIconWidth = 0

    var bundleID: String {
        bundle.bundleID
    }

    init(bundle: DockAppBundle, geometry: DesktopGeometry, control: RemoteControl) {
        self.bundle = bundle
        self.control = control
        unsent = [(.setup(name: bundle.name, screenFrame: geometry.screenFrame, scale: geometry.scale), Data())]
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
            DispatchQueue.main.async {
                NSLog("Kafes: could not start %@: %@", self?.bundle.url.path ?? "", error.localizedDescription)
                self?.fail()
            }
        }
        // An app that starts but never says hello would hold its windows, and their
        // pixels, forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.connectTimeout) { [weak self] in
            guard let self, self.channel == nil, !self.ended else { return }
            NSLog("Kafes: %@ did not connect", self.bundle.url.path)
            self.fail()
        }
    }

    /// Connects the app once it has said who it is.
    func attach(_ channel: DockChannel<DockRequest>) {
        guard !ended, self.channel == nil else {
            channel.close()
            return
        }
        self.channel = channel
        channel.onMessage = { [weak self] request, _ in self?.handle(request) }
        channel.onClose = { [weak self] in
            guard let self, !self.ended else { return }
            self.channel = nil
            self.fail()
        }
        flush()
    }

    func send(_ command: DockCommand, payload: Data) {
        guard !ended else { return }
        if case let .icon(width, height) = command, width > savedIconWidth,
           let image = WindowManager.image(width: width, height: height, rgba: payload, scale: 1) {
            savedIconWidth = width
            bundle.setIcon(image)
        }
        // Consecutive paints of the same region supersede one another. Keep
        // every distinct delta and preserve window creation/deletion order.
        if case .pixels = command, let previous = unsent.last, previous.0 == command {
            unsentBytes -= unsent.removeLast().1.count
        }
        unsent.append((command, payload))
        let cost = if case let .scroll(_, move) = command { move.paintBytes } else { payload.count }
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
        guard let channel, !writing, !unsent.isEmpty else { return }
        writing = true
        for (command, payload) in unsent {
            channel.send(command, payload: payload)
        }
        unsent.removeAll()
        unsentBytes = 0
        channel.afterWrites { [weak self] in
            self?.writing = false
            self?.flush()
        }
    }

    func end() {
        ended = true
        unsent.removeAll()
        channel?.close()
        channel = nil
    }

    private func fail() {
        guard !ended else { return }
        end()
        onFailure?()
    }

    private func handle(_ request: DockRequest) {
        guard let control else { return }
        switch request {
        case .hello:
            break
        case let .mouseMove(x, y):
            control.mouseMove(x: x, y: y)
        case let .mouseButton(x, y, button, pressed):
            control.mouseButton(x: x, y: y, button: button, pressed: pressed)
        case let .mouseWheel(vertical, units):
            control.mouseWheel(vertical: vertical, units: units)
        case let .keyboardLayout(layout):
            control.keyboardLayout(layout)
        case let .key(code, pressed):
            control.key(macKeyCode: code, pressed: pressed)
        case let .text(text):
            control.text(text)
        case .releaseAll:
            control.releaseAll()
        case let .activateWindow(id, active):
            control.activateWindow(id, active: active)
        case let .minimize(id):
            control.minimizeWindow(id)
        case let .restore(id):
            control.restoreWindow(id)
        case let .close(id):
            control.closeWindow(id)
        case let .move(id, frame):
            control.moveWindow(id, frame: frame)
        case let .yielded(bundleID):
            onYielded?(bundleID)
        }
    }
}

/// Listens for Dock apps and hands each connection to the host of the app that sent it.
final class DockHub {
    private let listener: DockListener
    private var hosts: [String: DockAppHost] = [:]

    init?() {
        guard let path = try? DockAppBundle.socketPath(), let listener = DockListener(path: path) else {
            return nil
        }
        self.listener = listener
        listener.onConnection = { [weak self] channel in self?.accept(channel) }
    }

    /// Prepares the bundle for a Windows app and starts it.
    func start(
        host: String, appID: String, name: String, geometry: DesktopGeometry,
        control: RemoteControl, bundle: DockAppBundle? = nil
    ) throws -> DockAppHost {
        let bundle = try bundle ?? DockAppBundle.prepare(host: host, appID: appID, name: name)
        let app = DockAppHost(bundle: bundle, geometry: geometry, control: control)
        hosts[bundle.bundleID] = app
        app.launch()
        return app
    }

    func removeSocketFile() {
        listener.removeSocketFile()
    }

    private func accept(_ channel: DockChannel<DockRequest>) {
        // The first message says which app is calling; until then the channel keeps itself.
        channel.onMessage = { [weak self, unowned channel] request, _ in
            guard case let .hello(key) = request, let self, let host = self.hosts[key] else {
                channel.close()
                return
            }
            self.hosts[key] = nil
            host.attach(channel)
        }
        channel.start()
    }
}
