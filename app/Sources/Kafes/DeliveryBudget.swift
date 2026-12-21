import Foundation

/// Limits the work a background producer can queue on the main thread. A
/// single large update is allowed through on its own. Never wait on AppKit.
final class DeliveryBudget {
    private let condition = NSCondition()
    private let limit: Int
    private var used = 0
    private var stopped = false

    init(limit: Int = 64 << 20) {
        self.limit = limit
    }

    @discardableResult
    func deliver(_ bytes: Int, _ body: @escaping () -> Void) -> Bool {
        guard reserve(bytes) else { return false }
        DispatchQueue.main.async { [self] in
            defer { release(bytes) }
            body()
        }
        return true
    }

    // Also charge small events, so a stream of control messages has a bound.
    func reserve(_ bytes: Int) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        let cost = max(bytes, 16 << 10)
        while !stopped, used > 0, used + cost > limit {
            condition.wait()
        }
        guard !stopped else { return false }
        used += cost
        return true
    }

    func release(_ bytes: Int) {
        condition.lock()
        used -= max(bytes, 16 << 10)
        condition.signal()
        condition.unlock()
    }

    func cancel() {
        condition.lock()
        stopped = true
        condition.broadcast()
        condition.unlock()
    }
}
