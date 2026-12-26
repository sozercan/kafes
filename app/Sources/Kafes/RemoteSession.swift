import AVFoundation
import Carbon.HIToolbox
import CKafes
import Foundation
import os

/// Local Instruments events across the session and Dock processes. A scroll
/// can produce many paints, so don't pair each input with an arbitrary frame.
enum FrameTrace {
    private static let log = OSSignposter(subsystem: "dev.kafes.Kafes", category: "Frame pacing")

    static func mark(_ name: StaticString, windowID: @autoclosure () -> UInt32? = nil) {
        guard log.isEnabled else { return }
        let id = windowID() ?? 0
        log.emitEvent(name, "window \(id, privacy: .public)")
    }
}

enum ClipboardMode: UInt32, CaseIterable {
    case off, text, full

    static func saved(for host: String, defaults: UserDefaults) -> ClipboardMode {
        guard let stored = defaults.object(forKey: "clipboardMode." + host.lowercased()) as? UInt32 else { return .text }
        return ClipboardMode(rawValue: stored) ?? .text
    }

    func save(for host: String, defaults: UserDefaults) {
        defaults.set(Int(rawValue), forKey: "clipboardMode." + host.lowercased())
    }

    var title: String {
        switch self {
        case .off: return "Off"
        case .text: return "Text only"
        case .full: return "Text, images and files"
        }
    }
}

struct DeviceSharing: Equatable {
    var microphone = false
    var camera = false
    /// A window or screen as another camera. macOS asks which one whenever an app starts it.
    var screen = false
    var folder: URL?
    var printer = false
}

struct ConnectionSettings {
    var host: String
    var username: String
    var password: String
    var domain: String
    var commandAsControl: Bool
    /// No Network Level Authentication. Only for the mock host.
    var insecure: Bool
    var fullDesktop = false
    /// The server certificates to accept.
    var serverTrust: ServerTrust = .firstUse
    var clipboard: ClipboardMode = .text
    var audio = true
    /// Keeps what the Mac plays out of its microphone.
    var removeEcho = true
    var video = true
    /// The notifications of all Windows apps, through a helper on the PC.
    var notifications = false
    var sharing = DeviceSharing()
    /// Where the Mac files opened on this PC are, or `nil` if it gets none.
    var openedFiles: URL?
    var tunnel: Tailcat.Tunnel?
    /// Public enrollment data only. Sign-in credentials never become connection preferences.
    var entraSetup: String? { tunnel?.entraSetup }
    var entraProfiles: EntraProfiles?
    var rememberEntra = false

    var accountKey: String {
        Keychain.account(host: host, username: username, domain: domain).lowercased()
    }

    /// Which PC gets the copies of the files opened there, and has the sessions the user keeps.
    /// Directly and through Tailcat, the same name can lead to different ones.
    var filesKey: String {
        guard let tunnel else { return accountKey }
        return accountKey + "\n" + (tunnel.serverKey ?? tunnel.input)
    }

    /// A retry may reuse the settings after an app permission has changed.
    func allowedSharing(
        status: (AVMediaType) -> AVAuthorizationStatus = AVCaptureDevice.authorizationStatus
    ) -> DeviceSharing {
        guard !insecure else { return DeviceSharing() }
        var allowed = sharing
        if allowed.microphone, status(.audio) != .authorized { allowed.microphone = false }
        if allowed.camera, status(.video) != .authorized { allowed.camera = false }
        return allowed
    }
}

struct RemoteWindowInfo: Codable, Equatable {
    static let showMinimized = UInt32(KAFES_SHOW_MINIMIZED)

    var id: UInt32
    var ownerID: UInt32
    var style: UInt32
    var extendedStyle: UInt32
    var showState: UInt32
    var title: String
    var frame: KafesRect
    /// The part to show; `nil` while the window is hidden or minimized.
    var visible: KafesRect?

    var isMinimized: Bool { showState == Self.showMinimized && !isTransient }

    var isMaximized: Bool { showState == UInt32(KAFES_SHOW_MAXIMIZED) }
    var canMinimize: Bool { style & 0x0002_0000 != 0 } // WS_MINIMIZEBOX
    var canMaximize: Bool { style & 0x0001_0000 != 0 } // WS_MAXIMIZEBOX
    var canResize: Bool { style & 0x0004_0000 != 0 } // WS_THICKFRAME

    /// Menus, tooltips and dropdowns: shown above everything and never focused.
    var isTransient: Bool {
        let popup: UInt32 = 0x8000_0000
        let caption: UInt32 = 0x00C0_0000
        let toolWindow: UInt32 = 0x0000_0080
        let noActivate: UInt32 = 0x0800_0000
        let hasCaption = style & caption == caption
        let ownedPopup = style & popup != 0 && ownerID != 0
        return extendedStyle & noActivate != 0 || (!hasCaption && (extendedStyle & toolWindow != 0 || ownedPopup))
    }
}

enum RemoteCursor: Codable, Equatable {
    case standard
    case hidden
    case bitmap(width: Int, height: Int, hotspotX: Int, hotspotY: Int, rgba: Data)

    init?(_ cursor: KafesCursor) {
        switch Int(cursor.kind) {
        case KAFES_CURSOR_HIDDEN: self = .hidden
        case KAFES_CURSOR_BITMAP:
            guard let rgba = cursor.rgba else { return nil }
            self = .bitmap(width: Int(cursor.width), height: Int(cursor.height),
                           hotspotX: Int(cursor.hotspot_x), hotspotY: Int(cursor.hotspot_y),
                           rgba: Data(bytes: rgba, count: cursor.rgba_len))
        default: self = .standard
        }
    }
}

enum SessionEvent {
    case connected
    case reconnecting(String, resizeFallback: Bool)
    case ended(String)
    /// Windows signed the session out, as it does about 20 seconds after the last program
    /// closes. Nothing is left running in it.
    case signedOut
    case failed(String)
    /// The connection trusted the PC as this says; remember it for the next connection.
    case serverTrusted(ServerTrust)
    /// The PC presented a certificate the connection does not trust, with this SHA-256
    /// fingerprint, so the session ended before the password was sent.
    case certificateRefused(String)
    case launchResult(program: String, failure: String?)
    /// A program needs the display to stay on, such as for a video or a call, or no longer.
    case displayRequired(Bool)
    case display(WindowEvent)
    case tray(TrayEvent)
    case notification(WindowsNotificationEvent)

    init(state: UInt32, message: String) {
        switch Int(state) {
        case KAFES_STATE_CONNECTED: self = .connected
        case KAFES_STATE_RECONNECTING: self = .reconnecting(message, resizeFallback: false)
        case KAFES_STATE_RESIZE_FALLBACK: self = .reconnecting(message, resizeFallback: true)
        case KAFES_STATE_ENDED: self = .ended(message)
        case KAFES_STATE_SIGNED_OUT: self = .signedOut
        case KAFES_STATE_CERTIFICATE_REFUSED: self = .certificateRefused(message)
        default: self = .failed(message)
        }
    }
}

/// Local windows and Dock apps consume exactly the same updates.
enum WindowEvent: Codable, Equatable {
    /// The connection is down, or up again. Its windows stay, but take no input meanwhile.
    case interrupted(Bool)
    case desktopReset(width: UInt32, height: UInt32)
    case windowUpserted(RemoteWindowInfo)
    case windowDeleted(UInt32)
    case windowPixels(id: UInt32, contentWidth: Int, contentHeight: Int, region: KafesRect, bgra: Data)
    case windowScroll(id: UInt32, move: WindowScroll, rows: Data)
    case activeWindow(UInt32?)
    case zOrder([UInt32])
    case cursor(RemoteCursor)
    case textInputArea(KafesRect?)
    /// The application that owns a window, in answer to `requestApplicationID`.
    case applicationID(window: UInt32, id: String)
    /// A window's icon as straight-alpha RGBA rows; `big` is the Alt-Tab size.
    case windowIcon(id: UInt32, big: Bool, width: Int, height: Int, rgba: Data)
    /// The user started moving or resizing a window, which the Mac now does; `nil` when
    /// the server ended it.
    case moveSize(id: UInt32, MoveSizeRequest?)

    /// The Dock socket carries these bytes outside the JSON header.
    var payload: Data {
        switch self {
        case let .windowPixels(_, _, _, _, bytes), let .windowScroll(_, _, bytes),
             let .windowIcon(_, _, _, _, bytes), let .cursor(.bitmap(_, _, _, _, bytes)):
            return bytes
        default: return Data()
        }
    }

    var deliveryBytes: Int {
        if case let .windowScroll(_, move, rows) = self { return max(rows.count, move.paintBytes) }
        return payload.count
    }
}

enum RemoteInput: Codable, Equatable {
    enum Button: UInt8, Codable { case left, middle, right, back, forward }

    case mouseMove(x: UInt16, y: UInt16)
    case mouseButton(x: UInt16, y: UInt16, button: Button, pressed: Bool)
    case mouseWheel(vertical: Bool, units: Int16)
    case keyboardLayout(UInt32)
    case key(code: UInt16, pressed: Bool)
    case text(String)
    case releaseAll
    case activateWindow(id: UInt32, active: Bool)
    case minimize(UInt32)
    case maximize(UInt32)
    case restore(UInt32)
    case close(UInt32)
    /// `frame` is the whole window, as in `RemoteWindowInfo.frame`.
    case move(id: UInt32, frame: KafesRect)
}

/// What the user does in Windows while something waits to press keys there.
struct UserInput {
    /// Counts clicks and typing, which can move the focus within a window.
    private(set) var actions = 0
    /// The modifiers held in Windows, which change what other keys do.
    private(set) var modifiers = Set<UInt16>()

    mutating func note(_ input: RemoteInput) {
        switch input {
        case .mouseButton(_, _, _, pressed: true): actions += 1
        case let .key(code, pressed):
            if !(kVK_RightCommand...kVK_Function).contains(Int(code)) {
                if pressed { actions += 1 }
            } else if pressed {
                modifiers.insert(code)
            } else {
                modifiers.remove(code)
            }
        case let .text(text) where !text.isEmpty: actions += 1
        case .releaseAll: modifiers.removeAll()
        default: break
        }
    }
}

protocol RemoteControl: AnyObject {
    func send(_ input: RemoteInput)
}

extension KafesRect: @retroactive Codable {
    private enum CodingKeys: String, CodingKey {
        case x, y, width, height
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            x: try container.decode(Int32.self, forKey: .x),
            y: try container.decode(Int32.self, forKey: .y),
            width: try container.decode(UInt32.self, forKey: .width),
            height: try container.decode(UInt32.self, forKey: .height)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(x, forKey: .x)
        try container.encode(y, forKey: .y)
        try container.encode(width, forKey: .width)
        try container.encode(height, forKey: .height)
    }
}

/// One connection to a Windows host. Used on the main thread only.
final class RemoteSession: RemoteControl {
    /// From all of the Mac apps.
    private(set) var userInput = UserInput()

    /// Receives the core's callbacks on the session thread and hands them to the main thread.
    private final class Relay {
        /// Read and written on the main thread only.
        var handler: ((SessionEvent) -> Void)?

        /// Read and written on the main thread only.
        var pollClipboard: (() -> Void)?

        let budget = DeliveryBudget()

        func post(_ event: WindowEvent) {
            post(.display(event), bytes: event.deliveryBytes)
        }

        func post(_ event: SessionEvent, bytes: Int = 0) {
            budget.deliver(bytes) { self.handler?(event) }
        }

        func paint(_ id: UInt32, _ width: UInt32, _ height: UInt32, _ region: KafesRect, _ pixels: Data) {
            FrameTrace.mark("Pixels ready", windowID: id)
            post(.windowPixels(id: id, contentWidth: Int(width), contentHeight: Int(height), region: region, bgra: pixels))
        }
    }

    private var handle: OpaquePointer?
    private var clipboardTimer: Timer?
    private var isPollingClipboard = false
    /// Another poll was due during one.
    private var pollsClipboardAgain = false
    private let relay = Relay()
    let keyboardSource = KeyboardLayout.currentSourceID

    init(
        settings: ConnectionSettings,
        geometry: DesktopGeometry,
        workArea: KafesRect,
        authorization: EntraRequest? = nil,
        handler: @escaping (SessionEvent) -> Void
    ) throws {
        guard settings.entraSetup == authorization?.setup else {
            throw SessionError(message: "Microsoft Entra sign-in is incomplete.")
        }
        defer { withExtendedLifetime(authorization) {} }
        relay.handler = handler
        var callbacks = Self.callbacks(for: relay)
        var errorBuffer = [CChar](repeating: 0, count: 512)
        let errorCapacity = errorBuffer.count
        let size = geometry.pixelSize
        let sharing = settings.allowedSharing()
        let layout = KeyboardLayout.windowsID(for: keyboardSource)
        // Swift keeps each converted string alive for this call. Rust copies the config before returning.
        func create(host: UnsafePointer<CChar>, username: UnsafePointer<CChar>, password: UnsafePointer<CChar>,
                    domain: UnsafePointer<CChar>, sha256: UnsafePointer<CChar>?, folder: UnsafePointer<CChar>?,
                    files: UnsafePointer<CChar>?, helper: UnsafePointer<CChar>?,
                    input: UnsafePointer<CChar>?) -> OpaquePointer? {
            var config = KafesConfig(
                host: host, username: username, password: password, domain: domain,
                desktop_width: size.width, desktop_height: size.height,
                scale_percent: geometry.scalePercent, work_area: workArea,
                full_desktop: settings.fullDesktop, command_as_control: settings.commandAsControl,
                clipboard_mode: settings.insecure ? 0 : settings.clipboard.rawValue,
                audio: settings.audio && !settings.insecure, video: settings.video,
                microphone: sharing.microphone, remove_echo: settings.removeEcho, camera: sharing.camera, screen: sharing.screen, shared_folder: folder,
                opened_files: files,
                printer: sharing.printer, print_failed: {
                    DispatchQueue.main.async { AppDelegate.reportPrintFailure() }
                },
                notifications: settings.notifications && !settings.fullDesktop,
                keyboard_layout: layout, insecure: settings.insecure,
                server_trust: settings.serverTrust.kind, server_certificate_sha256: sha256,
                tailcat_helper: helper, tailcat_input: input, tailcat_pairing: settings.tunnel?.macNumber != nil,
                entra: authorization?.handle
            )
            return kafes_session_new(&config, nil, &callbacks, &errorBuffer, errorCapacity)
        }
        guard let created = create(
            host: settings.host, username: settings.username, password: settings.password, domain: settings.domain,
            sha256: settings.serverTrust.sha256, folder: sharing.folder?.path,
            files: settings.insecure ? nil : settings.openedFiles?.path, helper: settings.tunnel?.helper.path, input: settings.tunnel?.input
        ) else {
            relay.handler = nil
            throw SessionError(message: String(cString: errorBuffer))
        }
        handle = created
        if settings.clipboard != .off, !settings.insecure {
            clipboardTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                self?.pollClipboard()
            }
            relay.pollClipboard = { [weak self] in self?.pollClipboard() }
        }
    }

    private func pollClipboard() {
        // Reading the pasteboard can run the main run loop, and with it another poll or `close`.
        guard let handle else { return }
        guard !isPollingClipboard else {
            pollsClipboardAgain = true
            return
        }
        isPollingClipboard = true
        pollsClipboardAgain = false
        kafes_poll_clipboard(handle)
        isPollingClipboard = false
        if self.handle == nil {
            kafes_session_free(handle)
        } else if pollsClipboardAgain {
            // The core does not ask again until it is polled.
            DispatchQueue.main.async { [weak self] in self?.pollClipboard() }
        }
    }

    private static func callbacks(for relay: Relay) -> KafesCallbacks {
        var callbacks = KafesCallbacks()
        callbacks.context = Unmanaged.passUnretained(relay).toOpaque()
        callbacks.state = { context, state, message in
            RemoteSession.relay(context).post(SessionEvent(state: state, message: message.map(String.init(cString:)) ?? ""))
        }
        callbacks.window_upserted = { context, window in
            guard let window = window?.pointee else { return }
            RemoteSession.relay(context).post(.windowUpserted(RemoteWindowInfo(
                id: window.id, ownerID: window.owner_id, style: window.style, extendedStyle: window.extended_style,
                showState: window.show_state, title: window.title.map(String.init(cString:)) ?? "",
                frame: window.frame, visible: window.is_visible ? window.visible : nil
            )))
        }
        callbacks.window_deleted = { context, id in
            RemoteSession.relay(context).post(.windowDeleted(id))
        }
        callbacks.desktop_reset = { context, width, height in
            RemoteSession.relay(context).post(.desktopReset(width: width, height: height))
        }
        callbacks.window_pixels = { context, id, width, height, region, bgra, length in
            guard let bgra else { return }
            RemoteSession.relay(context).paint(id, width, height, region, Data(bytes: bgra, count: length))
        }
        callbacks.window_pixels_owned = { context, id, width, height, region, bgra, length in
            guard let bgra else { return }
            let pixels = Data(bytesNoCopy: bgra, count: length, deallocator: .custom { pointer, size in
                kafes_pixels_free(pointer.assumingMemoryBound(to: UInt8.self), size)
            })
            RemoteSession.relay(context).paint(id, width, height, region, pixels)
        }
        callbacks.window_scroll = { context, id, width, height, region, rows, count in
            guard let rows, count == Int(region.height) else { return }
            FrameTrace.mark("Scroll ready", windowID: id)
            let move = WindowScroll(contentWidth: Int(width), contentHeight: Int(height), region: region)
            RemoteSession.relay(context).post(.windowScroll(
                id: id, move: move, rows: Data(bytes: rows, count: count * MemoryLayout<UInt16>.size)
            ))
        }
        callbacks.active_window = { context, id in
            RemoteSession.relay(context).post(.activeWindow(id == 0 ? nil : id))
        }
        callbacks.z_order = { context, ids, count in
            let ids = ids.map { Array(UnsafeBufferPointer(start: $0, count: count)) } ?? []
            RemoteSession.relay(context).post(.zOrder(ids))
        }
        callbacks.text_input_area = { context, valid, area in
            RemoteSession.relay(context).post(.textInputArea(valid ? area : nil))
        }
        callbacks.cursor = { context, cursor in
            guard let cursor, let shape = RemoteCursor(cursor.pointee) else { return }
            RemoteSession.relay(context).post(.cursor(shape))
        }
        callbacks.window_icon = { context, id, big, width, height, rgba, length in
            guard let rgba else { return }
            RemoteSession.relay(context).post(.windowIcon(
                id: id, big: big, width: Int(width), height: Int(height), rgba: Data(bytes: rgba, count: length)
            ))
        }
        callbacks.notify_icon = { context, icon in
            guard let icon = icon?.pointee else { return }
            let rgba = icon.rgba.map { Data(bytes: $0, count: icon.rgba_len) } ?? Data()
            RemoteSession.relay(context).post(.tray(.icon(TrayIcon(
                id: .init(window: icon.window_id, icon: icon.id), version: icon.version,
                tooltip: icon.tooltip.map(String.init(cString:)) ?? "",
                width: Int(icon.width), height: Int(icon.height), rgba: rgba, isHidden: icon.hidden
            ))), bytes: rgba.count)
        }
        callbacks.notify_icon_deleted = { context, window, icon in
            RemoteSession.relay(context).post(.tray(.removed(.init(window: window, icon: icon))))
        }
        callbacks.balloon = { context, balloon in
            guard let balloon = balloon?.pointee else { return }
            RemoteSession.relay(context).post(.tray(.balloon(TrayBalloon(
                id: .init(window: balloon.window_id, icon: balloon.icon_id),
                title: balloon.title.map(String.init(cString:)) ?? "", text: balloon.text.map(String.init(cString:)) ?? "",
                isSilent: balloon.flags & 0x10 != 0, // NIIF_NOSOUND
                timeout: TimeInterval(balloon.timeout) / 1000
            ))))
        }
        callbacks.clipboard_ready = { context in
            let relay = RemoteSession.relay(context)
            DispatchQueue.main.async { relay.pollClipboard?() }
        }
        callbacks.application_id = { context, id, application in
            RemoteSession.relay(context).post(.applicationID(window: id, id: application.map(String.init(cString:)) ?? ""))
        }
        callbacks.launch_result = { context, program, ok, detail in
            RemoteSession.relay(context).post(.launchResult(
                program: program.map(String.init(cString:)) ?? "", failure: ok ? nil : (detail.map(String.init(cString:)) ?? "")
            ))
        }
        callbacks.display_required = { context, required in
            RemoteSession.relay(context).post(.displayRequired(required))
        }
        callbacks.notification = { context, notification in
            guard let notification = notification?.pointee else { return }
            RemoteSession.relay(context).post(.notification(.posted(WindowsNotification(
                id: notification.id, appName: notification.app_name.map(String.init(cString:)) ?? "",
                appID: notification.app_id.map(String.init(cString:)) ?? "",
                title: notification.title.map(String.init(cString:)) ?? "",
                body: notification.body.map(String.init(cString:)) ?? ""
            ))))
        }
        callbacks.notification_removed = { context, id in
            RemoteSession.relay(context).post(.notification(.removed(id)))
        }
        callbacks.notifications_denied = { context in
            RemoteSession.relay(context).post(.notification(.denied))
        }

        callbacks.move_size = { context, id, kind, minWidth, minHeight, maxWidth, maxHeight, grabX, grabY in
            let request = MoveSizeRequest(
                kind: kind, minWidth: minWidth, minHeight: minHeight, maxWidth: maxWidth, maxHeight: maxHeight,
                grabX: grabX, grabY: grabY
            )
            guard request != nil || Int(kind) == KAFES_MOVE_SIZE_ENDED else { return }
            RemoteSession.relay(context).post(.moveSize(id: id, request))
        }
        callbacks.server_trusted = { context, kind, sha256 in
            guard let trust = ServerTrust(kind: kind, sha256: sha256.map { String(cString: $0) }) else { return }
            RemoteSession.relay(context).post(.serverTrusted(trust))
        }

        return callbacks
    }

    deinit {
        close()
    }

    private static func relay(_ context: UnsafeMutableRawPointer?) -> Relay {
        // The session owns the relay for as long as the core can call back.
        Unmanaged<Relay>.fromOpaque(context!).takeUnretainedValue()
    }

    /// Ends the session. No event is delivered afterwards.
    func close() {
        clipboardTimer?.invalidate()
        relay.handler = nil
        relay.pollClipboard = nil
        // Wake a producer waiting for AppKit before joining its thread.
        relay.budget.cancel()
        if let handle {
            self.handle = nil
            // `pollClipboard` frees a session that it still uses.
            if !isPollingClipboard {
                kafes_session_free(handle)
            }
        }
    }

    @discardableResult
    func launch(program: String, arguments: String = "") -> Bool {
        let appID = InstalledApp.id(ofProgram: program)
        func launch(_ program: UnsafePointer<CChar>, _ arguments: UnsafePointer<CChar>) -> Bool {
            var request = KafesLaunch(program: program, arguments: arguments, working_directory: nil, is_app_user_model_id: appID != nil)
            return kafes_session_launch(handle, &request)
        }
        return launch(appID ?? program, arguments)
    }

    func send(_ input: RemoteInput) {
        userInput.note(input)
        switch input {
        case let .mouseMove(x, y): kafes_mouse_move(handle, x, y)
        case let .mouseButton(x, y, button, pressed): kafes_mouse_button(handle, x, y, button.rawValue, pressed)
        case let .mouseWheel(vertical, units):
            FrameTrace.mark("Wheel to session")
            kafes_mouse_wheel(handle, vertical, units)
        case let .key(code, pressed): kafes_key(handle, code, pressed)
        case let .keyboardLayout(layout): kafes_keyboard_layout(handle, layout)
        case let .text(text): kafes_text(handle, text)
        case .releaseAll: kafes_release_all(handle)
        case let .activateWindow(id, active): kafes_window_activate(handle, id, active)
        case let .minimize(id): kafes_window_command(handle, id, UInt32(KAFES_COMMAND_MINIMIZE))
        case let .maximize(id): kafes_window_command(handle, id, UInt32(KAFES_COMMAND_MAXIMIZE))
        case let .restore(id): kafes_window_command(handle, id, UInt32(KAFES_COMMAND_RESTORE))
        case let .close(id): kafes_window_command(handle, id, UInt32(KAFES_COMMAND_CLOSE))
        case let .move(id, frame): kafes_window_move(handle, id, frame)
        }
    }

    func requestApplicationID(_ id: UInt32) {
        kafes_window_request_application_id(handle, id)
    }

    /// Sends a KAFES_NOTIFY_* message to the app that owns a tray icon.
    func notify(_ icon: TrayIcon.ID, _ message: Int) {
        kafes_notify_event(handle, icon.window, icon.icon, UInt32(message))
    }

    func resizeDesktop(_ geometry: DesktopGeometry) -> Bool {
        let size = geometry.pixelSize
        return kafes_resize_desktop(handle, size.width, size.height, geometry.scalePercent)
    }

    /// Tells Windows which part of the desktop a maximized window covers.
    func setWorkArea(_ area: KafesRect) {
        kafes_set_work_area(handle, area)
    }

    /// Lets an interrupted session reconnect at the right time.
    func networkChanged(online: Bool) {
        kafes_network_changed(handle, online)
    }
}

struct SessionError: LocalizedError {
    let message: String

    var errorDescription: String? {
        message
    }
}
