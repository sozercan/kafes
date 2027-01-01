import CKafes
import CoreVideo
import Foundation
import os
#if os(macOS)
import Carbon.HIToolbox
#endif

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

enum SessionEvent {
    enum Reconnect { case interruption, resize }

    case connected
    case reconnecting(String, Reconnect)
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
    #if os(macOS)
    case tray(TrayEvent)
    #else
    case touchAvailable(Bool)
    #endif
    case notification(WindowsNotificationEvent)

    init(state: UInt32, message: String) {
        switch Int(state) {
        case KAFES_STATE_CONNECTED: self = .connected
        case KAFES_STATE_RECONNECTING: self = .reconnecting(message, .interruption)
        case KAFES_STATE_RESIZE_FALLBACK: self = .reconnecting(message, .resize)
        case KAFES_STATE_ENDED: self = .ended(message)
        case KAFES_STATE_SIGNED_OUT: self = .signedOut
        case KAFES_STATE_CERTIFICATE_REFUSED: self = .certificateRefused(message)
        default: self = .failed(message)
        }
    }
}

/// Local windows and Dock apps consume exactly the same updates.
enum WindowEvent: Codable, Equatable {
    #if os(macOS)
    /// The connection is down, or up again. Its windows stay, but take no input meanwhile.
    case interrupted(Bool)
    /// A window's icon as straight-alpha RGBA rows; `big` is the Alt-Tab size.
    case windowIcon(id: UInt32, big: Bool, width: Int, height: Int, rgba: Data)
    #else
    case desktopCrop(id: UInt32, width: Int, height: Int, region: KafesRect, bgra: Data)
    #endif
    case desktopReset(width: UInt32, height: UInt32)
    case windowUpserted(RemoteWindowInfo)
    case windowDeleted(UInt32)
    case windowPixels(id: UInt32, contentWidth: Int, contentHeight: Int, region: KafesRect, bgra: Data)
    case windowScroll(id: UInt32, move: WindowScroll, rows: Data)
    #if os(macOS)
    /// Comes in place of the pixels of a large H.264 picture, for the GPU.
    case windowPicture(id: UInt32, contentWidth: Int, contentHeight: Int, PictureUpdate)
    #endif
    case activeWindow(UInt32?)
    case zOrder([UInt32])
    case cursor(RemoteCursor)
    case textInputArea(KafesRect?)
    /// The application that owns a window, in answer to `requestApplicationID`.
    case applicationID(window: UInt32, id: String)
    /// The user started moving or resizing a window, which the Mac now does; `nil` when
    /// the server ended it.
    case moveSize(id: UInt32, MoveSizeRequest?)

    /// The Dock socket carries these bytes outside the JSON header.
    var payload: Data {
        switch self {
        case let .windowPixels(_, _, _, _, bytes), let .windowScroll(_, _, bytes),
             let .cursor(.bitmap(_, _, _, _, bytes)):
            return bytes
        #if os(macOS)
        case let .windowIcon(_, _, _, _, bytes): return bytes
        #else
        case let .desktopCrop(_, _, _, _, bytes): return bytes
        #endif
        default: return Data()
        }
    }

    var deliveryBytes: Int {
        if case let .windowScroll(_, move, rows) = self { return max(rows.count, move.paintBytes) }
        #if os(macOS)
        // The memory that waits with it.
        if case let .windowPicture(_, _, _, update) = self { return update.layout.bytes }
        #endif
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

#if os(macOS)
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
#endif

struct SessionError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private func string(_ text: UnsafePointer<CChar>?) -> String {
    text.map(String.init(cString:)) ?? ""
}

/// Receives the core's callbacks on the session thread and hands them to the main thread.
private final class Relay {
    /// Read and written on the main thread only.
    var handler: (@MainActor (SessionEvent) -> Void)?
    var clipboardReady: (@MainActor () -> Void)?

    private let budget = DeliveryBudget()
    /// Whether the GPU paints H.264 pictures.
    var paintsPictures = false

    func cancel() {
        handler = nil
        clipboardReady = nil
        // Wake a producer waiting for the main thread before joining it.
        budget.cancel()
    }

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

    private static func from(_ context: UnsafeMutableRawPointer?) -> Relay {
        // The session keeps the relay alive until kafes_session_free returns.
        Unmanaged<Relay>.fromOpaque(context!).takeUnretainedValue()
    }

    var callbacks: KafesCallbacks {
        var callbacks = KafesCallbacks()
        callbacks.context = Unmanaged.passUnretained(self).toOpaque()
        callbacks.state = { context, state, message in
            Relay.from(context).post(SessionEvent(state: state, message: string(message)))
        }
        callbacks.window_upserted = { context, window in
            guard let window = window?.pointee else { return }
            Relay.from(context).post(.windowUpserted(RemoteWindowInfo(
                id: window.id, ownerID: window.owner_id, style: window.style, extendedStyle: window.extended_style,
                showState: window.show_state, title: string(window.title),
                frame: window.frame, visible: window.is_visible ? window.visible : nil
            )))
        }
        callbacks.window_deleted = { context, id in
            Relay.from(context).post(.windowDeleted(id))
        }
        callbacks.desktop_reset = { context, width, height in
            Relay.from(context).post(.desktopReset(width: width, height: height))
        }
        callbacks.window_pixels = { context, id, width, height, region, bgra, length in
            guard let bgra else { return }
            Relay.from(context).paint(id, width, height, region, Data(bytes: bgra, count: length))
        }
        #if os(iOS)
        callbacks.desktop_crop = { context, id, width, height, region, bgra, length in
            guard let bgra else { return }
            Relay.from(context).post(.desktopCrop(id: id, width: Int(width), height: Int(height), region: region,
                                                  bgra: Data(bytes: bgra, count: length)))
        }
        #endif
        callbacks.window_pixels_owned = { context, id, width, height, region, bgra, length in
            guard let bgra else { return }
            let pixels = Data(bytesNoCopy: bgra, count: length, deallocator: .custom { pointer, size in
                kafes_pixels_free(pointer.assumingMemoryBound(to: UInt8.self), size)
            })
            Relay.from(context).paint(id, width, height, region, pixels)
        }
        callbacks.frame = { context, open in
            let budget = Relay.from(context).budget
            if open { budget.beginGroup() } else { budget.endGroup() }
        }
        callbacks.window_scroll = { context, id, width, height, region, rows, count in
            guard let rows, count == Int(region.height) else { return }
            FrameTrace.mark("Scroll ready", windowID: id)
            let move = WindowScroll(contentWidth: Int(width), contentHeight: Int(height), region: region)
            Relay.from(context).post(.windowScroll(
                id: id, move: move, rows: Data(bytes: rows, count: count * MemoryLayout<UInt16>.size)
            ))
        }
        #if os(macOS)
        if paintsPictures {
            callbacks.window_picture = { context, picture in
                guard let picture = picture?.pointee, let image = picture.pixel_buffer,
                      let shown = WindowPicture(.decoded(Unmanaged<CVPixelBuffer>.fromOpaque(image).takeUnretainedValue()),
                                                mappedWidth: Int(picture.mapped_width), mappedHeight: Int(picture.mapped_height),
                                                isOpaque: picture.opaque) else { return }
                let regions = Array(UnsafeBufferPointer(start: picture.regions, count: picture.region_count))
                FrameTrace.mark("Picture ready", windowID: picture.window_id)
                Relay.from(context).post(.windowPicture(
                    id: picture.window_id, contentWidth: Int(picture.content_width), contentHeight: Int(picture.content_height),
                    PictureUpdate(shown, regions: regions)
                ))
            }
        }
        #endif
        callbacks.active_window = { context, id in
            Relay.from(context).post(.activeWindow(id == 0 ? nil : id))
        }
        callbacks.z_order = { context, ids, count in
            let ids = ids.map { Array(UnsafeBufferPointer(start: $0, count: count)) } ?? []
            Relay.from(context).post(.zOrder(ids))
        }
        callbacks.text_input_area = { context, valid, area in
            Relay.from(context).post(.textInputArea(valid ? area : nil))
        }
        callbacks.cursor = { context, cursor in
            guard let cursor, let shape = RemoteCursor(cursor.pointee) else { return }
            Relay.from(context).post(.cursor(shape))
        }
        #if os(macOS)
        callbacks.window_icon = { context, id, big, width, height, rgba, length in
            guard let rgba else { return }
            Relay.from(context).post(.windowIcon(
                id: id, big: big, width: Int(width), height: Int(height), rgba: Data(bytes: rgba, count: length)
            ))
        }
        callbacks.notify_icon = { context, icon in
            guard let icon = icon?.pointee else { return }
            let rgba = icon.rgba.map { Data(bytes: $0, count: icon.rgba_len) } ?? Data()
            Relay.from(context).post(.tray(.icon(TrayIcon(
                id: .init(window: icon.window_id, icon: icon.id), version: icon.version,
                tooltip: string(icon.tooltip),
                width: Int(icon.width), height: Int(icon.height), rgba: rgba, isHidden: icon.hidden
            ))), bytes: rgba.count)
        }
        callbacks.notify_icon_deleted = { context, window, icon in
            Relay.from(context).post(.tray(.removed(.init(window: window, icon: icon))))
        }
        callbacks.balloon = { context, balloon in
            guard let balloon = balloon?.pointee else { return }
            Relay.from(context).post(.tray(.balloon(TrayBalloon(
                id: .init(window: balloon.window_id, icon: balloon.icon_id),
                title: string(balloon.title), text: string(balloon.text),
                isSilent: balloon.flags & 0x10 != 0, // NIIF_NOSOUND
                timeout: TimeInterval(balloon.timeout) / 1000
            ))))
        }
        #else
        callbacks.touch_available = { context, available in
            Relay.from(context).post(.touchAvailable(available))
        }
        #endif
        callbacks.clipboard_ready = { context in
            let relay = Relay.from(context)
            DispatchQueue.main.async { relay.clipboardReady?() }
        }
        callbacks.application_id = { context, id, application in
            Relay.from(context).post(.applicationID(window: id, id: string(application)))
        }
        callbacks.launch_result = { context, program, ok, detail in
            Relay.from(context).post(.launchResult(
                program: string(program), failure: ok ? nil : string(detail)
            ))
        }
        callbacks.display_required = { context, required in
            Relay.from(context).post(.displayRequired(required))
        }
        callbacks.notification = { context, notification in
            guard let notification = notification?.pointee else { return }
            Relay.from(context).post(.notification(.posted(WindowsNotification(
                id: notification.id, appName: string(notification.app_name),
                appID: string(notification.app_id),
                title: string(notification.title),
                body: string(notification.body)
            ))))
        }
        callbacks.notification_removed = { context, id in
            Relay.from(context).post(.notification(.removed(id)))
        }
        callbacks.notifications_denied = { context in
            Relay.from(context).post(.notification(.denied))
        }

        callbacks.move_size = { context, id, kind, minWidth, minHeight, maxWidth, maxHeight, grabX, grabY in
            let request = MoveSizeRequest(
                kind: kind, minWidth: minWidth, minHeight: minHeight, maxWidth: maxWidth, maxHeight: maxHeight,
                grabX: grabX, grabY: grabY
            )
            guard request != nil || Int(kind) == KAFES_MOVE_SIZE_ENDED else { return }
            Relay.from(context).post(.moveSize(id: id, request))
        }
        callbacks.server_trusted = { context, kind, sha256 in
            guard let trust = ServerTrust(kind: kind, sha256: sha256.map { String(cString: $0) }) else { return }
            Relay.from(context).post(.serverTrusted(trust))
        }

        return callbacks
    }
}

/// One connection to a Windows host, used on the main thread only.
#if os(iOS)
@MainActor
#endif
final class RemoteSession {
    private let relay = Relay()
    private var handle: OpaquePointer?

    #if os(macOS)
    private(set) var userInput = UserInput()
    let keyboardSource = KeyboardLayout.currentSourceID
    private var clipboardTimer: Timer?
    private enum Poll { case idle, running, requestedAgain }
    private var poll = Poll.idle

    convenience init(settings: ConnectionSettings, geometry: DesktopGeometry, workArea: KafesRect,
                     authorization: EntraRequest? = nil, handler: @escaping @MainActor (SessionEvent) -> Void) throws {
        try self.init(settings: settings, trust: settings.serverTrust, authorization: authorization,
                      size: geometry.pixelSize, scalePercent: geometry.scalePercent, workArea: workArea, handler: handler)
    }
    #else
    var onClipboardReady: (@MainActor () -> Void)? {
        get { relay.clipboardReady }
        set { relay.clipboardReady = newValue }
    }

    convenience init(settings: ConnectionSettings, trust: ServerTrust, authorization: EntraRequest? = nil,
                     desktop: PixelSize, workArea: KafesRect, handler: @escaping @MainActor (SessionEvent) -> Void) throws {
        try self.init(settings: settings, trust: trust, authorization: authorization,
                      size: (UInt16(desktop.width), UInt16(desktop.height)), scalePercent: UInt32(settings.choices.scalePercent),
                      workArea: workArea, handler: handler)
    }
    #endif

    private init(settings: ConnectionSettings, trust: ServerTrust, authorization: EntraRequest?,
                 size: (width: UInt16, height: UInt16), scalePercent: UInt32, workArea: KafesRect,
                 handler: @escaping @MainActor (SessionEvent) -> Void) throws {
        guard settings.entraSetup == authorization?.setup else {
            throw SessionError(message: "Microsoft Entra sign-in is incomplete.")
        }
        defer { withExtendedLifetime(authorization) {} }
        relay.handler = handler
        #if os(macOS)
        relay.paintsPictures = settings.video && settings.gpuVideo && PictureRenderer.shared != nil
        #endif
        var callbacks = relay.callbacks
        var errorBuffer = [CChar](repeating: 0, count: 512)
        let errorCapacity = errorBuffer.count
        var config = KafesConfig()
        config.desktop_width = size.width
        config.desktop_height = size.height
        config.scale_percent = scalePercent
        config.work_area = workArea
        config.full_desktop = settings.mode == .desktop
        config.notifications = settings.notifications && settings.mode == .apps
        config.insecure = settings.insecure
        config.server_trust = trust.kind
        config.tailcat_pairing = settings.tunnel?.macNumber != nil
        config.entra = authorization?.handle
        #if os(macOS)
        let sharing = settings.allowedSharing()
        let folder = sharing.folder
        config.command_as_control = settings.commandAsControl
        config.keyboard_layout = KeyboardLayout.windowsID(for: keyboardSource)
        config.video = settings.video
        config.audio = settings.audio && !settings.insecure
        config.remove_echo = settings.removeEcho
        config.clipboard_mode = settings.insecure ? 0 : settings.clipboard.rawValue
        config.microphone = sharing.microphone
        config.camera = sharing.camera
        config.screen = sharing.screen
        config.printer = sharing.printer
        config.print_failed = { DispatchQueue.main.async { AppDelegate.reportPrintFailure() } }
        #else
        // KeyCode already turns Command into Ctrl, so the Windows key can be typed too.
        let choices = settings.choices
        let folder = choices.extras.folder
        config.video = true
        config.remove_echo = choices.removesEcho
        if !settings.insecure {
            config.audio = choices.audio
            config.clipboard_mode = choices.clipboard.rawValue
            config.microphone = choices.capture.microphone
            config.camera = choices.capture.camera
            config.screen = choices.extras.screen
            config.printer = choices.extras.printer
        }
        #endif

        // Swift keeps these strings alive for this call. Rust copies them before returning.
        func create(host: UnsafePointer<CChar>, username: UnsafePointer<CChar>, password: UnsafePointer<CChar>,
                    domain: UnsafePointer<CChar>, sha256: UnsafePointer<CChar>?, folder: UnsafePointer<CChar>?,
                    files: UnsafePointer<CChar>?, helper: UnsafePointer<CChar>?, input: UnsafePointer<CChar>?) -> OpaquePointer? {
            config.host = host
            config.username = username
            config.password = password
            config.domain = domain
            config.server_certificate_sha256 = sha256
            config.shared_folder = folder
            config.opened_files = files
            config.tailcat_helper = helper
            config.tailcat_input = input
            return kafes_session_new(&config, nil, &callbacks, &errorBuffer, errorCapacity)
        }
        handle = create(host: settings.host, username: settings.username, password: settings.password, domain: settings.domain,
                        sha256: trust.sha256, folder: folder?.path, files: settings.insecure ? nil : settings.openedFiles?.path,
                        helper: settings.tunnel?.helper.path, input: settings.tunnel?.input)
        guard handle != nil else {
            relay.cancel()
            throw SessionError(message: String(cString: errorBuffer))
        }
        #if os(macOS)
        if config.clipboard_mode != 0 {
            relay.clipboardReady = { [weak self] in self?.pollClipboard() }
            clipboardTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                self?.pollClipboard()
            }
        }
        #endif
    }

    #if os(macOS)
    deinit { close() }

    private func pollClipboard() {
        // Reading the pasteboard can run the main run loop, and with it another poll or close().
        guard let handle else { return }
        guard poll == .idle else {
            poll = .requestedAgain
            return
        }
        poll = .running
        defer { poll = .idle }
        kafes_poll_clipboard(handle)
        if self.handle == nil {
            kafes_session_free(handle)
        } else if poll == .requestedAgain {
            // The core does not ask again until it is polled.
            DispatchQueue.main.async { [weak self] in self?.pollClipboard() }
        }
    }

    func close() {
        clipboardTimer?.invalidate()
        relay.cancel()
        guard let handle else { return }
        self.handle = nil
        // A reentrant close leaves the handle for the current poll to free.
        if poll == .idle { kafes_session_free(handle) }
    }

    /// Sends a KAFES_NOTIFY_* message to the app that owns a tray icon.
    func notify(_ icon: TrayIcon.ID, _ message: Int) {
        kafes_notify_event(handle, icon.window, icon.icon, UInt32(message))
    }

    func resizeDesktop(_ geometry: DesktopGeometry) -> Bool {
        let size = geometry.pixelSize
        return kafes_resize_desktop(handle, size.width, size.height, geometry.scalePercent)
    }

    #else
    /// Ends the session. No event is delivered afterwards. Every session must be closed.
    /// `waits` until nothing of the session is left, so that the next one has the devices to itself.
    /// One that is not connected has none, and can be busy for seconds with the certificate of the PC.
    func close(waits: Bool) {
        relay.cancel()
        guard let handle else { return }
        self.handle = nil
        guard !waits else { return kafes_session_free(handle) }
        // Transfer the detached handle and retain its callback context until the core stops.
        let release = DispatchWorkItem { [relay] in
            withExtendedLifetime(relay) { kafes_session_free(handle) }
        }
        DispatchQueue.global(qos: .userInitiated).async(execute: release)
    }

    func resizeDesktop(_ size: PixelSize, scalePercent: Int) -> Bool {
        kafes_resize_desktop(handle, UInt16(size.width), UInt16(size.height), UInt32(scalePercent))
    }

    /// Stops the pictures while nobody can see them. Sound, the microphone and the camera go on.
    func setVisible(_ visible: Bool) {
        kafes_set_visible(handle, visible)
    }

    func touch(_ touches: [KafesTouch]) { kafes_touch(handle, touches, touches.count) }
    func forgetTouches() { kafes_touches_forget(handle) }

    func offerClipboard(text: Bool, image: Bool) {
        kafes_clipboard_offer(handle, text, image)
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

    func nextClipboardEvent() -> ClipboardEvent? {
        // From here on, the core asks again when there is more.
        kafes_poll_clipboard(handle)
        var body = Data()
        let kind = withUnsafeMutablePointer(to: &body) { body in
            kafes_clipboard_next(handle, body) { context, bytes, count in
                guard let context, let bytes else { return }
                context.assumingMemoryBound(to: Data.self).pointee = Data(bytes: bytes, count: count)
            }
        }
        switch Int(kind) {
        case KAFES_CLIPBOARD_TEXT_WANTED: return .textWanted
        case KAFES_CLIPBOARD_IMAGE_WANTED: return .imageWanted
        case KAFES_CLIPBOARD_TEXT_COPIED: return .text(body)
        case KAFES_CLIPBOARD_IMAGE_COPIED: return .image(body)
        default: return nil
        }
    }
    #endif

    @discardableResult
    func launch(_ target: WindowsLaunch) -> Bool {
        func start(_ program: UnsafePointer<CChar>, _ arguments: UnsafePointer<CChar>, appID: Bool) -> Bool {
            var request = KafesLaunch(program: program, arguments: arguments, working_directory: nil, is_app_user_model_id: appID)
            return kafes_session_launch(handle, &request)
        }
        switch target {
        case let .appID(id): return start(id, "", appID: true)
        case let .executable(path, arguments): return start(path, arguments, appID: false)
        }
    }

    func send(_ input: RemoteInput) {
        #if os(macOS)
        userInput.note(input)
        #endif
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

    /// Tells Windows which part of the desktop a maximized window covers.
    func setWorkArea(_ area: KafesRect) {
        kafes_set_work_area(handle, area)
    }

    /// Lets an interrupted session reconnect at the right time.
    func networkChanged(online: Bool) {
        kafes_network_changed(handle, online)
    }
}

#if os(macOS)
extension RemoteSession: RemoteControl {}
#else
extension RemoteSession: ClipboardSession {}
#endif
