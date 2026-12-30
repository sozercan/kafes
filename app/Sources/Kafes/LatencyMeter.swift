import Foundation

/// Times how long Windows takes to answer a small question: which app a window belongs to. This
/// works the same over Tailcat, and unlike a ping it includes Windows. Windows measures the network
/// too, but does not tell its clients the result.
struct LatencyMeter {
    /// As last measured.
    private(set) var milliseconds: Int?
    /// The window of the question that waits for its answer.
    private var window: UInt32?
    private var asked: TimeInterval = 0

    /// Whether to ask Windows now. False while the last question waits for its answer.
    mutating func ask(about window: UInt32, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard self.window == nil else { return false }
        self.window = window
        asked = now
        return true
    }

    mutating func handle(_ event: WindowEvent, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        switch event {
        case .applicationID(window, _):
            milliseconds = Int(((now - asked) * 1000).rounded())
            window = nil
        case .windowDeleted(window): window = nil
        case .interrupted: self = LatencyMeter()
        default: break
        }
    }
}
