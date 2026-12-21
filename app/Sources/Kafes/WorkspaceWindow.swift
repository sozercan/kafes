import AppKit

enum FullScreenState {
    case windowed, entering, fullScreen, exiting
}

/// A native Space for the session. The RemoteApp windows remain independently
/// focusable, with their original input handling and screen coordinates.
final class WorkspaceWindow: NSWindow, NSWindowDelegate {
    private(set) var state = FullScreenState.entering
    var onActive: (() -> Void)?
    var onExit: (() -> Void)?

    init(frame: CGRect, name: String) {
        super.init(contentRect: frame, styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
        delegate = self
        title = name
        isReleasedWhenClosed = false
        isRestorable = false
        isExcludedFromWindowsMenu = true
        collectionBehavior = [.fullScreenPrimary, .fullScreenDisallowsTiling, .ignoresCycle]
        backgroundColor = NSColor(srgbRed: 0.09, green: 0.13, blue: 0.19, alpha: 1)
        NotificationCenter.default.addObserver(
            self, selector: #selector(activateWorkspace(_:)), name: NSApplication.didBecomeActiveNotification, object: NSApp
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(activateWorkspace(_:)), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
        )
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    func exitFullScreen() {
        state = .exiting
        toggleFullScreen(nil)
    }

    /// AppKit can order a window back on screen when its animation finishes.
    /// After disconnect, close it at the end of the transition and skip replay.
    func disconnect() {
        onActive = nil
        onExit = nil
        if state == .fullScreen { close() }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // AppKit finishes assigning the key window after this callback.
        DispatchQueue.main.async { [weak self] in self?.activateWorkspace(notification) }
    }

    @objc private func activateWorkspace(_ notification: Notification) {
        guard state == .fullScreen, isOnActiveSpace else { return }
        if notification.name == NSWorkspace.activeSpaceDidChangeNotification || NSApp.keyWindow == nil || isKeyWindow {
            onActive?()
        }
    }

    func windowDidEnterFullScreen(_ notification: Notification) { entered() }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { entered() }
    func windowWillExitFullScreen(_ notification: Notification) { state = .exiting }
    func windowDidExitFullScreen(_ notification: Notification) { exited() }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { exited() }

    private func entered() {
        state = .fullScreen
        guard let onActive else { return close() }
        // Start can be opened from another app. Kafes may only have
        // become active after the Space transition began.
        onActive()
    }

    private func exited() {
        state = .windowed
        onExit?()
        close()
    }
}
