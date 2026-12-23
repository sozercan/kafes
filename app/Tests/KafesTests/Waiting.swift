import XCTest

extension XCTestCase {
    /// For what a timer brings about. A busy Mac can run it late, so a fixed wait could miss it.
    func wait(until done: @autoclosure () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }
}
