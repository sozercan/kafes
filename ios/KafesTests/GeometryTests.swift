import CKafes
import XCTest
@testable import Kafes

final class GeometryTests: XCTestCase {
    func testColumnsKeepAppWindowsApart() {
        // An iPhone Duo: each half of the inner display, then all of it.
        var columns = Columns(side: 2670)
        XCTAssertEqual(columns.desktop, PixelSize(width: 2670, height: 2670))
        XCTAssertEqual(columns.start, columns.desktop)
        columns.fit(windows: 3)
        XCTAssertEqual(columns.desktop, PixelSize(width: 5340, height: 2670))
        XCTAssertEqual(columns.start, PixelSize(width: 2670, height: 2670))
        columns.fit(windows: 1)
        XCTAssertEqual(columns.count, 2, "an app stays where it is")
        let half = PixelSize(width: 1335, height: 1878)
        let (left, right) = (columns.slot(0, size: half), columns.slot(1, size: half))
        XCTAssertEqual(left, CGRect(x: 0, y: 0, width: 1334, height: 1878))
        XCTAssertFalse(left.intersects(right))
        // Growing one leaves the other where it is.
        XCTAssertFalse(columns.slot(0, size: PixelSize(width: 2670, height: 1878)).intersects(right))
        XCTAssertEqual(columns.slot(2, size: half).minX, 0)
    }

    func testAWindowThatOnlyMovesKeepsItsSize() {
        let rect = KafesRect(CGRect(x: 100.5, y: 160.5, width: 640, height: 480))
        XCTAssertEqual(rect, KafesRect(x: 100, y: 160, width: 640, height: 480))
    }

    func testAFrameBeyondTheLimitsStaysWithinThem() {
        XCTAssertEqual(KafesRect(CGRect(x: -3e9, y: 3e9, width: 5e9, height: 480)),
                       KafesRect(x: .min, y: .max, width: .max, height: 480))
    }

    func testColumnsGrowForALargerScreenWithinTheLimitsOfRDP() {
        var columns = Columns(side: 2034)
        XCTAssertFalse(columns.fit(PixelSize(width: 1398, height: 2034)))
        XCTAssertTrue(columns.fit(PixelSize(width: 2670, height: 1878)))
        XCTAssertEqual(columns.side, 2670)
        XCTAssertTrue(columns.fit(PixelSize(width: 6016, height: 3384)))
        XCTAssertEqual(columns.desktop, PixelSize(width: 4096, height: 4096))
        columns.fit(windows: 2)
        XCTAssertEqual(columns.desktop, PixelSize(width: 8192, height: 4096))
    }

    /// Windows 11 sent H.264 after a start with 3000×3000 and 4096×2304, but not with 4096×2320.
    func testAConnectionStartsWithADesktopThatGetsH264() {
        for (side, start) in [(3000, PixelSize(width: 3000, height: 3000)), (1400, PixelSize(width: 2800, height: 1400)),
                              (4096, PixelSize(width: 4096, height: 2304))] as [(CGFloat, PixelSize)] {
            var columns = Columns(side: side)
            columns.fit(windows: 2)
            XCTAssertEqual(columns.start, start)
        }
        for side in stride(from: CGFloat(200), through: 4096, by: 7) {
            for windows in 1...2 {
                var columns = Columns(side: side)
                columns.fit(windows: windows)
                XCTAssertLessThanOrEqual((columns.start.width + 15) / 16 * ((columns.start.height + 15) / 16), 36864)
            }
        }
    }

    func testThereIsRoomForAppsThatDoNotGetNarrow() {
        // The outer display of an iPhone Duo, where Outlook is 1626 wide.
        let outer = PixelSize(width: 1130, height: 2034)
        XCTAssertGreaterThan(CGFloat(Columns.room(on: outer, scalePercent: 250).height), 2034 * 1626 / 1130)
        XCTAssertEqual(Columns.room(on: outer, scalePercent: 100), outer)
        let inner = PixelSize(width: 2852, height: 2007)
        XCTAssertEqual(Columns.room(on: inner, scalePercent: 250), inner)
        XCTAssertEqual(Columns.room(on: PixelSize(width: 1206, height: 2622), scalePercent: 300).height, 3000)
    }

    func testAFullPictureKeepsItsPixels() {
        var view = Viewport()
        view.screenScale = 3
        view.size = CGSize(width: 445, height: 626)
        // RDP has no odd widths, so one column of pixels is missing.
        view.source = CGRect(x: 2670, y: 0, width: 1334, height: 1878)
        XCTAssertEqual(view.factor, 1.0 / 3)
        XCTAssertEqual(view.desktop(view.view(CGPoint(x: 2700, y: 40))).x, 2700, accuracy: 0.001)
        XCTAssertEqual(view.origin.x * 3, (view.origin.x * 3).rounded(), accuracy: 0.001)
    }

    func testASmallWindowIsShownWholeAndCentered() {
        var view = Viewport()
        view.screenScale = 2
        view.size = CGSize(width: 1000, height: 500)
        view.source = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        XCTAssertEqual(view.factor, 0.5)
        XCTAssertEqual(view.origin, CGPoint(x: 250, y: 0))
    }

    func testAnotherAppIsShownWhole() {
        var viewport = Viewport()
        viewport.size = CGSize(width: 500, height: 400)
        viewport.source = CGRect(x: 0, y: 0, width: 1000, height: 800)
        viewport.reach = viewport.source
        let whole = viewport
        viewport.zoom(by: 3, around: CGPoint(x: 400, y: 300))
        XCTAssertNotEqual(viewport, whole)
        viewport.fit()
        XCTAssertEqual(viewport, whole)
    }

    func testZoomKeepsThePointUnderTheFingers() {
        var view = Viewport()
        view.screenScale = 2
        view.size = CGSize(width: 1000, height: 700)
        view.source = CGRect(x: 0, y: 0, width: 2000, height: 1400)
        let fingers = CGPoint(x: 700, y: 300)
        let before = view.desktop(fingers)
        view.zoom(by: 2, around: fingers)
        XCTAssertEqual(view.desktop(fingers).x, before.x, accuracy: 1)
        XCTAssertEqual(view.desktop(fingers).y, before.y, accuracy: 1)
        // The picture never leaves the edges of the screen, and never gets smaller than it.
        view.pan(by: CGPoint(x: 5000, y: 5000))
        XCTAssertEqual(view.origin, .zero)
        view.zoom(by: 0.01, around: fingers)
        XCTAssertEqual(view.zoom, 1)
        XCTAssertEqual(view.origin, .zero)
    }

    func testTheCaretStaysAboveTheKeyboard() {
        var view = Viewport()
        view.screenScale = 2
        view.size = CGSize(width: 1000, height: 700)
        view.source = CGRect(x: 0, y: 0, width: 2000, height: 1400)
        view.covered = 300
        XCTAssertEqual(view.origin, .zero, "nothing moves until the caret is covered")
        let caret = CGRect(x: 100, y: 1200, width: 4, height: 40)
        view.reveal(caret)
        XCTAssertLessThanOrEqual(view.view(caret).maxY, 400)
        XCTAssertGreaterThanOrEqual(view.view(CGPoint(x: 0, y: 1400)).y, 400, "no gap above the keyboard")
        view.covered = 0
        XCTAssertEqual(view.origin, .zero)
    }

    func testReadingPositionSurvivesTheTwoStepsOfAnUnfold() {
        var view = Viewport()
        let outer = CGRect(x: 0, y: 0, width: 900, height: 1800)
        view.resize(to: CGSize(width: 300, height: 600), source: outer, reach: outer)
        view.zoom(by: 3, around: CGPoint(x: 120, y: 360))
        let before = view.desktop(CGPoint(x: 150, y: 300))
        let size = CGSize(width: 450, height: 650)
        view.resize(to: size, source: outer, reach: outer)
        let pane = CGRect(x: 2600, y: 0, width: 1350, height: 1950)
        view.resize(to: size, source: pane, reach: pane)
        let after = view.desktop(CGPoint(x: 225, y: 325))
        XCTAssertEqual((after.x - pane.minX) / pane.width, before.x / outer.width, accuracy: 0.002)
        XCTAssertEqual(after.y / pane.height, before.y / outer.height, accuracy: 0.002)
        XCTAssertEqual(view.zoom, 3)
    }

    func testAMenuBeyondTheEdgeCanBeReached() {
        var view = Viewport()
        view.screenScale = 2
        view.size = CGSize(width: 500, height: 400)
        view.source = CGRect(x: 2752, y: 0, width: 1000, height: 800)
        XCTAssertFalse(view.canPan)
        let menu = CGRect(x: 3700, y: 700, width: 200, height: 300)
        view.reach = view.source.union(menu)
        XCTAssertEqual(view.origin, .zero, "a menu alone moves nothing")
        XCTAssertEqual(view.factor, 0.5, "and nothing gets smaller")
        XCTAssertTrue(view.canPan)
        view.reveal(menu, margin: 0)
        XCTAssertTrue(CGRect(origin: .zero, size: view.size).contains(view.view(menu)))
        view.reach = view.source
        XCTAssertEqual(view.origin, .zero)
    }

    func testAPartlyFoldedDisplayGetsATrackpad() {
        let insets: (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
        let size = CGSize(width: 890, height: 626)
        let open = SessionLayout(size: size, insets: insets, fold: nil)
        XCTAssertEqual(open.canvas.size, size)
        XCTAssertNil(open.trackpad)
        let laptop = SessionLayout(size: size, insets: insets, fold: CGRect(x: 0, y: 303, width: 890, height: 20))
        XCTAssertEqual(laptop.canvas, CGRect(x: 0, y: 0, width: 890, height: 303))
        XCTAssertEqual(laptop.trackpad, CGRect(x: 0, y: 323, width: 890, height: 303))
        let book = SessionLayout(size: size, insets: insets, fold: CGRect(x: 435, y: 0, width: 20, height: 626))
        XCTAssertEqual(book.canvas, open.canvas, "a desktop can still span the display")
        XCTAssertNil(book.trackpad)
        XCTAssertEqual(book.split(at: 0.8)?.left, CGRect(x: 0, y: 0, width: 435, height: 626))
        XCTAssertEqual(book.split(at: 0.2)?.right, CGRect(x: 455, y: 0, width: 435, height: 626))
        XCTAssertNil(laptop.split(at: 0.5))
    }

    func testAFlatDividerCanMoveButNeverBeyondTheSafeArea() throws {
        let insets: (CGFloat, CGFloat, CGFloat) = (25, 44, 14)
        let flat = SessionLayout(size: CGSize(width: 910, height: 640), insets: insets, fold: nil)
        for fraction: CGFloat in [-1, 0.4, 0.6, 2] {
            let split = try XCTUnwrap(flat.split(at: fraction))
            XCTAssertEqual(split.left.union(split.right), flat.canvas)
            XCTAssertGreaterThanOrEqual(split.left.width, 280)
            XCTAssertGreaterThanOrEqual(split.right.width, 280)
            XCTAssertEqual(split.left.maxX, split.divider.minX)
            XCTAssertEqual(split.divider.maxX, split.right.minX)
        }
        let outer = SessionLayout(size: CGSize(width: 390, height: 810), insets: insets, fold: nil)
        XCTAssertNil(outer.split(at: 0.5))
    }

    func testTheSafeAreaAndAFoldNearTheEdge() {
        let size = CGSize(width: 890, height: 650)
        let insets: (CGFloat, CGFloat, CGFloat) = (24, 59, 10)
        let whole = CGRect(x: 59, y: 24, width: 821, height: 626)
        XCTAssertEqual(SessionLayout(size: size, insets: insets, fold: nil).canvas, whole)
        let laptop = SessionLayout(size: size, insets: insets, fold: CGRect(x: 0, y: 327, width: 890, height: 20))
        XCTAssertEqual(laptop.canvas, CGRect(x: 59, y: 24, width: 821, height: 303))
        XCTAssertEqual(laptop.trackpad, CGRect(x: 0, y: 347, width: 890, height: 303), "all of the lower half")
        for y: CGFloat in [110, 540] {
            let narrow = SessionLayout(size: size, insets: insets, fold: CGRect(x: 0, y: y, width: 890, height: 20))
            XCTAssertEqual(narrow.canvas, whole, "too little room on one side")
            XCTAssertNil(narrow.trackpad)
        }
    }
}
