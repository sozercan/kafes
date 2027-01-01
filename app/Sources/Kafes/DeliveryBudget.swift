import Foundation

/// Limits the work a background producer can queue on the main thread. A
/// single large update is allowed through on its own. Never wait on AppKit.
final class DeliveryBudget {
    private let condition = NSCondition()
    private let limit: Int
    private var used = 0
    private var stopped = false
    /// What waits for the end of its group. Only for the thread that delivers.
    private var group: [@MainActor () -> Void]?
    private var groupBytes = 0

    init(limit: Int = 64 << 20) {
        self.limit = max(0, limit)
    }

    @discardableResult
    func deliver(_ bytes: Int, _ body: @escaping @MainActor () -> Void) -> Bool {
        if group != nil {
            group?.append(body)
            groupBytes += bytes
            return true
        }
        guard reserve(bytes) else { return false }
        DispatchQueue.main.async { [self] in
            defer { release(bytes) }
            body()
        }
        return true
    }

    /// Runs what is delivered until `endGroup` in one turn of the main thread, so that no window shows a part of it.
    func beginGroup() { group = group ?? [] }

    func endGroup() {
        let bodies = group ?? [], bytes = groupBytes
        group = nil
        groupBytes = 0
        if !bodies.isEmpty { deliver(bytes) { bodies.forEach { $0() } } }
    }

    // Also charge small events, so a stream of control messages has a bound.
    private func charge(_ bytes: Int) -> Int {
        max(bytes, 16 << 10)
    }

    func reserve(_ bytes: Int) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        let cost = charge(bytes)
        while !stopped, used > 0, cost > limit - used {
            condition.wait()
        }
        guard !stopped else { return false }
        used += cost
        return true
    }

    func release(_ bytes: Int) {
        condition.lock()
        used -= charge(bytes)
        // The first waiter may need more space than was released.
        condition.broadcast()
        condition.unlock()
    }

    func cancel() {
        condition.lock()
        stopped = true
        condition.broadcast()
        condition.unlock()
    }
}
