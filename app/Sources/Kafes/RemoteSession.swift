import AVFoundation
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
    var video = true
    var sharing = DeviceSharing()
    var tunnel: Tailcat.Tunnel?
    /// Public enrollment data only. Sign-in credentials never become connection preferences.
    var entraSetup: String? { tunnel?.entraSetup }
    var entraProfiles: EntraProfiles?
    var rememberEntra = false

    var accountKey: String {
        Keychain.account(host: host, username: username, domain: domain).lowercased()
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

struct RemoteWindowInfo: Codable {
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

    /// Menus, tooltips and dropdowns: shown above everything and never focused.
    var isTransient: Bool {
        let popup: UInt32 = 0x8000_0000
        let caption: UInt32 = 0x00C0_0000
        let toolWindow: UInt32 = 0x0000_0080
        let noActivate: UInt32 = 0x0800_0000
        let hasCaption = style & caption == caption
        if extendedStyle & noActivate != 0 {
            return true
        }
        if extendedStyle & toolWindow != 0, !hasCaption {
            return true
        }
        return style & popup != 0 && !hasCaption && ownerID != 0
    }
}

enum RemoteCursor {
    case standard
    case hidden
    case bitmap(width: Int, height: Int, hotspotX: Int, hotspotY: Int, rgba: Data)
}

enum SessionEvent {
    case connected
    case reconnecting(String, resizeFallback: Bool)
    case ended(String)
    /// Windows signed the session out, as it does about 20 seconds after the last program
    /// closes. Nothing is left running in it.
    case signedOut(String)
    case failed(String)
    /// The connection trusted the PC as this says; remember it for the next connection.
    case serverTrusted(ServerTrust)
    /// The PC presented a certificate the connection does not trust, with this SHA-256
    /// fingerprint, so the session ended before the password was sent.
    case certificateRefused(String)
    case desktopReset
    case windowUpserted(RemoteWindowInfo)
    case windowDeleted(UInt32)
    case windowPixels(id: UInt32, contentWidth: Int, contentHeight: Int, region: KafesRect, bgra: Data)
    case windowScroll(id: UInt32, move: WindowScroll, rows: Data)
    case activeWindow(UInt32?)
    case zOrder([UInt32])
    case cursor(RemoteCursor)
    case textInputArea(KafesRect?)
    case launchResult(program: String, ok: Bool, detail: String)
    /// The application that owns a window, in answer to `requestApplicationID`.
    case applicationID(window: UInt32, id: String)
    /// A window's icon as straight-alpha RGBA rows; `big` is the Alt-Tab size.
    case windowIcon(id: UInt32, big: Bool, width: Int, height: Int, rgba: Data)
    /// The user started moving or resizing a window, which the Mac now does; `nil` when
    /// the server ended it.
    case moveSize(id: UInt32, MoveSizeRequest?)
}

/// What the window code asks of the Windows side. The session does it directly; a Dock
/// app forwards it to the Kafes process that holds the session.
protocol RemoteControl: AnyObject {
    func mouseMove(x: UInt16, y: UInt16)
    func mouseButton(x: UInt16, y: UInt16, button: UInt8, pressed: Bool)
    func mouseWheel(vertical: Bool, units: Int16)
    func key(macKeyCode: UInt16, pressed: Bool)
    func keyboardLayout(_ layout: UInt32)
    func text(_ text: String)
    func releaseAll()
    func activateWindow(_ id: UInt32, active: Bool)
    func minimizeWindow(_ id: UInt32)
    func restoreWindow(_ id: UInt32)
    func closeWindow(_ id: UInt32)
    /// `frame` is the whole window, as in `RemoteWindowInfo.frame`.
    func moveWindow(_ id: UInt32, frame: KafesRect)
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
    /// Receives the core's callbacks on the session thread and hands them to the main thread.
    private final class Relay {
        /// Read and written on the main thread only.
        var handler: ((SessionEvent) -> Void)?

        let budget = DeliveryBudget()

        func post(_ event: SessionEvent) {
            let bytes: Int
            switch event {
            case let .windowPixels(id, _, _, _, data):
                FrameTrace.mark("Pixels ready", windowID: id)
                bytes = data.count
            case let .windowScroll(id, move, _):
                FrameTrace.mark("Scroll ready", windowID: id)
                bytes = move.paintBytes
            case let .windowIcon(_, _, _, _, data), let .cursor(.bitmap(_, _, _, _, data)):
                bytes = data.count
            default:
                bytes = 0
            }
            guard budget.reserve(bytes) else { return }
            DispatchQueue.main.async {
                defer { self.budget.release(bytes) }
                self.handler?(event)
            }
        }
    }

    private var handle: OpaquePointer?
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
        var callbacks = KafesCallbacks()
        callbacks.context = Unmanaged.passUnretained(relay).toOpaque()
        callbacks.state = { context, state, message in
            let message = message.map { String(cString: $0) } ?? ""
            let event: SessionEvent
            switch Int(state) {
            case KAFES_STATE_CONNECTED: event = .connected
            case KAFES_STATE_RECONNECTING: event = .reconnecting(message, resizeFallback: false)
            case KAFES_STATE_RESIZE_FALLBACK: event = .reconnecting(message, resizeFallback: true)
            case KAFES_STATE_ENDED: event = .ended(message)
            case KAFES_STATE_SIGNED_OUT: event = .signedOut(message)
            case KAFES_STATE_CERTIFICATE_REFUSED: event = .certificateRefused(message)
            default: event = .failed(message)
            }
            RemoteSession.relay(context).post(event)
        }
        callbacks.window_upserted = { context, window in
            guard let window = window?.pointee else { return }
            RemoteSession.relay(context).post(.windowUpserted(RemoteWindowInfo(
                id: window.id,
                ownerID: window.owner_id,
                style: window.style,
                extendedStyle: window.extended_style,
                showState: window.show_state,
                title: window.title.map { String(cString: $0) } ?? "",
                frame: window.frame,
                visible: window.is_visible ? window.visible : nil
            )))
        }
        callbacks.window_deleted = { context, id in
            RemoteSession.relay(context).post(.windowDeleted(id))
        }
        callbacks.desktop_reset = { context in
            RemoteSession.relay(context).post(.desktopReset)
        }
        callbacks.window_pixels = { context, id, contentWidth, contentHeight, region, bgra, length in
            guard let bgra else { return }
            RemoteSession.relay(context).post(.windowPixels(
                id: id,
                contentWidth: Int(contentWidth),
                contentHeight: Int(contentHeight),
                region: region,
                bgra: Data(bytes: bgra, count: length)
            ))
        }
        callbacks.window_pixels_owned = { context, id, contentWidth, contentHeight, region, bgra, length in
            guard let bgra else { return }
            let pixels = Data(bytesNoCopy: bgra, count: length, deallocator: .custom { pointer, size in
                kafes_pixels_free(pointer.assumingMemoryBound(to: UInt8.self), size)
            })
            RemoteSession.relay(context).post(.windowPixels(
                id: id, contentWidth: Int(contentWidth), contentHeight: Int(contentHeight),
                region: region, bgra: pixels
            ))
        }
        callbacks.window_scroll = { context, id, width, height, region, rows, count in
            guard let rows, count == Int(region.height) else { return }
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
            guard let cursor = cursor?.pointee else { return }
            let event: RemoteCursor
            switch Int(cursor.kind) {
            case KAFES_CURSOR_HIDDEN:
                event = .hidden
            case KAFES_CURSOR_BITMAP:
                guard let rgba = cursor.rgba else { return }
                event = .bitmap(
                    width: Int(cursor.width),
                    height: Int(cursor.height),
                    hotspotX: Int(cursor.hotspot_x),
                    hotspotY: Int(cursor.hotspot_y),
                    rgba: Data(bytes: rgba, count: cursor.rgba_len)
                )
            default:
                event = .standard
            }
            RemoteSession.relay(context).post(.cursor(event))
        }
        callbacks.window_icon = { context, id, big, width, height, rgba, length in
            guard let rgba else { return }
            RemoteSession.relay(context).post(.windowIcon(
                id: id,
                big: big,
                width: Int(width),
                height: Int(height),
                rgba: Data(bytes: rgba, count: length)
            ))
        }
        callbacks.application_id = { context, id, application in
            RemoteSession.relay(context).post(.applicationID(
                window: id,
                id: application.map { String(cString: $0) } ?? ""
            ))
        }
        callbacks.launch_result = { context, program, ok, detail in
            RemoteSession.relay(context).post(.launchResult(
                program: program.map { String(cString: $0) } ?? "",
                ok: ok,
                detail: detail.map { String(cString: $0) } ?? ""
            ))
        }

        callbacks.move_size = { context, id, kind, minWidth, minHeight, maxWidth, maxHeight, grabX, grabY in
            let request = Int(kind) == KAFES_MOVE_SIZE_ENDED ? nil : MoveSizeRequest(
                kind: kind, minWidth: minWidth, minHeight: minHeight, maxWidth: maxWidth, maxHeight: maxHeight,
                grabX: grabX, grabY: grabY
            )
            RemoteSession.relay(context).post(.moveSize(id: id, request))
        }
        callbacks.server_trusted = { context, kind, sha256 in
            guard let trust = ServerTrust(kind: kind, sha256: sha256.map { String(cString: $0) }) else { return }
            RemoteSession.relay(context).post(.serverTrusted(trust))
        }

        var errorBuffer = [CChar](repeating: 0, count: 512)
        let errorCapacity = errorBuffer.count
        let size = geometry.pixelSize
        let sharing = settings.allowedSharing()
        let layout = KeyboardLayout.windowsID(for: keyboardSource)
        let created: OpaquePointer? = settings.host.withCString { host in
            settings.username.withCString { username in
                settings.password.withCString { password in
                    settings.domain.withCString { domain in
                        (settings.serverTrust.sha256 ?? "").withCString { sha256 in
                            var config = KafesConfig(
                                host: host,
                                username: username,
                                password: password,
                                domain: settings.domain.isEmpty ? nil : domain,
                                desktop_width: size.width,
                                desktop_height: size.height,
                                scale_percent: geometry.scalePercent,
                                work_area: workArea,
                                full_desktop: settings.fullDesktop,
                                command_as_control: settings.commandAsControl,
                                clipboard_mode: settings.insecure ? 0 : settings.clipboard.rawValue,
                                audio: settings.audio && !settings.insecure,
                                video: settings.video,
                                microphone: sharing.microphone,
                                camera: sharing.camera,
                                shared_folder: nil,
                                printer: sharing.printer,
                                print_failed: {
                                    DispatchQueue.main.async { AppDelegate.reportPrintFailure() }
                                },
                                keyboard_layout: layout,
                                insecure: settings.insecure,
                                server_trust: settings.serverTrust.kind,
                                server_certificate_sha256: sha256,
                                tailcat_helper: nil,
                                tailcat_input: nil,
                                entra: authorization?.handle
                            )
                            return (sharing.folder?.path ?? "").withCString { folder in
                                config.shared_folder = folder
                                if let tunnel = settings.tunnel {
                                    return tunnel.helper.path.withCString { helper in
                                        tunnel.input.withCString { input in
                                            config.tailcat_helper = helper
                                            config.tailcat_input = input
                                            return kafes_session_new(&config, nil, &callbacks, &errorBuffer, errorCapacity)
                                        }
                                    }
                                }
                                return kafes_session_new(&config, nil, &callbacks, &errorBuffer, errorCapacity)
                            }
                        }
                    }
                }
            }
        }
        guard let created else {
            relay.handler = nil
            throw SessionError(message: String(cString: errorBuffer))
        }
        handle = created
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
        relay.handler = nil
        // Wake a producer waiting for AppKit before joining its thread.
        relay.budget.cancel()
        if let handle {
            self.handle = nil
            kafes_session_free(handle)
        }
    }

    @discardableResult
    func launch(program: String, arguments: String = "") -> Bool {
        program.withCString { program in
            arguments.withCString { arguments in
                var launch = KafesLaunch(
                    program: program,
                    arguments: arguments,
                    working_directory: nil,
                    is_app_user_model_id: false
                )
                return kafes_session_launch(handle, &launch)
            }
        }
    }

    func mouseMove(x: UInt16, y: UInt16) {
        kafes_mouse_move(handle, x, y)
    }

    func mouseButton(x: UInt16, y: UInt16, button: UInt8, pressed: Bool) {
        kafes_mouse_button(handle, x, y, button, pressed)
    }

    func mouseWheel(vertical: Bool, units: Int16) {
        FrameTrace.mark("Wheel to session")
        kafes_mouse_wheel(handle, vertical, units)
    }

    func key(macKeyCode: UInt16, pressed: Bool) {
        kafes_key(handle, macKeyCode, pressed)
    }

    func keyboardLayout(_ layout: UInt32) {
        kafes_keyboard_layout(handle, layout)
    }

    func text(_ text: String) {
        kafes_text(handle, text)
    }

    func releaseAll() {
        kafes_release_all(handle)
    }

    func activateWindow(_ id: UInt32, active: Bool) {
        kafes_window_activate(handle, id, active)
    }

    func minimizeWindow(_ id: UInt32) {
        kafes_window_command(handle, id, UInt32(KAFES_COMMAND_MINIMIZE))
    }

    func restoreWindow(_ id: UInt32) {
        kafes_window_command(handle, id, UInt32(KAFES_COMMAND_RESTORE))
    }

    func closeWindow(_ id: UInt32) {
        kafes_window_command(handle, id, UInt32(KAFES_COMMAND_CLOSE))
    }

    /// Asks the server to move and resize a window; `frame` is the whole window.
    func moveWindow(_ id: UInt32, frame: KafesRect) {
        kafes_window_move(handle, id, frame)
    }

    func requestApplicationID(_ id: UInt32) {
        kafes_window_request_application_id(handle, id)
    }

    func resizeDesktop(_ geometry: DesktopGeometry) -> Bool {
        let size = geometry.pixelSize
        return kafes_resize_desktop(handle, size.width, size.height, geometry.scalePercent)
    }

    func pollClipboard() {
        kafes_poll_clipboard(handle)
    }
}

struct SessionError: LocalizedError {
    let message: String

    var errorDescription: String? {
        message
    }
}
