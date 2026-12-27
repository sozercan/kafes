import CKafes
import CryptoKit
import Foundation

enum CoreEvent {
    case connected
    case reconnecting
    case ended(String)
    /// Windows signed the session out, as it does soon after the last program closes.
    case signedOut
    case failed(String)
    /// The PC presented a certificate the connection does not trust, with this SHA-256
    /// fingerprint, so the session ended before the password was sent.
    case certificateRefused(String)
    case serverTrusted(ServerTrust)
    case launchResult(program: String, failure: String?)
    /// A program needs the display to stay on, such as for a video or a call, or no longer.
    case displayRequired(Bool)
    case desktopReset(width: Int, height: Int)
    case windowUpserted(RemoteWindowInfo)
    case windowDeleted(UInt32)
    /// The full desktop is window 0.
    case pixels(id: UInt32, width: Int, height: Int, region: KafesRect, bgra: Data)
    case scroll(id: UInt32, move: WindowScroll, rows: Data)
    case activeWindow(UInt32?)
    /// Topmost first.
    case zOrder([UInt32])
    case cursor(RemoteCursor)
    case textInputArea(KafesRect?)
    /// Windows left a move or resize of this window to the app, or ended it: a
    /// KAFES_MOVE_SIZE_* value.
    case moveSize(id: UInt32, kind: Int)
    /// In answer to `requestApplicationID`.
    case applicationID(window: UInt32, id: String)
    case notification(WindowsNotificationEvent)
    /// Whether Windows takes fingers now, or only a mouse.
    case touchAvailable(Bool)

    init(state: UInt32, message: String) {
        switch Int(state) {
        case KAFES_STATE_CONNECTED: self = .connected
        case KAFES_STATE_RECONNECTING, KAFES_STATE_RESIZE_FALLBACK: self = .reconnecting
        case KAFES_STATE_ENDED: self = .ended(message)
        case KAFES_STATE_SIGNED_OUT: self = .signedOut
        case KAFES_STATE_CERTIFICATE_REFUSED: self = .certificateRefused(message)
        default: self = .failed(message)
        }
    }

    /// The memory the event holds until the main thread handles it.
    var bytes: Int {
        switch self {
        case let .pixels(_, _, _, _, bgra): return bgra.count
        case let .scroll(_, move, rows): return max(rows.count, move.paintBytes)
        case let .cursor(.bitmap(_, _, _, _, bytes)): return bytes.count
        default: return 0
        }
    }
}

/// Raw values are those of `clipboard_mode` in the core.
enum ClipboardMode: Int, CaseIterable {
    case off, text, textAndImages

    var title: String {
        switch self {
        case .off: return "Off"
        case .text: return "Text only"
        case .textAndImages: return "Text and images"
        }
    }
}

struct ConnectionSettings {
    enum Mode: String, CaseIterable {
        case apps, desktop
    }

    var host: String
    var username: String
    var password: String
    var domain = ""
    var mode = Mode.apps
    var scalePercent = 200
    var audio = true
    var microphone = false
    var camera = false
    var removesEcho = true
    var clipboard = ClipboardMode.text
    /// Windows can read and change everything in it while connected.
    var folder: URL?
    var printer = false
    /// The whole screen of this device as another camera, once the user starts a broadcast.
    var screen = false
    /// The notifications of all Windows apps, with a helper that runs on the PC.
    var notifications = false
    /// The copies of files that Windows apps work on. Set while connected.
    var openedFiles: URL?
    /// `nil` to connect directly.
    var tunnel: Tailcat.Tunnel?
    var savesPassword = true
    /// Who signed in with a work account. Saved once Windows accepts it.
    var entraProfiles: EntraProfiles?
    /// What to open right after connecting, unless something is open already.
    var startProgram = ""
    /// Also if something is open already, as the user asked for this one.
    var opensStartProgram = false
    /// No Network Level Authentication. Only for the mock host.
    var insecure = false

    var pc: SavedPC { SavedPC(host: host, username: username, domain: domain) }
    var entraSetup: String? { tunnel?.entraSetup }
    var accountKey: String { pc.account.lowercased() }
    /// Whose files Windows gets. The same name can lead to another PC through Tailcat, which the
    /// key of its server tells.
    var filesKey: String {
        guard let tunnel else { return accountKey }
        let address = String(tunnel.input.prefix { $0 != "\n" })
        return accountKey + "\n" + (TailcatTunnel.run("validate", input: address) ?? address)
    }
    /// The same for what iOS keeps outside of Kafes, such as notifications. It names nothing.
    var destination: String {
        SHA256.hash(data: Data(filesKey.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

struct SessionError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// One connection to a PC, through the C interface of the core.
@MainActor
final class CoreSession {
    typealias Handler = @MainActor (CoreEvent) -> Void

    /// Takes the core's callbacks on the session thread and hands them to the main thread.
    private final class Relay: @unchecked Sendable {
        /// Read and written on the main thread only.
        var handler: Handler?
        /// Read and written on the main thread only.
        var clipboardReady: (@MainActor () -> Void)?
        let budget = DeliveryBudget()

        func post(_ event: CoreEvent) {
            budget.deliver(event.bytes) {
                MainActor.assumeIsolated { self.handler?(event) }
            }
        }
    }

    private var handle: OpaquePointer?
    private let relay = Relay()

    /// Called when `nextClipboardEvent` has something.
    var onClipboardReady: (() -> Void)? {
        get { relay.clipboardReady }
        set { relay.clipboardReady = newValue }
    }

    init(settings: ConnectionSettings, trust: ServerTrust, authorization: EntraRequest? = nil, desktop: PixelSize,
         workArea: KafesRect, handler: @escaping Handler) throws {
        guard settings.entraSetup == authorization?.setup else {
            throw SessionError(message: "Microsoft Entra sign-in is incomplete.")
        }
        defer { withExtendedLifetime(authorization) {} }
        relay.handler = handler
        var callbacks = Self.callbacks(for: relay)
        var message = [CChar](repeating: 0, count: 512)
        let capacity = message.count
        // Swift keeps each converted string alive for this call, and the core copies them.
        func create(host: UnsafePointer<CChar>, username: UnsafePointer<CChar>, password: UnsafePointer<CChar>,
                    domain: UnsafePointer<CChar>, sha256: UnsafePointer<CChar>?,
                    folder: UnsafePointer<CChar>?, files: UnsafePointer<CChar>?,
                    helper: UnsafePointer<CChar>?, tunnel: UnsafePointer<CChar>?) -> OpaquePointer? {
            var config = KafesConfig()
            config.host = host
            config.username = username
            config.password = password
            config.domain = domain
            config.desktop_width = UInt16(desktop.width)
            config.desktop_height = UInt16(desktop.height)
            config.scale_percent = UInt32(settings.scalePercent)
            config.work_area = workArea
            config.full_desktop = settings.mode == .desktop
            // `KeyCode` already turns Command into Ctrl, so that the Windows key can be typed too.
            config.command_as_control = false
            config.audio = settings.audio && !settings.insecure
            config.video = true
            config.shared_folder = folder
            config.opened_files = files
            config.tailcat_helper = helper
            config.tailcat_input = tunnel
            config.tailcat_pairing = settings.tunnel?.macNumber != nil
            config.entra = authorization?.handle
            config.screen = settings.screen && !settings.insecure
            config.printer = settings.printer && !settings.insecure
            config.notifications = settings.notifications
            // The core offers a camera only when iOS allows it, and a microphone always.
            config.microphone = settings.microphone && !settings.insecure
            config.remove_echo = settings.removesEcho
            config.clipboard_mode = settings.insecure ? 0 : UInt32(settings.clipboard.rawValue)
            config.camera = settings.camera && !settings.insecure
            config.insecure = settings.insecure
            config.server_trust = trust.kind
            config.server_certificate_sha256 = sha256
            return kafes_session_new(&config, nil, &callbacks, &message, capacity)
        }
        handle = create(host: settings.host, username: settings.username, password: settings.password,
                        domain: settings.domain, sha256: trust.sha256,
                        folder: settings.folder?.path, files: settings.openedFiles?.path,
                        helper: settings.tunnel?.helper.path, tunnel: settings.tunnel?.input)
        guard handle != nil else {
            relay.handler = nil
            throw SessionError(message: String(cString: message))
        }
    }

    private nonisolated static func relay(_ context: UnsafeMutableRawPointer?) -> Relay {
        // The session owns the relay for as long as the core can call back.
        Unmanaged<Relay>.fromOpaque(context!).takeUnretainedValue()
    }

    private nonisolated static func string(_ text: UnsafePointer<CChar>?) -> String {
        text.map { String(cString: $0) } ?? ""
    }

    private nonisolated static func callbacks(for relay: Relay) -> KafesCallbacks {
        var callbacks = KafesCallbacks()
        callbacks.context = Unmanaged.passUnretained(relay).toOpaque()
        callbacks.state = { context, state, message in
            CoreSession.relay(context).post(CoreEvent(state: state, message: CoreSession.string(message)))
        }
        callbacks.window_upserted = { context, window in
            guard let window = window?.pointee else { return }
            CoreSession.relay(context).post(.windowUpserted(RemoteWindowInfo(
                id: window.id, ownerID: window.owner_id, style: window.style, extendedStyle: window.extended_style,
                showState: window.show_state, title: CoreSession.string(window.title),
                frame: window.frame, visible: window.is_visible ? window.visible : nil
            )))
        }
        callbacks.window_deleted = { context, id in
            CoreSession.relay(context).post(.windowDeleted(id))
        }
        callbacks.desktop_reset = { context, width, height in
            CoreSession.relay(context).post(.desktopReset(width: Int(width), height: Int(height)))
        }
        callbacks.window_pixels = { context, id, width, height, region, bgra, length in
            guard let bgra else { return }
            CoreSession.relay(context).post(.pixels(
                id: id, width: Int(width), height: Int(height), region: region, bgra: Data(bytes: bgra, count: length)
            ))
        }
        callbacks.window_pixels_owned = { context, id, width, height, region, bgra, length in
            guard let bgra else { return }
            let pixels = Data(bytesNoCopy: bgra, count: length, deallocator: .custom { pointer, size in
                kafes_pixels_free(pointer.assumingMemoryBound(to: UInt8.self), size)
            })
            CoreSession.relay(context).post(.pixels(
                id: id, width: Int(width), height: Int(height), region: region, bgra: pixels
            ))
        }
        callbacks.window_scroll = { context, id, width, height, region, rows, count in
            guard let rows, count == Int(region.height) else { return }
            CoreSession.relay(context).post(.scroll(
                id: id, move: WindowScroll(contentWidth: Int(width), contentHeight: Int(height), region: region),
                rows: Data(bytes: rows, count: count * MemoryLayout<UInt16>.size)
            ))
        }
        callbacks.active_window = { context, id in
            CoreSession.relay(context).post(.activeWindow(id == 0 ? nil : id))
        }
        callbacks.z_order = { context, ids, count in
            CoreSession.relay(context).post(.zOrder(ids.map { Array(UnsafeBufferPointer(start: $0, count: count)) } ?? []))
        }
        callbacks.text_input_area = { context, valid, area in
            CoreSession.relay(context).post(.textInputArea(valid ? area : nil))
        }
        callbacks.cursor = { context, cursor in
            guard let cursor, let shape = RemoteCursor(cursor.pointee) else { return }
            CoreSession.relay(context).post(.cursor(shape))
        }
        callbacks.launch_result = { context, program, ok, detail in
            CoreSession.relay(context).post(.launchResult(
                program: CoreSession.string(program), failure: ok ? nil : CoreSession.string(detail)
            ))
        }
        callbacks.display_required = { context, required in
            CoreSession.relay(context).post(.displayRequired(required))
        }
        callbacks.touch_available = { context, available in
            CoreSession.relay(context).post(.touchAvailable(available))
        }
        callbacks.move_size = { context, id, kind, _, _, _, _, _, _ in
            CoreSession.relay(context).post(.moveSize(id: id, kind: Int(kind)))
        }
        callbacks.application_id = { context, window, id in
            CoreSession.relay(context).post(.applicationID(window: window, id: CoreSession.string(id)))
        }
        callbacks.notification = { context, notification in
            guard let notification = notification?.pointee else { return }
            CoreSession.relay(context).post(.notification(.posted(WindowsNotification(
                id: notification.id, appName: CoreSession.string(notification.app_name), appID: CoreSession.string(notification.app_id),
                title: CoreSession.string(notification.title), body: CoreSession.string(notification.body)
            ))))
        }
        callbacks.notification_removed = { context, id in
            CoreSession.relay(context).post(.notification(.removed(id)))
        }
        callbacks.notifications_denied = { context in
            CoreSession.relay(context).post(.notification(.denied))
        }
        callbacks.clipboard_ready = { context in
            let relay = CoreSession.relay(context)
            DispatchQueue.main.async { MainActor.assumeIsolated { relay.clipboardReady?() } }
        }
        callbacks.server_trusted = { context, kind, sha256 in
            guard let trust = ServerTrust(kind: kind, sha256: sha256.map { String(cString: $0) }) else { return }
            CoreSession.relay(context).post(.serverTrusted(trust))
        }
        return callbacks
    }

    /// Ends the session. No event is delivered afterwards. Every session must be closed.
    /// `waits` until nothing of the session is left, so that the next one has the devices to itself.
    /// One that is not connected has none, and can be busy for seconds with the certificate of the PC.
    func close(waits: Bool) {
        relay.handler = nil
        relay.clipboardReady = nil
        // Wake a producer that waits for the main thread before joining its thread.
        relay.budget.cancel()
        if let handle {
            self.handle = nil
            guard !waits else { return kafes_session_free(handle) }
            DispatchQueue.global(qos: .userInitiated).async { [relay] in
                // The core can call back until this returns.
                withExtendedLifetime(relay) { kafes_session_free(handle) }
            }
        }
    }

    // MARK: Windows

    @discardableResult
    func launch(_ program: String, arguments: String = "", isAppID: Bool = false) -> Bool {
        guard let handle else { return false }
        return program.withCString { program in
            arguments.withCString { arguments in
                var request = KafesLaunch(program: program, arguments: arguments, working_directory: nil,
                                          is_app_user_model_id: isAppID)
                return kafes_session_launch(handle, &request)
            }
        }
    }

    func activate(_ id: UInt32) {
        if let handle { kafes_window_activate(handle, id, true) }
    }

    /// Asks which app a window belongs to.
    func requestApplicationID(_ id: UInt32) {
        if let handle { kafes_window_request_application_id(handle, id) }
    }

    func command(_ id: UInt32, _ command: Int) {
        if let handle { kafes_window_command(handle, id, UInt32(command)) }
    }

    func move(_ id: UInt32, to frame: KafesRect) {
        if let handle { kafes_window_move(handle, id, frame) }
    }

    func setWorkArea(_ area: KafesRect) {
        if let handle { kafes_set_work_area(handle, area) }
    }

    func resizeDesktop(_ size: PixelSize, scalePercent: Int) -> Bool {
        guard let handle else { return false }
        return kafes_resize_desktop(handle, UInt16(size.width), UInt16(size.height), UInt32(scalePercent))
    }

    /// Stops the pictures while nobody can see them. Sound, the microphone and the camera go on.
    func setVisible(_ visible: Bool) {
        if let handle { kafes_set_visible(handle, visible) }
    }

    func networkChanged(online: Bool) {
        if let handle { kafes_network_changed(handle, online) }
    }

    // MARK: Clipboard

    func offerClipboard(text: Bool, image: Bool) {
        if let handle { kafes_clipboard_offer(handle, text, image) }
    }

    func answerClipboard(_ data: Data?) {
        guard let handle else { return }
        guard let data else { return kafes_clipboard_answer(handle, nil, 0) }
        data.withUnsafeBytes { bytes in
            // An empty answer is not a refusal.
            var none: UInt8 = 0
            let start = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self)
            withUnsafePointer(to: &none) { kafes_clipboard_answer(handle, start ?? $0, bytes.count) }
        }
    }

    /// Returns a KAFES_CLIPBOARD_* value. `body` gets what was copied before this returns.
    func nextClipboardEvent(into context: UnsafeMutableRawPointer,
                            body: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int) -> Void) -> UInt32 {
        guard let handle else { return UInt32(KAFES_CLIPBOARD_NONE) }
        // From here on, the core asks again when there is more.
        kafes_poll_clipboard(handle)
        return kafes_clipboard_next(handle, context, body)
    }

    // MARK: Input

    func mouseMove(_ point: DesktopPoint) {
        if let handle { kafes_mouse_move(handle, point.x, point.y) }
    }

    func mouseButton(_ button: MouseButton, pressed: Bool, at point: DesktopPoint) {
        if let handle { kafes_mouse_button(handle, point.x, point.y, button.rawValue, pressed) }
    }

    func touch(_ touches: [KafesTouch]) {
        if let handle { kafes_touch(handle, touches, touches.count) }
    }

    func forgetTouches() {
        if let handle { kafes_touches_forget(handle) }
    }

    func wheel(vertical: Bool, units: Int16) {
        if let handle, units != 0 { kafes_mouse_wheel(handle, vertical, units) }
    }

    func key(_ code: UInt16, pressed: Bool) {
        if let handle { kafes_key(handle, code, pressed) }
    }

    func text(_ text: String) {
        if let handle { kafes_text(handle, text) }
    }

    func releaseAll() {
        if let handle { kafes_release_all(handle) }
    }
}

enum MouseButton: UInt8 {
    case left, middle, right
}

/// A pixel of the Windows desktop.
struct DesktopPoint: Equatable {
    var x: UInt16
    var y: UInt16
}
