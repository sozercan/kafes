import AppKit
import Network

/// Reports when the Mac goes online or offline, moves to another network or wakes up.
final class NetworkMonitor {
    private let monitor = NWPathMonitor()
    private var wake: NSObjectProtocol?

    var isOnline: Bool { monitor.currentPath.status != .unsatisfied }

    /// `onChange` runs on the main thread.
    init(onChange: @escaping (_ online: Bool) -> Void) {
        monitor.pathUpdateHandler = { onChange($0.status != .unsatisfied) }
        monitor.start(queue: .main)
        // The network can look the same after a sleep that the connection did not survive.
        wake = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in if let self { onChange(self.isOnline) } }
    }

    deinit {
        monitor.cancel()
        if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
    }
}
