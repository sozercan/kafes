import AppKit

enum WindowMode {
    case separate, single, transitioning
}

/// A standard Mac window containing the live views of the RemoteApp windows.
/// Its desktop uses the original display's coordinates, even on another screen.
final class WorkspaceWindow: NSWindow, NSWindowDelegate {
    let desktop = NSView()
    private let desktopBounds: CGRect
    private var separateAfterExit = false
    private(set) var transitioning = false
    var onSeparate: (() -> Void)?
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
        backgroundColor = NSColor(srgbRed: 0.09, green: 0.13, blue: 0.19, alpha: 1)
        desktop.autoresizesSubviews = false
        desktop.wantsLayer = true
        desktop.layer?.masksToBounds = true
        contentView?.addSubview(desktop)
        fitDesktop()
        center()
        delegate = self
    }

    private func fitDesktop() {
        guard let bounds = contentView?.bounds, !bounds.isEmpty else { return }
        let fit = min(bounds.width / desktopBounds.width, bounds.height / desktopBounds.height)
        let size = CGSize(width: desktopBounds.width * fit, height: desktopBounds.height * fit)
        desktop.frame = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                               width: size.width, height: size.height)
        desktop.bounds = desktopBounds
        (firstResponder as? RemoteContentView)?.inputAreaChanged()
    }

    func windowDidResize(_ notification: Notification) { fitDesktop() }
    func windowDidMove(_ notification: Notification) {
        (firstResponder as? RemoteContentView)?.inputAreaChanged()
    }

    func windowDidBecomeKey(_ notification: Notification) { onFocusChanged?(true) }
    func windowDidResignKey(_ notification: Notification) { onFocusChanged?(false) }

    /// Windows reports front to back. AppKit draws subviews back to front.
    /// Newly opened windows can arrive before the next stacking update.
    func restack(_ ids: [UInt32]) {
        guard desktop.subviews.count > 1 else { return }
        var rank: [UInt32: Int] = [:]
        for (index, id) in ids.enumerated() { rank[id] = index }
        let views = desktop.subviews.compactMap { $0 as? RemoteContentView }
        let ordered = views.sorted { lhs, rhs in
            guard let a = lhs.remoteWindow?.info, let b = rhs.remoteWindow?.info else { return false }
            if a.isTransient != b.isTransient { return b.isTransient }
            return (rank[a.id] ?? -1) > (rank[b.id] ?? -1)
        }
        if ordered != views { desktop.subviews = ordered }
    }

    func updateFocus(_ id: UInt32?) {
        let views = desktop.subviews.reversed().compactMap { $0 as? RemoteContentView }
        let focused = views.first { $0.remoteWindow?.info.id == id && $0.acceptsFirstResponder }
            ?? views.first { $0.acceptsFirstResponder }
        if firstResponder !== focused { makeFirstResponder(focused) }
    }

    /// Only an explicit request to split the apps should leave single-window mode.
    /// Using the green button to leave full screen keeps the apps together.
    func separate() {
        guard !transitioning else { return }
        if styleMask.contains(.fullScreen) {
            separateAfterExit = true
            toggleFullScreen(nil)
        } else {
            finishSeparating()
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        separate()
        return false
    }

    // AppKit also closes windows on quit. Only an explicit split should
    // reopen individual windows and their Dock processes.
    private func finishSeparating() {
        let split = onSeparate
        disconnect()
        split?()
    }

    /// During a transition, wait until AppKit finishes ordering the window.
    func disconnect() {
        onSeparate = nil
        onFocusChanged = nil
        if !transitioning { close() }
    }

    func windowWillEnterFullScreen(_ notification: Notification) { transitioning = true }
    func windowWillExitFullScreen(_ notification: Notification) { transitioning = true }
    func windowDidEnterFullScreen(_ notification: Notification) { transitioned() }
    func windowDidExitFullScreen(_ notification: Notification) { transitioned() }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { transitioned() }
    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        separateAfterExit = false
        transitioned()
    }

    private func transitioned() {
        transitioning = false
        if onSeparate == nil { close() }
        else if separateAfterExit { finishSeparating() }
    }
}
