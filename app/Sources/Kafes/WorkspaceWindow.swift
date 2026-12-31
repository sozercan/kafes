import AppKit

/// The Windows desktop and its progress view during connection changes.
final class WorkspaceWindow: NSWindow, NSWindowDelegate {
    let desktop = NSView()
    var desktopBounds: CGRect {
        didSet { fitDesktop() }
    }
    private var progress: NSView?
    private var resizeTimer: Timer?
    private enum ResizePhase { case idle, requested, waitingForPaint }
    private var resizePhase = ResizePhase.idle
    var awaitingResize: Bool { resizePhase != .idle }
    private var lastRequested: DesktopGeometry?
    private var onResize: ((DesktopGeometry) -> Bool)?
    private var closeAfterExit = false
    private var transitioning = false
    var onClose: (() -> Void)?
    var onFocusChanged: ((Bool) -> Void)?

    init(desktopBounds: CGRect, name: String) {
        self.desktopBounds = desktopBounds
        let available = NSScreen.main?.visibleFrame ?? desktopBounds
        let fit = min(available.width / desktopBounds.width, available.height / desktopBounds.height) * 0.85
        let frame = CGRect(x: 0, y: 0, width: desktopBounds.width * fit, height: desktopBounds.height * fit)
        super.init(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                   backing: .buffered, defer: false)
        title = name
        isReleasedWhenClosed = false
        isRestorable = false
        tabbingMode = .disallowed
        acceptsMouseMovedEvents = true
        collectionBehavior = [.fullScreenPrimary]
        contentMinSize = NSSize(width: 320, height: 200)
        backgroundColor = .black
        // See `RemoteWindow`.
        hasShadow = false
        desktop.autoresizesSubviews = false
        desktop.wantsLayer = true
        desktop.layer?.masksToBounds = true
        contentView?.addSubview(desktop)
        fitDesktop()
        center()
        delegate = self
    }

    func showProgress(_ message: String?) {
        progress?.removeFromSuperview()
        progress = message.flatMap { contentView?.addProgress($0) }
    }

    /// Use the content area, excluding the title bar, on the window's current display.
    var desktopGeometry: DesktopGeometry {
        var size = contentView?.bounds.size ?? desktopBounds.size
        // Keep the aspect ratio on displays exceeding the RDP size limit.
        let fit = min(1, 8192 / (max(size.width, size.height) * backingScaleFactor))
        size.width *= fit
        size.height *= fit
        return DesktopGeometry(screenFrame: CGRect(origin: .zero, size: size), scale: backingScaleFactor)
    }

    func startResizing(from geometry: DesktopGeometry, onResize: ((DesktopGeometry) -> Bool)?) {
        if lastRequested == nil { lastRequested = geometry }
        self.onResize = onResize
        scheduleResize() // The window may have changed while signing in.
    }

    func stopResizing(resizeFallback: Bool = false) {
        resizeTimer?.invalidate()
        resizeTimer = nil
        // A fallback reconnect already asks for the pending size. If Windows
        // limits it, retry only after the user changes the window again.
        if !resizeFallback { lastRequested = nil }
        resizePhase = .idle
        onResize = nil
    }

    func desktopReset() {
        // A server-limited layout can reset at the same resolution.
        if resizePhase == .requested { resizePhase = .waitingForPaint }
    }

    func desktopPainted() {
        guard resizePhase == .waitingForPaint else { return }
        resizePhase = .idle
        // Keep only one request in IronRDP. It can replay queued input after
        // reconnecting. Re-read the latest window size here or on reconnect.
        scheduleResize()
    }

    /// How long the window size has to stay put before the desktop follows it.
    static var resizeDelay: TimeInterval = 0.15

    private func scheduleResize() {
        resizeTimer?.invalidate()
        guard onResize != nil, !inLiveResize, !transitioning, !awaitingResize else { return }
        resizeTimer = Timer.scheduledTimer(withTimeInterval: Self.resizeDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.requestResize() }
        }
    }

    private func requestResize() {
        guard let onResize, !inLiveResize, !transitioning else { return }
        let next = desktopGeometry
        let size = next.pixelSize
        guard size.width >= 200, size.height >= 200 else { return }
        if let lastRequested, lastRequested.pixelSize == size, lastRequested.scalePercent == next.scalePercent { return }
        guard onResize(next) else { return }
        lastRequested = next
        resizePhase = .requested
    }

    // Fit the last complete frame while the window is being dragged.
    private func fitDesktop() {
        guard let bounds = contentView?.bounds, !bounds.isEmpty else { return }
        let fit = min(bounds.width / desktopBounds.width, bounds.height / desktopBounds.height)
        let size = CGSize(width: desktopBounds.width * fit, height: desktopBounds.height * fit)
        // RDP rounds widths down to an even number of pixels.
        if abs(bounds.width - size.width) * backingScaleFactor < 2,
           abs(bounds.height - size.height) * backingScaleFactor < 2 {
            desktop.frame = bounds
        } else {
            desktop.frame = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                                   width: size.width, height: size.height)
        }
        desktop.bounds = desktopBounds
        (firstResponder as? RemoteContentView)?.inputAreaChanged()
    }

    func windowDidResize(_ notification: Notification) {
        fitDesktop()
        scheduleResize()
    }

    func windowDidEndLiveResize(_ notification: Notification) { scheduleResize() }
    func windowDidChangeBackingProperties(_ notification: Notification) { scheduleResize() }

    func windowDidMove(_ notification: Notification) {
        (firstResponder as? RemoteContentView)?.inputAreaChanged()
    }

    func windowDidBecomeKey(_ notification: Notification) { onFocusChanged?(true) }
    func windowDidResignKey(_ notification: Notification) { onFocusChanged?(false) }

    /// Leaving native full screen alone keeps the workspace open.
    private func requestClose() {
        guard !transitioning else { return }
        if styleMask.contains(.fullScreen) {
            closeAfterExit = true
            toggleFullScreen(nil)
        } else {
            finishClosing()
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        requestClose()
        return false
    }

    // AppKit also closes windows on quit. Only run the action on an explicit close.
    private func finishClosing() {
        let action = onClose
        disconnect()
        action?()
    }

    /// During a transition, wait until AppKit finishes ordering the window.
    func disconnect() {
        stopResizing()
        onClose = nil
        onFocusChanged = nil
        if !transitioning { close() }
    }

    func windowWillEnterFullScreen(_ notification: Notification) { transitioning = true }
    func windowWillExitFullScreen(_ notification: Notification) { transitioning = true }
    func windowDidEnterFullScreen(_ notification: Notification) { transitioned() }
    func windowDidExitFullScreen(_ notification: Notification) { transitioned() }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { transitioned() }
    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        closeAfterExit = false
        transitioned()
    }

    private func transitioned() {
        transitioning = false
        if onClose == nil { close() }
        else if closeAfterExit { finishClosing() }
        else { scheduleResize() }
    }
}

extension NSView {
    @discardableResult
    func addProgress(_ message: String) -> NSView {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        let label = NSTextField(labelWithString: message)
        let row = NSStackView(views: [spinner, label])
        row.appearance = NSAppearance(named: .darkAqua)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.centerXAnchor.constraint(equalTo: centerXAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        return row
    }
}
