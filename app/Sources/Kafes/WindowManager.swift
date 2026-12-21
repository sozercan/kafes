import AppKit
import Carbon.HIToolbox
import CKafes

/// Keeps one Mac window per remote window and keeps focus, order and size in step with the server.
final class WindowManager: NSObject, RemoteInputTarget, NSWindowDelegate {
    let control: RemoteControl
    private(set) var geometry: DesktopGeometry
    /// Shown in the Window menu for windows without a title.
    let appName: String
    private(set) var cursor = NSCursor.arrow
    private(set) var usesInputMethod = false

    private var windows: [UInt32: RemoteWindow] = [:]
    /// The window the server last reported, or was last asked to make, active.
    private var serverActive: UInt32?
    private var stacking: [UInt32] = []
    private var recovering = false
    private var inputArea: KafesRect?
    var textInputFrame: CGRect? {
        guard let inputArea else { return nil }
        var frame = geometry.screenRect(for: inputArea)
        frame.size.width = max(frame.width, 1)
        frame.size.height = max(frame.height, 1)
        guard let workspace else { return frame }
        return workspace.convertToScreen(workspace.desktop.convert(frame, to: nil))
    }
    /// Whether the server was told that no window is active, when the app went to the background.
    private var deactivated = false
    private var observers: [NSObjectProtocol] = []
    private(set) var workspace: WorkspaceWindow?
    private var desktopView: RemoteContentView?
    var windowMode: WindowMode {
        if desktopView != nil { return .desktop }
        guard let workspace else { return .separate }
        return workspace.transitioning ? .transitioning : .single
    }
    var onGroupingChanged: ((Bool) -> Void)?
    /// A nil override restores the work area negotiated at sign-in.
    var onWorkAreaChanged: ((KafesRect?) -> Void)?

    init(control: RemoteControl, geometry: DesktopGeometry, appName: String = "Kafes") {
        self.control = control
        self.geometry = geometry
        self.appName = appName
        super.init()
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.applicationDidResignActive() })
        observers.append(center.addObserver(
            forName: NSTextInputContext.keyboardSelectionDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.readInputSource() })
        readInputSource()
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// The remote window that has the keyboard, if any.
    var keyWindow: RemoteWindow? {
        if let workspace, workspace.isKeyWindow {
            return (workspace.firstResponder as? RemoteContentView)?.remoteWindow
        }
        return NSApp.keyWindow as? RemoteWindow
    }

    var remoteWindows: [RemoteWindow] {
        Array(windows.values)
    }

    // MARK: Single window

    private var desktopArea: KafesRect {
        let size = geometry.pixelSize
        return KafesRect(x: 0, y: 0, width: UInt32(size.width), height: UInt32(size.height))
    }

    /// Hand the Mac window to the next connection, keeping its size, display
    /// and full-screen Space. Remove views tied to the old session first.
    func takeWorkspace() -> WorkspaceWindow {
        let host = workspace ?? WorkspaceWindow(desktopBounds: geometry.screenRect(for: desktopArea), name: appName)
        releaseKeys()
        host.onFocusChanged = nil
        desktopView?.retireDesktop()
        host.desktop.subviews = []
        workspace = nil
        desktopView = nil
        return host
    }

    private func attach(_ host: WorkspaceWindow) {
        workspace = host
        host.desktopBounds = geometry.screenRect(for: desktopArea)
        host.onFocusChanged = { [weak self] focused in
            if focused { self?.workspaceFocused() } else { self?.releaseKeys() }
        }
    }

    func showDesktop(in host: WorkspaceWindow, onClose: @escaping () -> Void) {
        attach(host)
        host.onClose = onClose
        desktopView = RemoteContentView(target: self)
        host.showProgress("Waiting for Windows Desktop…")
        host.makeKeyAndOrderFront(nil)
    }

    func sessionReconnecting() {
        releaseKeys()
        guard let desktopView, let workspace else { return }
        // A successful reconnect can precede the first paint. Keep input
        // detached until the new desktop is actually on screen.
        desktopView.retireDesktop()
        self.desktopView = RemoteContentView(target: self)
        workspace.showProgress("Reconnecting to Windows Desktop…")
    }

    func toggleWindowMode() {
        if let workspace { return workspace.requestClose() }
        group(in: WorkspaceWindow(desktopBounds: geometry.screenRect(for: desktopArea), name: appName))
    }

    func group(in host: WorkspaceWindow) {
        let active = keyWindow?.info.id ?? serverActive
        attach(host)
        host.title = appName
        host.onClose = { [weak self] in self?.ungroup() }
        host.showProgress(nil)
        recover(activeID: active) {
            for window in windows.values { windowUpserted(window.info) }
        }
        onGroupingChanged?(true)
        updateWorkArea()
        host.makeKeyAndOrderFront(nil)
    }

    func updateWorkArea() {
        // The whole negotiated desktop fits inside the Mac window. Resizing
        // changes only the local scale, never the session or its resolution.
        onWorkAreaChanged?(workspace == nil ? nil : desktopArea)
    }

    private func ungroup() {
        releaseKeys()
        workspace?.desktop.subviews = []
        workspace = nil
        onGroupingChanged?(false)
        recover(activeID: serverActive) {
            for window in windows.values {
                window.contentView = window.remoteView
                window.initialFirstResponder = window.remoteView
                window.isExcludedFromWindowsMenu = false
                if !window.info.isTransient { updateWindowTitle(window) }
                windowUpserted(window.info)
            }
        }
        updateWorkArea()
    }

    /// Keep drags and hit testing in the same coordinates as the session.
    func pointerLocation(for event: NSEvent?) -> CGPoint {
        guard let workspace else { return NSEvent.mouseLocation }
        let point = event?.locationInWindow ?? workspace.convertPoint(fromScreen: NSEvent.mouseLocation)
        return workspace.desktop.convert(point, from: nil)
    }

    private func workspaceFocused() {
        readInputSource()
        if let window = keyWindow { activate(window) }
    }

    func focus(_ window: RemoteWindow) {
        guard let workspace, !window.info.isTransient else { return }
        if window.info.showState == RemoteWindowInfo.showMinimized {
            control.restoreWindow(window.info.id)
        } else if window.remoteView.window === workspace {
            workspace.makeFirstResponder(window.remoteView)
        }
        activate(window)
    }

    private func present(_ window: RemoteWindow, in workspace: WorkspaceWindow) {
        let view = window.remoteView
        if window.contentView != nil {
            window.isExcludedFromWindowsMenu = true
            // orderOut leaves a minimized window's Dock tile behind. Close
            // that native shell before moving its view into the workspace.
            if window.isMiniaturized { window.close() } else { window.orderOut(nil) }
            window.contentView = nil
            view.autoresizingMask = []
        }
        guard window.hasPixels, let visible = window.info.visible else {
            view.removeFromSuperview()
            if !recovering { workspace.updateFocus(serverActive) }
            return
        }
        if window.moveSize == nil { place(window, frame: window.info.frame, visible: visible) }
        if view.superview == nil {
            workspace.desktop.addSubview(view)
            view.layer?.masksToBounds = true
            if !recovering { zOrderChanged(stacking) }
        }
    }

    // MARK: Session events

    /// Applies an event that concerns windows; other events are left to the caller.
    func handle(_ event: SessionEvent) {
        switch event {
        case let .windowUpserted(info):
            windowUpserted(info)
        case let .windowDeleted(id):
            windowDeleted(id)
        case let .windowPixels(id, contentWidth, contentHeight, region, bgra):
            windowPixels(id: id, contentWidth: contentWidth, contentHeight: contentHeight, region: region, bgra: bgra)
        case let .windowScroll(id, move, rows):
            windows[id]?.remoteView.scroll(move, rows: rows)
        case let .activeWindow(id):
            activeWindowChanged(id)
        case let .zOrder(ids):
            stacking = ids
            zOrderChanged(ids)
        case let .textInputArea(area):
            inputArea = area
            (desktopView ?? keyWindow?.remoteView)?.inputAreaChanged()
        case let .cursor(cursor):
            cursorChanged(cursor)
        case let .moveSize(id, request):
            moveSize(id, request)
        case .connected, .reconnecting, .ended, .signedOut, .failed, .serverTrusted, .certificateRefused,
             .launchResult, .applicationID, .windowIcon:
            break
        }
    }

    /// AppKit can change the key window while we rebuild the group. Only apply
    /// the server's focus and stacking once every replacement exists.
    func recover(activeID: UInt32?, _ restoreWindows: () -> Void) {
        let wasRecovering = recovering
        recovering = true
        defer { recovering = wasRecovering }
        restoreWindows()
        guard !wasRecovering else { return }
        activeWindowChanged(activeID)
        zOrderChanged(stacking)
    }

    private func updateWindowTitle(_ window: RemoteWindow) {
        NSApp.changeWindowsItem(window, title: window.title.isEmpty ? appName : window.title, filename: false)
    }

    /// A window moving back from a Dock app can bring its bitmap and restore geometry.
    func windowUpserted(
        _ info: RemoteWindowInfo, surface: WindowSurface? = nil,
        lastPlacement: (frame: KafesRect, visible: KafesRect)? = nil
    ) {
        let window: RemoteWindow
        if let existing = windows[info.id] {
            window = existing
            window.info = info
        } else {
            window = RemoteWindow(info: info, target: self)
            window.delegate = self
            windows[info.id] = window
        }
        if window.title != info.title {
            window.title = info.title
            if workspace == nil, !info.isTransient {
                updateWindowTitle(window)
            }
        }

        if let surface {
            window.remoteView.install(surface)
            window.hasPixels = true
        }
        if let workspace {
            present(window, in: workspace)
            return
        }
        guard let visible = info.visible else {
            guard info.showState == RemoteWindowInfo.showMinimized, !info.isTransient else {
                window.orderOut(nil)
                return
            }
            guard !window.isMiniaturized else { return }
            if !window.isVisible {
                // AppKit needs an ordered window to create a restorable Dock tile.
                if let lastPlacement {
                    place(window, frame: lastPlacement.frame, visible: lastPlacement.visible)
                } else if window.frame.isEmpty {
                    // No prior placement. Windows may send an offscreen sentinel.
                    let frame = geometry.screenRect(for: info.frame)
                    let visible = frame.intersection(geometry.screenFrame)
                    window.setFrame(visible.isEmpty ? geometry.screenFrame.insetBy(
                        dx: geometry.screenFrame.width / 4, dy: geometry.screenFrame.height / 4
                    ) : visible, display: false)
                }
                window.orderFront(nil)
            }
            window.miniaturize(nil)
            return
        }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        // While the user drags the window or an edge, the Mac window leads and the server follows.
        if window.moveSize == nil {
            place(window, frame: info.frame, visible: visible)
        }
        if window.hasPixels, !window.isVisible { show(window) }
    }

    private func windowDeleted(_ id: UInt32) {
        guard let window = windows.removeValue(forKey: id) else { return }
        stacking.removeAll { $0 == id }
        if serverActive == id {
            serverActive = nil
        }
        if let workspace {
            window.remoteView.removeFromSuperview()
            workspace.updateFocus(serverActive)
        }
        window.delegate = nil
        window.close()
    }

    private func windowPixels(id: UInt32, contentWidth: Int, contentHeight: Int, region: KafesRect, bgra: Data) {
        if let desktopView, let workspace {
            if desktopView.surface?.width != contentWidth || desktopView.surface?.height != contentHeight {
                // Windows may choose a different resolution from the one requested.
                let bounds = CGRect(x: 0, y: 0, width: CGFloat(contentWidth) / geometry.scale,
                                    height: CGFloat(contentHeight) / geometry.scale)
                geometry = DesktopGeometry(screenFrame: bounds, scale: geometry.scale)
                workspace.desktopBounds = bounds
                desktopView.frame = bounds
                desktopView.setContentFrame(desktopView.bounds)
            }
            desktopView.paint(contentWidth: contentWidth, contentHeight: contentHeight, region: region, bgra: bgra)
            if desktopView.superview == nil, desktopView.surface != nil {
                workspace.showProgress(nil)
                workspace.desktop.addSubview(desktopView)
                workspace.makeFirstResponder(desktopView)
            }
            return
        }
        guard let window = windows[id] else { return }
        window.remoteView.paint(contentWidth: contentWidth, contentHeight: contentHeight, region: region, bgra: bgra)
        if !window.hasPixels {
            window.hasPixels = true
            if let workspace {
                present(window, in: workspace)
            } else if window.info.visible != nil, !window.isMiniaturized {
                show(window)
            }
        }
    }

    private func activeWindowChanged(_ id: UInt32?) {
        serverActive = id
        if let workspace {
            workspace.updateFocus(id)
            return
        }
        guard let id, let window = windows[id], window.isVisible, window.canBecomeKey else { return }
        if NSApp.isActive, !window.isKeyWindow {
            window.makeKeyAndOrderFront(nil)
        }
    }

    /// Restacks the Mac windows to match the server, which decides where a click lands.
    private func zOrderChanged(_ ids: [UInt32]) {
        if let workspace {
            workspace.restack(ids)
            workspace.updateFocus(serverActive)
            return
        }
        let wanted = ids.compactMap { windows[$0] }.filter { $0.isVisible && !$0.info.isTransient }
        let current = NSApp.orderedWindows.compactMap { $0 as? RemoteWindow }.filter { wanted.contains($0) }
        guard wanted.count > 1, wanted != current else { return }
        for (above, below) in zip(wanted, wanted.dropFirst()) {
            below.order(.below, relativeTo: above.windowNumber)
        }
    }

    // MARK: Moves and resizes

    /// How long a released move waits for the server to end it before the window follows
    /// the server again anyway.
    static let moveSizeEndTimeout: TimeInterval = 2

    private func moveSize(_ id: UInt32, _ request: MoveSizeRequest?) {
        guard let window = windows[id] else { return }
        guard let request else {
            moveSizeEnded(window)
            return
        }
        // When the button came up before the server's message arrived, the release went
        // to the server, which then ends the move itself.
        guard NSEvent.pressedMouseButtons & 1 != 0, let press = window.press,
              let moveSize = LocalMoveSize(
                  request,
                  startPointer: press.pointer,
                  startFrame: press.frame,
                  visible: press.visible,
                  geometry: geometry
              )
        else {
            return
        }
        window.moveSize = moveSize
        window.moveSizeCount += 1
        // Catch up with the pointer, which moved while the message was on its way.
        _ = pointerDragged(in: window)
    }

    func pointerDragged(in window: RemoteWindow) -> Bool {
        guard let moveSize = window.moveSize, !moveSize.released else { return false }
        _ = drag(window, moveSize)
        return true
    }

    private func drag(_ window: RemoteWindow, _ moveSize: LocalMoveSize) -> KafesRect {
        let frames = moveSize.frames(
            pointer: pointerLocation(for: nil), frame: window.info.frame, visible: window.info.visible,
            keepTitleBarVisible: workspace != nil
        )
        place(window, frame: frames.frame, visible: frames.visible ?? frames.frame)
        return frames.frame
    }

    /// Sends the new frame before the release, which ends the move on the server.
    func buttonReleasing(in window: RemoteWindow) {
        guard var moveSize = window.moveSize, !moveSize.released else { return }
        control.moveWindow(window.info.id, frame: drag(window, moveSize))
        moveSize.released = true
        window.moveSize = moveSize
        let count = window.moveSizeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.moveSizeEndTimeout) { [weak self, weak window] in
            guard let self, let window, window.moveSizeCount == count else { return }
            moveSizeEnded(window)
        }
    }

    /// The window follows the server again: its frame now, or once the server moves it.
    private func moveSizeEnded(_ window: RemoteWindow) {
        guard window.moveSize != nil else { return }
        window.moveSize = nil
        if let visible = window.info.visible {
            place(window, frame: window.info.frame, visible: visible)
        }
    }

    /// Shows the `visible` part of a window whose whole frame is `frame`, in desktop pixels.
    private func place(_ window: RemoteWindow, frame: KafesRect, visible: KafesRect) {
        // While the user drags a Mac window edge, the Mac window leads and the server follows.
        if workspace != nil {
            window.remoteView.frame = geometry.screenRect(for: visible)
        } else if !window.inLiveResize {
            window.setFrame(geometry.screenRect(for: visible), display: true)
        }
        window.remoteView.setContentFrame(CGRect(
            x: (CGFloat(frame.x) - CGFloat(visible.x)) / geometry.scale,
            y: (CGFloat(frame.y) - CGFloat(visible.y)) / geometry.scale,
            width: CGFloat(frame.width) / geometry.scale,
            height: CGFloat(frame.height) / geometry.scale
        ))
    }

    private func cursorChanged(_ remote: RemoteCursor) {
        switch remote {
        case .standard:
            cursor = .arrow
        case .hidden:
            cursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)
        case let .bitmap(width, height, hotspotX, hotspotY, rgba):
            guard let image = Self.image(width: width, height: height, rgba: rgba, scale: geometry.scale) else {
                return
            }
            cursor = NSCursor(
                image: image,
                hotSpot: NSPoint(x: CGFloat(hotspotX) / geometry.scale, y: CGFloat(hotspotY) / geometry.scale)
            )
        }
        guard NSApp.isActive else { return }
        let pointer = pointerLocation(for: nil)
        if let workspace {
            if workspace.isKeyWindow, workspace.desktop.subviews.contains(where: { $0.frame.contains(pointer) }) {
                cursor.set()
            }
        } else if windows.values.contains(where: { $0.isVisible && $0.frame.contains(pointer) }) {
            cursor.set()
        }
    }

    func closeAll() {
        // Closing the key window can otherwise activate the next one in the group.
        serverActive = nil
        windows.values.forEach { $0.delegate = nil }
        for window in windows.values {
            if workspace != nil { window.remoteView.removeFromSuperview() }
            window.close()
        }
        desktopView?.retireDesktop()
        workspace?.disconnect()
        workspace = nil
        desktopView = nil
        windows.removeAll()
        stacking = []
        inputArea = nil
    }

    // MARK: Mac to server

    private func show(_ window: RemoteWindow) {
        if recovering {
            window.orderFront(nil)
            return
        }
        if window.canBecomeKey, NSApp.isActive, serverActive == window.info.id || keyWindow == nil {
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFront(nil)
        }
        if !stacking.isEmpty { zOrderChanged(stacking) }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? RemoteWindow else { return }
        readInputSource()
        activate(window)
    }

    private func activate(_ window: RemoteWindow) {
        guard !recovering else { return }
        if serverActive != window.info.id || deactivated {
            deactivated = false
            serverActive = window.info.id
            control.activateWindow(window.info.id, active: true)
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        releaseKeys()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        guard let window = notification.object as? RemoteWindow else { return }
        guard workspace == nil, window.info.visible == nil else { return }
        control.restoreWindow(window.info.id)
        control.activateWindow(window.info.id, active: true)
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard let window = notification.object as? RemoteWindow, let visible = window.info.visible else { return }
        // The user sized the visible part; the server sizes the whole window, whose
        // invisible borders extend past it by the same amounts as before.
        let frame = window.info.frame
        let target = geometry.desktopRect(for: window.frame)
        let left = visible.x - frame.x
        let top = visible.y - frame.y
        let extraWidth = Int64(frame.width) - Int64(visible.width)
        let extraHeight = Int64(frame.height) - Int64(visible.height)
        control.moveWindow(window.info.id, frame: KafesRect(
            x: target.x - left,
            y: target.y - top,
            width: UInt32(max(Int64(target.width) + extraWidth, 1)),
            height: UInt32(max(Int64(target.height) + extraHeight, 1))
        ))
    }

    private func applicationDidResignActive() {
        releaseKeys()
        // Only for a window shown here: with Dock apps, another process may own it.
        if let serverActive, windows[serverActive] != nil {
            control.activateWindow(serverActive, active: false)
            deactivated = true
        }
    }

    private func releaseKeys() {
        control.releaseAll()
        desktopView?.keysWereReleased()
        windows.values.forEach { $0.remoteView.keysWereReleased() }
    }

    private func readInputSource() {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyInputSourceType)
        else {
            usesInputMethod = false
            return
        }
        let type = Unmanaged<CFString>.fromOpaque(property).takeUnretainedValue()
        usesInputMethod = type != kTISTypeKeyboardLayout
        if let window = keyWindow, windows[window.info.id] === window {
            control.keyboardLayout(KeyboardLayout.currentWindowsID)
        }
    }

    /// An image from straight-alpha RGBA rows, `scale` pixels per point.
    static func image(width: Int, height: Int, rgba: Data, scale: CGFloat) -> NSImage? {
        guard width > 0, height > 0, rgba.count >= width * height * 4,
              let provider = CGDataProvider(data: rgba as CFData),
              let image = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: width * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              )
        else {
            return nil
        }
        return NSImage(cgImage: image, size: NSSize(width: CGFloat(width) / scale, height: CGFloat(height) / scale))
    }
}
