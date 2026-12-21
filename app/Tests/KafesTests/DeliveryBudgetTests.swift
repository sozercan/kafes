import XCTest

@testable import Kafes

final class DeliveryBudgetTests: XCTestCase {
    func testSmallEventsReleaseTheirFullChargeEvenWithAnOversizeWaiter() {
        let budget = DeliveryBudget()
        defer { budget.cancel() }

        func reserve(_ bytes: Int) -> DispatchSemaphore {
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                if budget.reserve(bytes) { done.signal() }
            }
            return done
        }

        let frame = (64 << 20) - (16 << 10)
        XCTAssertEqual(reserve(frame).wait(timeout: .now() + 1), .success)
        XCTAssertEqual(reserve(0).wait(timeout: .now() + 1), .success)
        let large = reserve(Int.max)
        XCTAssertEqual(large.wait(timeout: .now() + 0.05), .timedOut)
        let small = reserve(1)
        XCTAssertEqual(small.wait(timeout: .now() + 0.05), .timedOut)

        budget.release(0)
        XCTAssertEqual(small.wait(timeout: .now() + 1), .success)
        let another = reserve(1)
        XCTAssertEqual(another.wait(timeout: .now() + 0.05), .timedOut)
        budget.release(1)
        XCTAssertEqual(another.wait(timeout: .now() + 1), .success)
        budget.release(1)
        budget.release(frame)
        guard large.wait(timeout: .now() + 1) == .success else {
            return XCTFail("Oversize delivery remained blocked after the queue drained")
        }

        let next = reserve(1)
        XCTAssertEqual(next.wait(timeout: .now() + 0.05), .timedOut)
        budget.release(Int.max)
        XCTAssertEqual(next.wait(timeout: .now() + 1), .success)
        budget.release(1)
    }
}
