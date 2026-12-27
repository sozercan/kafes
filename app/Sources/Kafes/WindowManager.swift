import AppKit
import Carbon.HIToolbox
import CKafes

/// Keeps one Mac window per remote window and keeps focus, order and size in step with the server.
@MainActor
final class WindowManager: NSObject, NSWindowDelegate {
    let control: RemoteControl
    private(set) var geometry: DesktopGeometry
    /// Shown in the Window menu for windows without a title.
    let appName: String
    private(set) var cursor = NSCursor.arrow
    enum TextInput { case scancodes, inputMethod, desktopLayout }
    private(set) var textInput = TextInput.scancodes
    private let initialKeyboardSource: String
    /// Whether Mac text editing shortcuts become their Windows equivalents.
    let textShortcuts: Bool
    /// Whether the connection is down. The windows keep their last picture meanwhile.
    private(set) var interrupted = false
    /// Windows that the server listed again before it reported the new connection.
    private var listed: Set<UInt32> = []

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

    private var desktop: (window: WorkspaceWindow, view: RemoteContentView)?
    var workspace: WorkspaceWindow? { desktop?.window }
    var onDesktopResize: ((DesktopGeometry) -> Bool)?
    /// Tests must not take over the screen.
    var animateFullScreen: (RemoteWindow) -> Void = { $0.animateFullScreen() }
    /// In a Dock app, tells Kafes where a window belongs after full screen, or that it is there.
    var onHomeChanged: ((UInt32, RemoteWindow.Home?) -> Void)?
    /// Called when the user drops Mac files on a window, or `nil` where Windows gets none.
    var onDrop: (([URL], UInt32) -> Void)?

    init(control: RemoteControl, geometry: DesktopGeometry, appName: String = "Kafes", textShortcuts: Bool = true,
         initialKeyboardSource: String = KeyboardLayout.currentSourceID) {
        self.control = control
        self.geometry = geometry
        self.appName = appName
        self.textShortcuts = textShortcuts
        self.initialKeyboardSource = initialKeyboardSource
        super.init()
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.applicationDidResignActive() } })
        observers.append(center.addObserver(
            forName: NSTextInputContext.keyboardSelectionDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.readInputSource() } })
        readInputSource()
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// The remote window that has the keyboard, if any.
    var keyWindow: RemoteWindow? {
        findKeyWindow() as? RemoteWindow
    }
    /// Tests cannot rely on being the active app.
    var findKeyWindow: () -> NSWindow? = { NSApp.keyWindow }

    var remoteWindows: [RemoteWindow] {
        Array(windows.values)
    }

    // MARK: Windows desktop

    /// Hand the Mac window to the next connection, keeping its size, display
    /// and full-screen Space. Remove views tied to the old session first.
    func takeWorkspace() -> WorkspaceWindow {
        let host = workspace ?? WorkspaceWindow(desktopBounds: geometry.screenRect(for: geometry.pixelBounds), name: appName)
        releaseKeys()
        host.stopResizing()
        host.onFocusChanged = nil
        desktop?.view.retireDesktop()
        desktop = nil
        return host
    }

    func showDesktop(in host: WorkspaceWindow, onClose: @escaping () -> Void) {
        desktop = (host, RemoteContentView(target: self))
        readInputSource()
        host.desktopBounds = geometry.screenRect(for: geometry.pixelBounds)
        host.onFocusChanged = { [weak self] focused in
            if focused { self?.readInputSource() } else { self?.releaseKeys() }
        }
        host.onClose = onClose
        host.showProgress("Waiting for Windows Desktop…")
        host.makeKeyAndOrderFront(nil)
    }

    func sessionReconnecting(_ reason: SessionEvent.Reconnect = .interruption) {
        releaseKeys()
        guard let (workspace, view) = desktop else { return }
        // A successful reconnect can precede the first paint. Keep input
        // detached until the new desktop is actually on screen.
        workspace.stopResizing(resizeFallback: reason == .resize)
        view.retireDesktop()
        desktop = (workspace, RemoteContentView(target: self))
        workspace.showProgress("Reconnecting to Windows Desktop…")
    }

    /// Keep drags and hit testing in the same coordinates as the session.
    func pointerLocation(for event: NSEvent?) -> CGPoint {
        guard let workspace else { return NSEvent.mouseLocation }
        let point = event?.locationInWindow ?? workspace.convertPoint(fromScreen: NSEvent.mouseLocation)
        return workspace.desktop.convert(point, from: nil)
    }

    // MARK: Interruptions and displays

    /// Input for a session that is not there would arrive much later, or not at all.
    func send(_ input: RemoteInput) {
        if interrupted {
            switch input {
            case .releaseAll, .close: break
            default: return
            }
        }
        control.send(input)
    }

    private func setInterrupted(_ interrupted: Bool) {
        // Each attempt to reconnect starts over.
        if interrupted { listed = [] }
        guard interrupted != self.interrupted else { return }
        if interrupted { releaseKeys() }
        self.interrupted = interrupted
        for window in windows.values {
            window.drag = nil
            // The server closes menus and tooltips when it loses the connection.
            if window.info.isTransient, interrupted { window.orderOut(nil) }
            // One in full screen fills it again: the display may be another one by then.
            if interrupted { window.movesWhenListed = window.fullScreen != nil }
            // A window waits until Windows lists it again: it may have closed.
            if interrupted || listed.contains(window.info.id) {
                setInterrupted(interrupted, window)
                if !interrupted { moveAsListed(window) }
            }
        }
    }

    private func setInterrupted(_ interrupted: Bool, _ window: RemoteWindow) {
        // A new connection starts with the first keyboard layout again. Keys come after it.
        if window.remoteView.isInterrupted, !interrupted, window === keyWindow { readInputSource() }
        window.remoteView.setInterrupted(interrupted)
    }

    /// The Mac's displays changed. The windows stay where macOS has them now, which is
    /// somewhere else on the new desktop.
    func follow(_ geometry: DesktopGeometry) {
        let old = self.geometry
        self.geometry = geometry
        guard workspace == nil else { return }
        let (dx, dy) = geometry.offset(from: old)
        for window in windows.values where !window.info.isTransient {
            // Also of a hidden one, which returns there. `home` needs `placed` to come first.
            window.placed = window.placed.map {
                ($0.screen, $0.frame.offset(dx: dx, dy: dy), $0.visible.offset(dx: dx, dy: dy))
            }
            if case let .restored(frame) = window.fullScreen?.placement {
                window.fullScreen?.placement = .restored(frame.offset(dx: dx, dy: dy))
            }
            if let after = window.afterFullScreen { window.afterFullScreen = after.offset(dx: dx, dy: dy) }
            guard let visible = window.info.visible else { continue }
            window.info.frame = window.info.frame.offset(dx: dx, dy: dy)
            window.info.visible = visible.offset(dx: dx, dy: dy)
            if window.fullScreen != nil {
                place(window, frame: window.info.frame, visible: visible)
                requestFrame(of: window)
                continue
            }
            if window.info.isMaximized {
                // Windows moves it to the new work area. Asking would restore it.
                window.drag = nil
                place(window, frame: window.info.frame, visible: visible.offset(dx: dx, dy: dy))
                continue
            }
            if dx != 0 || dy != 0 || window.placed?.screen != window.frame {
                // The server is still changing its desktop.
                requestFrame(of: window, timeout: 3)
            }
        }
    }

    // MARK: Session events

    func handle(_ event: WindowEvent) {
        switch event {
        case .desktopReset:
            workspace?.desktopReset()
        case let .interrupted(state):
            setInterrupted(state)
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
            (desktop?.view ?? keyWindow?.remoteView)?.inputAreaChanged()
        case let .cursor(cursor):
            cursorChanged(cursor)
        case let .moveSize(id, request):
            moveSize(id, request)
        case .applicationID, .windowIcon:
            break
        }
    }

    /// AppKit can change the key window while we rebuild the group. Only apply
    /// the server's focus and stacking once every replacement exists.
    func recover(activeID: UInt32?, _ restoreWindows: () -> Void) {
        recovering = true
        defer { recovering = false }
        restoreWindows()
        activeWindowChanged(activeID)
        zOrderChanged(stacking)
    }

    /// A window moving back from a Dock app can bring its bitmap and restore geometry.
    func windowUpserted(
        _ info: RemoteWindowInfo, surface: WindowSurface? = nil,
        lastPlacement: (frame: KafesRect, visible: KafesRect)? = nil
    ) {
        let window = windows[info.id] ?? RemoteWindow(info: info, target: self)
        window.info = info
        if windows[info.id] == nil {
            window.delegate = self
            windows[info.id] = window
        }
        if interrupted { listed.insert(info.id) }
        setInterrupted(interrupted, window)
        if window.title != info.title {
            window.title = info.title
            if !info.isTransient {
                NSApp.changeWindowsItem(window, title: info.title.isEmpty ? appName : info.title, filename: false)
            }
        }

        if let surface { window.remoteView.install(surface) }
        let fullScreen = updateFullScreen(window)
        if fullScreen, info.visible == nil { return }
        if let visible = info.visible {
            if window.isMiniaturized { window.deminiaturize(nil) }
            if !interrupted { moveAsListed(window) }
            // The server moved the window where the Mac asked.
            if case let .awaitingServer(frame?, _) = window.drag, frame == info.frame {
                window.drag = nil
                window.afterFullScreen = nil
            }
            // During a drag the Mac window leads and the server follows. So it does until a window
            // from full screen can be sent back to its place.
            let returnsLater = interrupted && window.fullScreen == nil && window.afterFullScreen != nil
            if window.drag == nil, !returnsLater { place(window, frame: info.frame, visible: visible) }
            if window.hasPixels, !window.isVisible { show(window) }
        } else if info.isMinimized {
            minimize(window, lastPlacement: lastPlacement)
        } else {
            window.orderOut(nil)
        }
    }

    /// Moves a window to where the Mac put it while Windows could not be told.
    private func moveAsListed(_ window: RemoteWindow) {
        guard window.info.visible != nil else { return }
        if window.fullScreen == nil, let after = window.afterFullScreen {
            // Unless it is on its way.
            if window.drag == nil { comeBack(window, after) }
            return
        }
        guard window.movesWhenListed else { return }
        window.movesWhenListed = false
        if window.fullScreen != nil || !window.info.isMaximized { requestFrame(of: window, timeout: 3) }
    }

    private func minimize(_ window: RemoteWindow, lastPlacement: (frame: KafesRect, visible: KafesRect)?) {
        guard !window.isMiniaturized else { return }
        if !window.isVisible {
            // AppKit needs an ordered window to create a restorable Dock tile.
            if let lastPlacement {
                place(window, frame: lastPlacement.frame, visible: lastPlacement.visible)
            } else if window.frame.isEmpty {
                // Without a prior placement, Windows may send an offscreen sentinel.
                let screen = geometry.screenFrame
                let visible = geometry.screenRect(for: window.info.frame).intersection(screen)
                let fallback = screen.insetBy(dx: screen.width / 4, dy: screen.height / 4)
                window.setFrame(visible.isEmpty ? fallback : visible, display: false)
            }
            window.orderFront(nil)
        }
        window.miniaturize(nil)
    }

    private func windowDeleted(_ id: UInt32) {
        guard let window = windows.removeValue(forKey: id) else { return }
        stacking.removeAll { $0 == id }
        if serverActive == id {
            serverActive = nil
        }
        window.delegate = nil
        window.close()
    }

    private func windowPixels(id: UInt32, contentWidth: Int, contentHeight: Int, region: KafesRect, bgra: Data) {
        if let (workspace, desktopView) = desktop {
            if desktopView.surface?.matches(contentWidth, contentHeight) != true {
                // Windows may choose a different resolution from the one requested.
                let scale = desktopView.superview == nil ? geometry.scale : workspace.backingScaleFactor
                let bounds = CGRect(x: 0, y: 0, width: CGFloat(contentWidth) / scale,
                                    height: CGFloat(contentHeight) / scale)
                geometry = DesktopGeometry(screenFrame: bounds, scale: scale)
                workspace.desktopBounds = bounds
                desktopView.frame = bounds
                desktopView.setContentFrame(desktopView.bounds)
            }
            desktopView.paint(contentWidth: contentWidth, contentHeight: contentHeight, region: region, bgra: bgra)
            guard desktopView.surface != nil else { return }
            if desktopView.superview == nil {
                workspace.showProgress(nil)
                workspace.desktop.addSubview(desktopView)
                workspace.makeFirstResponder(desktopView)
                workspace.startResizing(from: geometry, onResize: onDesktopResize)
            } else if workspace.awaitingResize {
                workspace.desktopPainted()
                if !workspace.awaitingResize { desktopView.resumeModifiers() }
            }
            return
        }
        guard let window = windows[id] else { return }
        let firstPaint = !window.hasPixels
        window.remoteView.paint(contentWidth: contentWidth, contentHeight: contentHeight, region: region, bgra: bgra)
        if firstPaint, window.hasPixels, window.info.visible != nil, !window.isMiniaturized { show(window) }
    }

    private func activeWindowChanged(_ id: UInt32?) {
        serverActive = id
        guard let id, let window = windows[id], window.isVisible, window.canBecomeKey else { return }
        if NSApp.isActive, !window.isKeyWindow {
            window.makeKeyAndOrderFront(nil)
        }
    }

    /// Restacks the Mac windows to match the server, which decides where a click lands.
    private func zOrderChanged(_ ids: [UInt32]) {
        let shown = ids.compactMap { windows[$0] }.filter { $0.isVisible && !$0.info.isTransient && $0.fullScreen == nil }
        // Ordering a window next to one in another Space would mix the two.
        for wanted in Dictionary(grouping: shown, by: { fullScreenOwner(of: $0)?.info.id }).values where wanted.count > 1 {
            let current = NSApp.orderedWindows.compactMap { $0 as? RemoteWindow }.filter { wanted.contains($0) }
            guard wanted != current else { continue }
            for (above, below) in zip(wanted, wanted.dropFirst()) {
                below.order(.below, relativeTo: above.windowNumber)
            }
        }
    }

    /// The window in full screen that has this one, such as a dialog, in its Space.
    func fullScreenOwner(of window: RemoteWindow) -> RemoteWindow? {
        var seen: Set<UInt32> = []
        var next: RemoteWindow? = window
        while let window = next, seen.insert(window.info.id).inserted {
            if window.fullScreen != nil { return window }
            next = windows[window.info.ownerID]
        }
        return nil
    }

    // MARK: Moves and resizes

    /// How long a released move waits for the server to end it before the window follows
    /// the server again anyway.
    static var moveSizeEndTimeout: TimeInterval = 2

    private func moveSize(_ id: UInt32, _ request: MoveSizeRequest?) {
        guard let window = windows[id], !interrupted, window.fullScreen == nil else { return }
        guard let request else { return moveSizeEnded(window) }
        // When the button came up before the server's message arrived, the release went
        // to the server, which then ends the move itself.
        guard NSEvent.pressedMouseButtons & 1 != 0, let press = window.press,
              let move = LocalMoveSize(request, startPointer: press.pointer, startFrame: press.frame,
                                       visible: press.visible, geometry: geometry) else { return }
        window.drag = .tracking(move)
        // Catch up with the pointer, which moved while the message was on its way.
        _ = dragFrame(in: window)
    }

    /// Place the window locally and return the frame Windows should receive on release.
    func dragFrame(in window: RemoteWindow) -> KafesRect? {
        guard case let .tracking(moveSize) = window.drag else { return nil }
        let frames = moveSize.frames(
            pointer: NSEvent.mouseLocation, frame: window.info.frame, visible: window.info.visible
        )
        // Off the desktop entirely, the window still follows the pointer.
        place(window, frame: frames.frame, visible: frames.visible ?? frames.frame)
        return frames.frame
    }

    /// Sends the new frame before the release, which ends the move on the server.
    func buttonReleasing(in window: RemoteWindow) {
        guard let frame = dragFrame(in: window) else { return }
        send(.move(id: window.info.id, frame: frame))
        awaitServer(window, timeout: Self.moveSizeEndTimeout)
    }

    private func awaitServer(_ window: RemoteWindow, frame: KafesRect? = nil, timeout: TimeInterval) {
        let work = DispatchWorkItem { [weak self, weak window] in
            if let window { self?.moveSizeEnded(window) }
        }
        window.drag = .awaitingServer(frame: frame, timeout: work)
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
    }

    /// How long a window has to stay in one place after macOS moved it. Tiling animates.
    static var settleDelay: TimeInterval = 0.15

    /// How long the server may take to put a window where macOS did.
    static var moveTimeout: TimeInterval = 1

    /// macOS tiling, a window manager or an assistive app moved a window.
    private func frameChanged(_ notification: Notification) {
        guard let window = notification.object as? RemoteWindow, let placed = window.placed, window.frame != placed.screen,
              window.info.visible != nil, window.isVisible, !window.isMiniaturized, !window.inLiveResize else { return }
        if case .tracking = window.drag { return }
        // While it animates. In full screen, only its display can change.
        if let fullScreen = window.fullScreen, fullScreen.phase != .active { return }
        let settled = DispatchWorkItem { [weak self, weak window] in
            guard let self, let window, !window.inLiveResize else { return }
            self.requestFrame(of: window)
        }
        window.drag = .settling(settled)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelay, execute: settled)
    }

    /// Asks the server to put a window where the Mac shows it.
    private func requestFrame(of window: RemoteWindow, timeout: TimeInterval? = nil) {
        window.drag = nil
        guard window.info.visible != nil, let placed = window.placed else { return }
        guard !window.remoteView.isInterrupted else {
            window.movesWhenListed = !interrupted || window.fullScreen != nil
            return
        }
        if window.fullScreen != nil { return fillScreen(window) }
        // Windows would keep the old size of a maximized window for later.
        if window.info.isMaximized { send(.restore(window.info.id)) }
        let frame = LocalMoveSize.frame(
            placed.frame, visible: placed.visible, movedFrom: placed.screen, to: window.frame, geometry: geometry
        )
        send(.move(id: window.info.id, frame: frame))
        awaitServer(window, frame: frame, timeout: timeout ?? Self.moveTimeout)
    }

    func windowDidMove(_ notification: Notification) { frameChanged(notification) }
    func windowDidResize(_ notification: Notification) { frameChanged(notification) }

    /// Windows maximizes to the main display. On another one, fill it from here instead.
    func zoom(_ window: RemoteWindow) {
        guard window.fullScreen == nil else { return }
        let main = NSScreen.screens.first
        guard let screen = window.screen, let main, screen.frame != main.frame,
              geometry.screenFrame.contains(screen.frame) else {
            send(window.info.isMaximized ? .restore(window.info.id) : .maximize(window.info.id))
            return
        }
        let full = screen.visibleFrame
        // Windows may round the size.
        let filled = window.frame.insetBy(dx: -2, dy: -2).contains(full) && full.insetBy(dx: -2, dy: -2).contains(window.frame)
        if let previous = window.unzoomedFrame, filled {
            window.unzoomedFrame = nil
            window.setFrame(previous, display: true)
        } else {
            window.unzoomedFrame = window.frame
            window.setFrame(full, display: true)
        }
    }

    // MARK: Full screen

    /// Windows has to have the display as part of its desktop, and be able to resize the window.
    func canToggleFullScreen(_ window: RemoteWindow) -> Bool {
        if let fullScreen = window.fullScreen { return fullScreen.phase == .active }
        // A window on the move has yet to get the place it returns to.
        guard let screen = window.screen, window.info.visible != nil, window.placed != nil, window.drag == nil else {
            return false
        }
        return !window.remoteView.isInterrupted && window.info.canResize && window.info.ownerID == 0
            && geometry.screenFrame.contains(screen.frame)
    }

    func toggleFullScreen(_ window: RemoteWindow) {
        guard canToggleFullScreen(window) else { return }
        if window.fullScreen != nil { return leaveFullScreen(window) }
        beginFullScreen(window)
        animate(window)
    }

    private func beginFullScreen(_ window: RemoteWindow) {
        let info = window.info
        window.fullScreen = .init(placement: info.isMaximized ? .maximized(info.frame) : .normal,
                                  borders: borders(of: window))
    }

    /// Measured on the desktop the window is on, whose edges can cut it off.
    private func borders(of window: RemoteWindow) -> LocalMoveSize.Insets {
        let info = window.info
        return LocalMoveSize.insets(of: info.frame, visible: info.visible ?? info.frame, desktop: geometry.pixelBounds)
    }

    /// How long macOS may take to begin. It does so at once, or not at all without telling.
    static var fullScreenTimeout: TimeInterval = 3

    private func animate(_ window: RemoteWindow) {
        animateFullScreen(window)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.fullScreenTimeout) { [weak self, weak window] in
            guard let self, let window else { return }
            switch (window.fullScreen?.phase, window.styleMask.contains(.fullScreen)) {
            case (.entering, false), (.exitAfterEntry, false): self.windowDidFailToEnterFullScreen(window)
            case (.leaving, true): self.windowDidFailToExitFullScreen(window)
            default: break
            }
        }
    }

    private func leaveFullScreen(_ window: RemoteWindow) {
        // AppKit ignores a request during the animation.
        switch window.fullScreen?.phase {
        case .entering: window.fullScreen?.phase = .exitAfterEntry
        case .active:
            window.fullScreen?.phase = .leaving
            animate(window)
        case .exitAfterEntry, .leaving, nil: break
        }
    }

    /// Asks Windows for the size of the display.
    private func fillScreen(_ window: RemoteWindow) {
        guard let fullScreen = window.fullScreen, fullScreen.phase == .active else { return }
        // macOS can move the Space to a display Windows does not have.
        guard geometry.screenFrame.insetBy(dx: -1, dy: -1).contains(window.frame) else { return leaveFullScreen(window) }
        // Moving a maximized window would leave it maximized. `updateFullScreen` continues.
        if case .maximized = fullScreen.placement { return send(.restore(window.info.id)) }
        send(.move(id: window.info.id, frame: LocalMoveSize.frame(
            filling: window.frame, borders: fullScreen.borders, geometry: geometry
        )))
    }

    /// Windows described a window in full screen. Returns whether it is still shown as such.
    private func updateFullScreen(_ window: RemoteWindow) -> Bool {
        guard let fullScreen = window.fullScreen else { return false }
        let info = window.info
        guard info.visible != nil else {
            // Hidden or minimized. `windowDidExitFullScreen` goes on from there.
            leaveFullScreen(window)
            return true
        }
        if case let .maximized(frame) = fullScreen.placement {
            if info.isMaximized {
                window.fullScreen?.placement = .maximized(info.frame)
            } else if info.frame != frame {
                windowRestored(window)
            } else {
                // Its new place can come separately, unless it is the same one.
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.moveTimeout) { [weak self, weak window] in
                    guard let self, let window, case .maximized = window.fullScreen?.placement,
                          window.info.visible != nil, !window.info.isMaximized else { return }
                    self.windowRestored(window)
                }
            }
        } else if info.isMaximized {
            leaveFullScreen(window)
        }
        return true
    }

    /// Also during the animation, when it was on its way before. `fillScreen` waits for the end.
    private func windowRestored(_ window: RemoteWindow) {
        window.fullScreen?.placement = .restored(window.info.frame)
        window.fullScreen?.borders = borders(of: window)
        fillScreen(window)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        guard let window = notification.object as? RemoteWindow, windows[window.info.id] === window else { return }
        // Without a request from here, such as by an assistive app.
        if window.fullScreen == nil {
            beginFullScreen(window)
        }
        let mustLeave = window.fullScreen?.phase == .exitAfterEntry
        window.fullScreen?.phase = .active
        if mustLeave { return leaveFullScreen(window) }
        if let visible = window.info.visible { place(window, frame: window.info.frame, visible: visible) }
        requestFrame(of: window)
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        guard let window = window as? RemoteWindow, windows[window.info.id] === window else { return }
        window.fullScreen = nil
        windowUpserted(window.info)
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        (window as? RemoteWindow)?.fullScreen?.phase = .active
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard let window = notification.object as? RemoteWindow, windows[window.info.id] === window,
              let after = window.returnFromFullScreen else { return }
        window.afterFullScreen = after
        window.fullScreen = nil
        window.drag = nil
        // Until Windows has resized it, its picture still has the size of the display.
        if let placed = window.placed { fitPicture(of: window, frame: placed.frame, visible: placed.visible) }
        guard !window.remoteView.isInterrupted else { return }
        // Shows it as Windows has it, or hides it until Windows shows it again.
        if window.info.visible == nil || window.info.isMaximized { return windowUpserted(window.info) }
        moveAsListed(window)
    }

    func homeChanged(_ window: RemoteWindow) {
        onHomeChanged?(window.info.id, window.home)
    }

    /// Takes over a window that was in full screen in another process.
    func returnHome(_ id: UInt32, _ home: RemoteWindow.Home) {
        guard let window = windows[id] else { return }
        let (dx, dy) = geometry.offset(from: home.geometry)
        let visible = home.visible.offset(dx: dx, dy: dy)
        window.placed = nil
        window.setFrame(geometry.screenRect(for: visible), display: true)
        let frame = home.frame.offset(dx: dx, dy: dy)
        window.placed = (window.frame, frame, visible)
        fitPicture(of: window, frame: frame, visible: visible)
        window.afterFullScreen = home.after.offset(dx: dx, dy: dy)
        if !window.remoteView.isInterrupted { moveAsListed(window) }
    }

    /// `afterFullScreen` stays until Windows has moved the window or had the time to: if the
    /// connection ends before, this starts over with the next one.
    private func comeBack(_ window: RemoteWindow, _ after: RemoteWindow.AfterFullScreen) {
        window.movesWhenListed = false
        let id = window.info.id
        guard geometry.screenFrame.intersects(window.frame) else {
            // Its display is gone, so it stays where Windows has it.
            window.afterFullScreen = nil
            if let visible = window.info.visible { place(window, frame: window.info.frame, visible: visible) }
            if after != .normal, !window.info.isMaximized { send(.maximize(id)) }
            return
        }
        guard case let .maximized(restored) = after else { return requestFrame(of: window) }
        // Already where it ends up, so it stays while Windows restores and maximizes it.
        let isThere = window.info.isMaximized
        if isThere, let visible = window.info.visible { place(window, frame: window.info.frame, visible: visible) }
        if let restored {
            // Windows would keep the size of the display as the one to restore.
            if isThere { send(.restore(id)) }
            send(.move(id: id, frame: restored))
        }
        send(.maximize(id))
        awaitServer(window, frame: isThere ? nil : window.placed?.frame, timeout: Self.moveTimeout)
    }

    /// The window follows the server again: its frame now, or once the server moves it.
    private func moveSizeEnded(_ window: RemoteWindow) {
        guard window.drag != nil else { return }
        window.drag = nil
        window.afterFullScreen = nil
        if let visible = window.info.visible {
            place(window, frame: window.info.frame, visible: visible)
        }
    }

    /// Shows the `visible` part of a window whose whole frame is `frame`, in desktop pixels.
    private func place(_ window: RemoteWindow, frame: KafesRect, visible: KafesRect) {
        guard window.fullScreen == nil else {
            // The Mac window stays, and shows whatever Windows has at its place.
            let content = geometry.screenRect(for: frame)
            return window.remoteView.setContentFrame(CGRect(
                x: content.minX - window.frame.minX, y: window.frame.maxY - content.maxY,
                width: content.width, height: content.height
            ))
        }
        // While the user drags a Mac window edge, the Mac window leads and the server follows.
        if !window.inLiveResize {
            // Not a move by the Mac. AppKit may round the frame.
            window.placed = nil
            window.setFrame(geometry.screenRect(for: visible), display: true)
            window.placed = (window.frame, frame, visible)
        }
        fitPicture(of: window, frame: frame, visible: visible)
    }

    /// Lays out the picture of the whole window so that its `visible` part fills the Mac window.
    private func fitPicture(of window: RemoteWindow, frame: KafesRect, visible: KafesRect) {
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
        if let desktop {
            if desktop.window.isKeyWindow, desktop.view.frame.contains(pointer) { cursor.set() }
        } else if windows.values.contains(where: { $0.isVisible && $0.frame.contains(pointer) }) {
            cursor.set()
        }
    }

    func closeAll() {
        // Closing the key window can otherwise activate the next one in the group.
        serverActive = nil
        windows.values.forEach { $0.delegate = nil }
        for window in windows.values {
            window.close()
        }
        desktop?.view.retireDesktop()
        workspace?.disconnect()
        desktop = nil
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
        guard !recovering else { return }
        if serverActive != window.info.id || deactivated {
            deactivated = false
            serverActive = window.info.id
            send(.activateWindow(id: window.info.id, active: true))
        }
    }

    /// The program pastes the files where it has the focus, so its window has to be active.
    func drop(_ files: [URL], on window: RemoteWindow) {
        // macOS may leave the app the files are from in front.
        serverActive = window.info.id
        deactivated = false
        send(.activateWindow(id: window.info.id, active: true))
        AppDelegate.activateKafes()
        window.makeKeyAndOrderFront(nil)
        onDrop?(files, window.info.id)
    }

    func windowDidResignKey(_ notification: Notification) {
        releaseKeys()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        // Restored from the Dock: the server still has the window minimized.
        guard let window = notification.object as? RemoteWindow, window.info.visible == nil else { return }
        send(.restore(window.info.id))
        send(.activateWindow(id: window.info.id, active: true))
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        if let window = notification.object as? RemoteWindow { requestFrame(of: window) }
    }

    private func applicationDidResignActive() {
        releaseKeys()
        // Only for a window shown here: with Dock apps, another process may own it.
        if let serverActive, windows[serverActive] != nil {
            send(.activateWindow(id: serverActive, active: false))
            deactivated = true
        }
    }

    /// For the process of a Dock app. It can be in front with just the menu of a tray icon.
    func monitorMenuKeys() -> Any? {
        MenuKeys.monitor(while: { [weak self] in
            self?.windows.values.contains { $0.info.isTransient && $0.isVisible } == true
        }, send: { [weak self] in self?.send($0) })
    }

    private func releaseKeys() {
        send(.releaseAll)
        desktop?.view.keysWereReleased()
        windows.values.forEach { $0.remoteView.keysWereReleased() }
    }

    private func readInputSource() {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyInputSourceType)
        else {
            textInput = .scancodes
            return
        }
        let type = Unmanaged<CFString>.fromOpaque(property).takeUnretainedValue()
        updateInputSource(KeyboardLayout.currentSourceID, inputMethod: type != kTISTypeKeyboardLayout)
    }

    func updateInputSource(_ source: String, inputMethod: Bool) {
        // Desktop sessions negotiate a layout at connection time and have no
        // RAIL channel for subsequent changes. Let the Mac translate text then.
        let translate = workspace != nil && source != initialKeyboardSource
        textInput = inputMethod ? .inputMethod : (translate ? .desktopLayout : .scancodes)
        if workspace == nil, let window = keyWindow, windows[window.info.id] === window {
            send(.keyboardLayout(KeyboardLayout.windowsID(for: source)))
        }
    }

    /// The key that types `character` in Windows.
    func keyCode(for character: Character) -> UInt16? {
        // A desktop session keeps the layout it started with.
        KeyboardLayout.keyCode(for: character, source: workspace == nil ? nil : initialKeyboardSource)
    }

    /// An image from straight-alpha RGBA rows, `scale` pixels per point.
    nonisolated static func image(width: Int, height: Int, rgba: Data, scale: CGFloat) -> NSImage? {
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
