import CKafes
import XCTest

@testable import Kafes

final class LocalMoveSizeTests: XCTestCase {
    /// A window whose whole frame is 1600 by 1000 pixels at 200%, shown as an 800 by 500
    /// point Mac window, grabbed at (500, 600).
    private func tracking(_ kind: Int, min: (UInt32, UInt32) = (0, 0), max: (UInt32, UInt32) = (.max, .max)) -> LocalMoveSize? {
        LocalMoveSize(
            MoveSizeRequest(kind: UInt32(kind), minWidth: min.0, minHeight: min.1, maxWidth: max.0, maxHeight: max.1),
            startPointer: CGPoint(x: 500, y: 600),
            startScreenFrame: CGRect(x: 100, y: 200, width: 800, height: 500),
            startFrame: KafesRect(x: 200, y: 300, width: 1600, height: 1000),
            scale: 2
        )
    }

    func testAMoveFollowsThePointerOnBothSides() throws {
        let move = try XCTUnwrap(tracking(KAFES_MOVE_SIZE_MOVE))
        // Right 30 points and up 20: right 60 pixels and up 40 on the desktop.
        let frames = move.frames(pointer: CGPoint(x: 530, y: 620))
        XCTAssertEqual(frames.screen, CGRect(x: 130, y: 220, width: 800, height: 500))
        XCTAssertEqual(frames.remote, KafesRect(x: 260, y: 260, width: 1600, height: 1000))
    }

    func testAResizeMovesOnlyTheDraggedEdges() throws {
        let topLeft = try XCTUnwrap(tracking(KAFES_MOVE_SIZE_TOP_LEFT))
        // Left 10 points and up 10: the top-left corner grows the window by 20 pixels each way.
        let frames = topLeft.frames(pointer: CGPoint(x: 490, y: 610))
        XCTAssertEqual(frames.screen, CGRect(x: 90, y: 200, width: 810, height: 510))
        XCTAssertEqual(frames.remote, KafesRect(x: 180, y: 280, width: 1620, height: 1020))

        let bottom = try XCTUnwrap(tracking(KAFES_MOVE_SIZE_BOTTOM))
        // Down 50 points: the bottom edge moves 100 pixels down; the sides stay.
        let lower = bottom.frames(pointer: CGPoint(x: 600, y: 550))
        XCTAssertEqual(lower.screen, CGRect(x: 100, y: 150, width: 800, height: 550))
        XCTAssertEqual(lower.remote, KafesRect(x: 200, y: 300, width: 1600, height: 1100))
    }

    func testAResizeStopsAtTheWindowsSizeLimits() throws {
        let right = try XCTUnwrap(tracking(KAFES_MOVE_SIZE_RIGHT, min: (1500, 0), max: (1700, .max)))
        XCTAssertEqual(right.frames(pointer: CGPoint(x: 400, y: 600)).remote.width, 1500)
        XCTAssertEqual(right.frames(pointer: CGPoint(x: 600, y: 600)).remote.width, 1700)

        // The left edge stops too, with the right edge where it was.
        let left = try XCTUnwrap(tracking(KAFES_MOVE_SIZE_LEFT, min: (1500, 0), max: (1700, .max)))
        let narrow = left.frames(pointer: CGPoint(x: 600, y: 600))
        XCTAssertEqual(narrow.remote, KafesRect(x: 300, y: 300, width: 1500, height: 1000))
        XCTAssertEqual(narrow.screen, CGRect(x: 150, y: 200, width: 750, height: 500))
    }

    func testOnlyPointerMovesAndResizesAreTracked() {
        XCTAssertNil(tracking(KAFES_MOVE_SIZE_ENDED))
        XCTAssertNil(tracking(10))
    }
}
