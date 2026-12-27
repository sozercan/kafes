import AppKit
import Network

/// Reports when the Mac goes online or offline, moves to another network or wakes up.
final class NetworkMonitor {
    private let monitor = NWPathMonitor()
    private var wake: NSObjectProtocol?

    var isOnline: Bool { monitor.currentPath.status != .unsatisfied }

    /// `onChange` runs on the main thread.
    init(onChange: @escaping @MainActor @Sendable (_ online: Bool) -> Void) {
        monitor.pathUpdateHandler = { path in MainActor.assumeIsolated { onChange(path.status != .unsatisfied) } }
        monitor.start(queue: .main)
        // The network can look the same after a sleep that the connection did not survive.
        wake = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [monitor] _ in MainActor.assumeIsolated { onChange(monitor.currentPath.status != .unsatisfied) } }
    }

    deinit {
        monitor.cancel()
        if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
    }
}
