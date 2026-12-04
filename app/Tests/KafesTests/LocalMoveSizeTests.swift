import CKafes
import XCTest

@testable import Kafes

final class LocalMoveSizeTests: XCTestCase {
    private let desktop = KafesRect(x: 0, y: 0, width: 3024, height: 1964)

    /// A window grabbed at (500, 600) on a 200% display; by default it is 1600 by 1000
    /// pixels and shown whole.
    private func tracking(
        _ kind: Int,
        frame: KafesRect = KafesRect(x: 200, y: 300, width: 1600, height: 1000),
        visible: KafesRect? = nil,
        min: (UInt32, UInt32) = (0, 0),
        max: (UInt32, UInt32) = (.max, .max)
    ) -> LocalMoveSize? {
        LocalMoveSize(
            MoveSizeRequest(kind: UInt32(kind), minWidth: min.0, minHeight: min.1, maxWidth: max.0, maxHeight: max.1),
            startPointer: CGPoint(x: 500, y: 600),
            startFrame: frame,
            visible: visible ?? frame,
            desktop: desktop,
            scale: 2
        )
    }

    func testAMoveFollowsThePointer() throws {
        let move = try XCTUnwrap(tracking(KAFES_MOVE_SIZE_MOVE))
        // Right 30 points and up 20: right 60 pixels and up 40 on the desktop.
        let frames = move.frames(pointer: CGPoint(x: 530, y: 620))
        let moved = KafesRect(x: 260, y: 260, width: 1600, height: 1000)
        XCTAssertEqual(frames, LocalMoveSize.Frames(frame: moved, visible: moved))
    }

    func testAMoveKeepsTheInvisibleBorders() throws {
        // Windows 11 keeps 7 pixel resize borders left, right and below the shown part.
        let move = try XCTUnwrap(tracking(
            KAFES_MOVE_SIZE_MOVE,
            visible: KafesRect(x: 207, y: 300, width: 1586, height: 993)
        ))
        let frames = move.frames(pointer: CGPoint(x: 530, y: 600))
        XCTAssertEqual(frames.frame, KafesRect(x: 260, y: 300, width: 1600, height: 1000))
        XCTAssertEqual(frames.visible, KafesRect(x: 267, y: 300, width: 1586, height: 993))
    }

    func testAMoveShowsWhatComesOntoTheDesktop() throws {
        // The bottom 336 pixels are below the desktop until the window moves up.
        let frame = KafesRect(x: 200, y: 1300, width: 1600, height: 1000)
        let move = try XCTUnwrap(tracking(
            KAFES_MOVE_SIZE_MOVE,
            frame: frame,
            visible: KafesRect(x: 200, y: 1300, width: 1600, height: 664)
        ))
        // Up 150 points: 300 pixels.
        let frames = move.frames(pointer: CGPoint(x: 500, y: 750))
        XCTAssertEqual(frames.frame, KafesRect(x: 200, y: 1000, width: 1600, height: 1000))
        XCTAssertEqual(frames.visible, KafesRect(x: 200, y: 1000, width: 1600, height: 964))

        // Dragged off the desktop, nothing is left to show.
        XCTAssertNil(move.frames(pointer: CGPoint(x: 500, y: -1000)).visible)
    }

    func testAResizeMovesOnlyTheDraggedEdges() throws {
        let topLeft = try XCTUnwrap(tracking(KAFES_MOVE_SIZE_TOP_LEFT))
        // Left 10 points and up 10: the top-left corner grows the window by 20 pixels each way.
        XCTAssertEqual(
            topLeft.frames(pointer: CGPoint(x: 490, y: 610)).frame,
            KafesRect(x: 180, y: 280, width: 1620, height: 1020)
        )

        let bottom = try XCTUnwrap(tracking(KAFES_MOVE_SIZE_BOTTOM))
        // Down 50 points: the bottom edge moves 100 pixels down; the sides stay.
        XCTAssertEqual(
            bottom.frames(pointer: CGPoint(x: 600, y: 550)).frame,
            KafesRect(x: 200, y: 300, width: 1600, height: 1100)
        )
    }

    func testAResizeStopsAtTheWindowsSizeLimits() throws {
        let right = try XCTUnwrap(tracking(KAFES_MOVE_SIZE_RIGHT, min: (1500, 0), max: (1700, .max)))
        XCTAssertEqual(right.frames(pointer: CGPoint(x: 400, y: 600)).frame.width, 1500)
        XCTAssertEqual(right.frames(pointer: CGPoint(x: 600, y: 600)).frame.width, 1700)

        // The left edge stops too, with the right edge where it was.
        let left = try XCTUnwrap(tracking(KAFES_MOVE_SIZE_LEFT, min: (1500, 0), max: (1700, .max)))
        XCTAssertEqual(
            left.frames(pointer: CGPoint(x: 600, y: 600)).frame,
            KafesRect(x: 300, y: 300, width: 1500, height: 1000)
        )
    }

    func testOnlyPointerMovesAndResizesAreTracked() {
        XCTAssertNil(tracking(KAFES_MOVE_SIZE_ENDED))
        XCTAssertNil(tracking(10))
    }
}
