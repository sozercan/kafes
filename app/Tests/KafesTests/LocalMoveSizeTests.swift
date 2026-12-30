import CKafes
import XCTest

@testable import Kafes

final class LocalMoveSizeTests: XCTestCase {
    /// A 3024 by 1964 pixel desktop on a 200% display.
    private let geometry = DesktopGeometry(screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982), scale: 2)
    private let window = KafesRect(x: 200, y: 300, width: 1600, height: 1000)

    /// The button went down at (500, 600) in points, (1000, 764) on the desktop: 800 by
    /// 464 pixels into the default window.
    private func tracking(
        _ kind: Int,
        frame: KafesRect? = nil,
        visible: KafesRect? = nil,
        press: CGPoint = CGPoint(x: 500, y: 600),
        min: (UInt32, UInt32) = (0, 0),
        max: (UInt32, UInt32) = (.max, .max),
        grab: (Int32, Int32) = (800, 464)
    ) -> LocalMoveSize? {
        let frame = frame ?? window
        guard let request = MoveSizeRequest(
            kind: UInt32(kind), minWidth: min.0, minHeight: min.1, maxWidth: max.0, maxHeight: max.1,
            grabX: grab.0, grabY: grab.1
        ) else { return nil }
        return LocalMoveSize(request, startPointer: press, startFrame: frame, visible: visible ?? frame, geometry: geometry)
    }

    func testAMoveKeepsThePointerWhereItHoldsTheWindow() throws {
        let move = try XCTUnwrap(tracking(KAFES_MOVE_SIZE_MOVE))
        // Right 30 points and up 20: the pointer is at (1060, 724) on the desktop.
        let frames = move.frames(pointer: CGPoint(x: 530, y: 620), frame: window, visible: window)
        let moved = KafesRect(x: 260, y: 260, width: 1600, height: 1000)
        XCTAssertEqual(frames, LocalMoveSize.Frames(frame: moved, visible: moved))
    }

    func testDelayedMoveStartDoesNotClipAWindowAtTheDesktopEdge() throws {
        // The pointer moved 22 px left and 12 px up before Windows began the drag.
        // At release the right and bottom edges should just fit the desktop.
        let move = try XCTUnwrap(tracking(KAFES_MOVE_SIZE_MOVE, grab: (778, 452)))
        let frames = move.frames(pointer: CGPoint(x: 1112, y: 268), frame: window, visible: window)
        let expected = KafesRect(x: 1424, y: 964, width: 1600, height: 1000)
        XCTAssertEqual(frames, LocalMoveSize.Frames(frame: expected, visible: expected))
    }

    func testAMoveTakesTheSizeWindowsGaveTheWindow() throws {
        // A maximized window, 8 pixels past each desktop edge. Dragging its title bar makes
        // Windows restore it to 1200 by 800, held 600 by 20 pixels from its corner.
        let maximized = KafesRect(x: -8, y: -8, width: 3040, height: 1980)
        let move = try XCTUnwrap(tracking(
            KAFES_MOVE_SIZE_MOVE,
            frame: maximized,
            visible: KafesRect(x: 0, y: 0, width: 3024, height: 1964),
            grab: (600, 20)
        ))
        let restored = KafesRect(x: 400, y: 744, width: 1200, height: 800)
        let frames = move.frames(
            pointer: CGPoint(x: 500, y: 600),
            frame: restored,
            visible: KafesRect(x: 407, y: 744, width: 1186, height: 793)
        )
        XCTAssertEqual(frames.frame, restored)
        XCTAssertEqual(frames.visible, KafesRect(x: 407, y: 744, width: 1186, height: 793))
    }

    func testAGrabFromBeforeARestoreKeepsItsProportion() throws {
        // Held 2400 pixels into a 3040 pixel maximized window, which then becomes 1200 wide.
        let maximized = KafesRect(x: -8, y: -8, width: 3040, height: 1980)
        let move = try XCTUnwrap(tracking(KAFES_MOVE_SIZE_MOVE, frame: maximized, grab: (2400, 20)))
        let restored = KafesRect(x: 0, y: 0, width: 1200, height: 800)
        let frames = move.frames(pointer: CGPoint(x: 1000, y: 600), frame: restored, visible: restored)
        // 2400 / 3040 of 1200 is 947 pixels left of the pointer at x = 2000.
        XCTAssertEqual(frames.frame, KafesRect(x: 1053, y: 744, width: 1200, height: 800))
    }

    func testAMoveKeepsTheInvisibleBorders() throws {
        // Windows 11 keeps 7 pixel resize borders left, right and below the shown part.
        let shown = KafesRect(x: 207, y: 300, width: 1586, height: 993)
        let move = try XCTUnwrap(tracking(KAFES_MOVE_SIZE_MOVE, visible: shown))
        let frames = move.frames(pointer: CGPoint(x: 530, y: 600), frame: window, visible: shown)
        XCTAssertEqual(frames.frame, KafesRect(x: 260, y: 300, width: 1600, height: 1000))
        XCTAssertEqual(frames.visible, KafesRect(x: 267, y: 300, width: 1586, height: 993))
    }

    func testAMoveShowsWhatComesOntoTheDesktop() throws {
        // The bottom 336 pixels are below the desktop until the window moves up.
        let low = KafesRect(x: 200, y: 1300, width: 1600, height: 1000)
        let shown = KafesRect(x: 200, y: 1300, width: 1600, height: 664)
        let move = try XCTUnwrap(tracking(
            KAFES_MOVE_SIZE_MOVE, frame: low, visible: shown, press: CGPoint(x: 500, y: 332), grab: (800, 0)
        ))
        // The pointer at 1000 pixels from the top.
        let frames = move.frames(pointer: CGPoint(x: 500, y: 482), frame: low, visible: shown)
        XCTAssertEqual(frames.frame, KafesRect(x: 200, y: 1000, width: 1600, height: 1000))
        XCTAssertEqual(frames.visible, KafesRect(x: 200, y: 1000, width: 1600, height: 964))

        // Dragged off the desktop, nothing is left to show.
        XCTAssertNil(move.frames(pointer: CGPoint(x: 500, y: -1000), frame: low, visible: shown).visible)
    }

    func testAResizeMovesOnlyTheDraggedEdges() throws {
        let topLeft = try XCTUnwrap(tracking(KAFES_MOVE_SIZE_TOP_LEFT))
        // Left 10 points and up 10: the top-left corner grows the window by 20 pixels each way.
        XCTAssertEqual(
            topLeft.frames(pointer: CGPoint(x: 490, y: 610), frame: window, visible: window).frame,
            KafesRect(x: 180, y: 280, width: 1620, height: 1020)
        )

        let bottom = try XCTUnwrap(tracking(KAFES_MOVE_SIZE_BOTTOM))
        // Down 50 points: the bottom edge moves 100 pixels down; the sides stay.
        XCTAssertEqual(
            bottom.frames(pointer: CGPoint(x: 600, y: 550), frame: window, visible: window).frame,
            KafesRect(x: 200, y: 300, width: 1600, height: 1100)
        )
    }

    func testAResizeStopsAtTheWindowsSizeLimits() throws {
        let right = try XCTUnwrap(tracking(KAFES_MOVE_SIZE_RIGHT, min: (1500, 0), max: (1700, .max)))
        XCTAssertEqual(right.frames(pointer: CGPoint(x: 400, y: 600), frame: window, visible: window).frame.width, 1500)
        XCTAssertEqual(right.frames(pointer: CGPoint(x: 600, y: 600), frame: window, visible: window).frame.width, 1700)

        // The left edge stops too, with the right edge where it was.
        let left = try XCTUnwrap(tracking(KAFES_MOVE_SIZE_LEFT, min: (1500, 0), max: (1700, .max)))
        XCTAssertEqual(
            left.frames(pointer: CGPoint(x: 600, y: 600), frame: window, visible: window).frame,
            KafesRect(x: 300, y: 300, width: 1500, height: 1000)
        )
    }

    func testAMaximumBelowTheMinimumKeepsTheMinimum() throws {
        let right = try XCTUnwrap(tracking(KAFES_MOVE_SIZE_RIGHT, min: (1500, 0), max: (100, .max)))
        for x: CGFloat in [400, 600] {
            XCTAssertEqual(right.frames(pointer: CGPoint(x: x, y: 600), frame: window, visible: window).frame,
                           KafesRect(x: 200, y: 300, width: 1500, height: 1000))
        }
        let left = try XCTUnwrap(tracking(KAFES_MOVE_SIZE_LEFT, min: (1500, 0), max: (0, .max)))
        XCTAssertEqual(left.frames(pointer: CGPoint(x: 400, y: 600), frame: window, visible: window).frame,
                       KafesRect(x: 300, y: 300, width: 1500, height: 1000))
    }

    func testAFrameSetOnTheMacKeepsTheInvisibleBorders() {
        // 14 px invisible borders on the left, right and bottom.
        let frame = KafesRect(x: 186, y: 300, width: 1628, height: 1014)
        let visible = KafesRect(x: 200, y: 300, width: 1600, height: 1000)
        let old = geometry.screenRect(for: visible)
        func moved(_ frame: KafesRect, _ visible: KafesRect, to new: CGRect) -> KafesRect {
            LocalMoveSize.frame(frame, visible: visible, movedFrom: geometry.screenRect(for: visible), to: new, geometry: geometry)
        }
        XCTAssertEqual(moved(frame, visible, to: old.offsetBy(dx: 10, dy: -20)),
                       KafesRect(x: 206, y: 340, width: 1628, height: 1014))
        let half = CGRect(x: 0, y: 0, width: 756, height: 950)
        XCTAssertEqual(moved(frame, visible, to: half), KafesRect(x: -14, y: 64, width: 1540, height: 1914))

        // Half of this one hangs off the right edge.
        let hanging = KafesRect(x: 2224, y: 300, width: 1600, height: 1000)
        let shown = KafesRect(x: 2224, y: 300, width: 800, height: 1000)
        XCTAssertEqual(moved(hanging, shown, to: geometry.screenRect(for: shown).offsetBy(dx: -100, dy: 0)),
                       KafesRect(x: 2024, y: 300, width: 1600, height: 1000))
        XCTAssertEqual(moved(hanging, shown, to: half), KafesRect(x: 0, y: 64, width: 1512, height: 1900))
        // It keeps its width while only its height changes.
        var taller = geometry.screenRect(for: shown).offsetBy(dx: -100, dy: 0)
        taller.size.height += 50
        XCTAssertEqual(moved(hanging, shown, to: taller), KafesRect(x: 2024, y: 200, width: 1600, height: 1100))
    }

    func testOnlyPointerMovesAndResizesAreTracked() {
        XCTAssertNil(tracking(KAFES_MOVE_SIZE_ENDED))
        XCTAssertNil(tracking(10))
    }
}

final class RemoteWindowInfoTests: XCTestCase {
    func testOnlyMenusTooltipsAndTheLikeAreTransient() {
        for (style, extendedStyle, owner, expected): (UInt32, UInt32, UInt32, Bool) in [
            (0x10CF_0000, 0, 0, false), // An ordinary window.
            (0x90C8_0000, 0, 1, false), // A dialog: an owned popup with a title bar.
            (0x9000_0000, 0, 0, false), // A main window without a title bar.
            (0x9000_0000, 0, 1, true), // A menu.
            (0x9080_0000, 0, 1, true), // A menu with a border, which is half of WS_CAPTION.
            (0x1000_0000, 0x80, 0, true), // A tooltip.
            (0x10C0_0000, 0x80, 0, false), // A tool palette with a title bar.
            (0x10C0_0000, 0x0800_0000, 0, true), // WS_EX_NOACTIVATE.
        ] {
            let info = RemoteWindowInfo(
                id: 2, ownerID: owner, style: style, extendedStyle: extendedStyle, showState: RemoteWindowInfo.showMinimized,
                title: "", frame: KafesRect(x: 0, y: 0, width: 1, height: 1), visible: nil
            )
            let name = String(format: "%08x %08x %u", style, extendedStyle, owner)
            XCTAssertEqual(info.isTransient, expected, name)
            // The Dock has no place for a minimized menu.
            XCTAssertEqual(info.isMinimized, !expected, name)
            XCTAssertEqual(info.keepsDockAppOpen, !expected, name)
        }
    }
}
