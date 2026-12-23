import CKafes
import IOSurface
import XCTest

@testable import Kafes

final class DesktopGeometryTests: XCTestCase {
    /// A Retina display to the right of, and lower than, the primary display.
    private let geometry = DesktopGeometry(
        screenFrame: CGRect(x: 1000, y: -200, width: 1512, height: 982),
        scale: 2
    )

    func testDesktopIsTheDisplayAtBackingResolution() {
        XCTAssertEqual(geometry.pixelSize.width, 3024)
        XCTAssertEqual(geometry.pixelSize.height, 1964)
        XCTAssertEqual(geometry.scalePercent, 200)
    }

    func testDesktopWidthIsEvenAndCapped() {
        let odd = DesktopGeometry(screenFrame: CGRect(x: 0, y: 0, width: 1367, height: 768), scale: 1)
        XCTAssertEqual(odd.pixelSize.width, 1366)
        let huge = DesktopGeometry(screenFrame: CGRect(x: 0, y: 0, width: 6000, height: 3000), scale: 2)
        XCTAssertEqual(huge.pixelSize.width, 8192)
        XCTAssertEqual(huge.pixelSize.height, 6000)
    }

    func testDesktopRectMapsToScreenPointsWithTheOriginAtTheTop() {
        let rect = geometry.screenRect(for: KafesRect(x: 200, y: 100, width: 1280, height: 840))
        // 100 px from the top is 50 points below the display's top edge at y = 782.
        XCTAssertEqual(rect, CGRect(x: 1100, y: 782 - 50 - 420, width: 640, height: 420))
    }

    func testScreenRectRoundTrips() {
        let desktop = KafesRect(x: 200, y: 100, width: 1280, height: 840)
        let back = geometry.desktopRect(for: geometry.screenRect(for: desktop))
        XCTAssertEqual([back.x, back.y], [desktop.x, desktop.y])
        XCTAssertEqual([back.width, back.height], [desktop.width, desktop.height])
    }

    func testPointerMapsToDesktopPixelsAndClampsOutside() {
        let inside = geometry.desktopPoint(for: CGPoint(x: 1100.5, y: 782 - 50))
        XCTAssertEqual(inside.x, 201)
        XCTAssertEqual(inside.y, 100)
        let outside = geometry.desktopPoint(for: CGPoint(x: 0, y: 5000))
        XCTAssertEqual(outside.x, 0)
        XCTAssertEqual(outside.y, 0)
        let beyond = geometry.desktopPoint(for: CGPoint(x: 9000, y: -9000))
        XCTAssertEqual(beyond.x, 3023)
        XCTAssertEqual(beyond.y, 1963)
    }

    func testADesktopCoversTheDisplaysThatFit() throws {
        let laptop = (frame: CGRect(x: 0, y: 0, width: 1512, height: 982), scale: CGFloat(2))
        let left = (frame: CGRect(x: -1920, y: 100, width: 1920, height: 1080), scale: CGFloat(1))
        XCTAssertNil(DesktopGeometry.covering([]))
        let both = try XCTUnwrap(DesktopGeometry.covering([laptop, left]))
        XCTAssertEqual(both, DesktopGeometry(screenFrame: CGRect(x: -1920, y: 0, width: 3432, height: 1180), scale: 2))
        // Windows sees no negative coordinates, wherever the main display is.
        let main = both.desktopRect(for: laptop.frame)
        XCTAssertEqual([main.x, main.y], [3840, 396])
        // A sharper second display makes the whole session sharp.
        XCTAssertEqual(DesktopGeometry.covering([left, laptop])?.scale, 2)
        // A running session keeps its scale.
        XCTAssertEqual(DesktopGeometry.covering([left, laptop], scale: 1)?.scale, 1)

        let wide = (frame: CGRect(x: 1512, y: 0, width: 5120, height: 1440), scale: CGFloat(1))
        XCTAssertEqual(DesktopGeometry.covering([laptop, wide, left])?.screenFrame, both.screenFrame)
        XCTAssertEqual(DesktopGeometry.covering([wide, laptop])?.scale, 1)
        // A sharp session shows what fits of a main display that is too wide for it.
        let cropped = try XCTUnwrap(DesktopGeometry.covering([wide], scale: 2))
        XCTAssertEqual(cropped.screenFrame, CGRect(x: 1512, y: 0, width: 4096, height: 1440))
        XCTAssertEqual(cropped.desktopRect(for: wide.frame), cropped.pixelBounds)
    }

    func testWorkAreaIsClippedToTheDisplay() {
        // The visible frame without a 25 point menu bar and a 70 point Dock.
        let visible = CGRect(x: 1000, y: -200 + 70, width: 1512, height: 982 - 70 - 25)
        let workArea = geometry.desktopRect(for: visible)
        XCTAssertEqual([workArea.x, workArea.y], [0, 50])
        XCTAssertEqual([workArea.width, workArea.height], [3024, 1774])
    }
}

final class WindowSurfaceTests: XCTestCase {
    func testDirtyDrawMatchesFullSnapshotAtBothDisplayScales() throws {
        // Odd dimensions exercise padded rows. Every pixel is different,
        // including translucent pixels above and below the dirty rectangle.
        let width = 13, height = 9
        let surface = try XCTUnwrap(WindowSurface(width: width, height: height))
        var data = Data()
        for i in 0..<(width * height) {
            data.append(contentsOf: [UInt8(i), 20, 30, 128])
        }
        XCTAssertTrue(surface.write(
            region: KafesRect(x: 0, y: 0, width: UInt32(width), height: UInt32(height)), bgra: data
        ))
        let full = try XCTUnwrap(surface.makeImage())
        for scale: CGFloat in [1, 2] {
            let bounds = CGRect(x: 3, y: 5, width: CGFloat(width) / scale, height: CGFloat(height) / scale)
            for pixels in [
                CGRect(x: 2.25, y: 1.25, width: 3.5, height: 2.5),
                CGRect(x: -1, y: 6, width: 4, height: 5),
                CGRect(x: 11, y: -1, width: 4, height: 3),
                CGRect(x: 15, y: 6, width: 2, height: 2),
                CGRect(x: 0, y: 0, width: width, height: height),
            ] {
                let dirty = pixels.applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
                    .offsetBy(dx: bounds.minX, dy: bounds.minY)
                func render(optimized: Bool) throws -> Data {
                    let context = try XCTUnwrap(CGContext(
                        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: full.bitmapInfo.rawValue
                    ))
                    context.scaleBy(x: scale, y: scale)
                    context.translateBy(x: -bounds.minX, y: -bounds.minY)
                    context.clip(to: dirty)
                    if optimized {
                        surface.draw(in: context, bounds: bounds, dirtyRect: dirty)
                    } else {
                        context.setBlendMode(.copy)
                        context.interpolationQuality = .none
                        context.draw(full, in: bounds)
                    }
                    context.flush()
                    return Data(bytes: try XCTUnwrap(context.data), count: height * width * 4)
                }
                XCTAssertEqual(try render(optimized: true), try render(optimized: false), "\(dirty) at \(scale)x")
            }
        }
    }

    func testIOSurfacePreservesPremultipliedAlphaAndSnapshot() throws {
        let surface = try XCTUnwrap(WindowSurface(width: 2, height: 1))
        XCTAssertNotNil(surface.storage)
        let region = KafesRect(x: 0, y: 0, width: 2, height: 1)
        let bytes = Data([0, 64, 128, 128, 0, 0, 0, 0])
        XCTAssertTrue(surface.write(region: region, bgra: bytes))
        let image = try XCTUnwrap(surface.makeImage())
        XCTAssertEqual(image.alphaInfo, .premultipliedFirst)
        XCTAssertTrue(surface.write(region: region, bgra: Data(repeating: 255, count: 8)))
        let snapshot = try XCTUnwrap(image.dataProvider?.data) as Data
        XCTAssertEqual(snapshot.prefix(8), bytes)
        XCTAssertEqual(surface.bgra(rows: 0..<1), Data(repeating: 255, count: 8))
    }

    func testSurfacesOnScreenAreMarkedAsSRGB() throws {
        let surface = try XCTUnwrap(WindowSurface(width: 2, height: 1))
        for buffer in [surface.storage, surface.makeDisplayBuffer()] {
            let space = try XCTUnwrap(buffer).attachment(forKey: kIOSurfaceColorSpace as String)
            XCTAssertEqual(space as? String, CGColorSpace.sRGB as String)
        }
    }

    func testRegionIsWrittenAtItsOffset() throws {
        let surface = try XCTUnwrap(WindowSurface(width: 4, height: 3))
        let bgra = Data([0x33, 0x22, 0x11, 0xFF, 0x66, 0x55, 0x44, 0xFF])
        XCTAssertTrue(surface.write(region: KafesRect(x: 2, y: 1, width: 2, height: 1), bgra: bgra))
        XCTAssertEqual(surface.pixel(x: 2, y: 1), 0x112233)
        XCTAssertEqual(surface.pixel(x: 3, y: 1), 0x445566)
        XCTAssertEqual(surface.pixel(x: 1, y: 1), 0)
    }

    func testRegionOutsideTheSurfaceOrShortDataIsRejected() throws {
        let surface = try XCTUnwrap(WindowSurface(width: 4, height: 3))
        let pixel = Data([1, 2, 3, 0xFF])
        XCTAssertFalse(surface.write(region: KafesRect(x: 4, y: 0, width: 1, height: 1), bgra: pixel))
        XCTAssertFalse(surface.write(region: KafesRect(x: -1, y: 0, width: 1, height: 1), bgra: pixel))
        XCTAssertFalse(surface.write(region: KafesRect(x: 0, y: 0, width: 2, height: 1), bgra: pixel))
        XCTAssertNil(WindowSurface(width: 0, height: 10))
    }

    func testRowsComeOutTightlyPackedWithoutRowPadding() throws {
        // Three pixels make 12 byte rows, which the bitmap pads, so a wrong stride or
        // offset shows up as misplaced bytes.
        let surface = try XCTUnwrap(WindowSurface(width: 3, height: 4))
        let all = Data((0..<48).map { UInt8($0) })
        XCTAssertTrue(surface.write(region: KafesRect(x: 0, y: 0, width: 3, height: 4), bgra: all))

        XCTAssertEqual(surface.bgra(rows: 0..<4), all)
        XCTAssertEqual(surface.bgra(rows: 1..<3), all.subdata(in: 12..<36))
        XCTAssertEqual(surface.bgra(rows: 3..<9), all.subdata(in: 36..<48), "rows past the bottom are left out")
        XCTAssertEqual(surface.bgra(rows: 4..<6), Data())
    }

    func testWindowsKeepTheirDesktopUntilWindowsReportsAnother() {
        let one = DesktopGeometry(screenFrame: CGRect(x: 0, y: 0, width: 800, height: 500), scale: 2)
        let left = DesktopGeometry(screenFrame: CGRect(x: -800, y: 0, width: 1600, height: 500), scale: 2)
        let right = DesktopGeometry(screenFrame: CGRect(x: 0, y: 0, width: 1600, height: 500), scale: 2)
        var desktop = DesktopRequest(one)
        XCTAssertFalse(desktop.want(one))
        XCTAssertEqual(desktop.granted(main: one.screenFrame), one)

        // Windows may never answer, or choose something else.
        XCTAssertTrue(desktop.want(left))
        XCTAssertNil(desktop.granted(main: one.screenFrame))
        desktop.size = KafesRect(x: 0, y: 0, width: 1024, height: 768)
        XCTAssertNil(desktop.granted(main: one.screenFrame))
        desktop.size = left.pixelBounds
        XCTAssertEqual(desktop.granted(main: one.screenFrame), left)
        // The same desktop, with the display on the other side.
        XCTAssertFalse(desktop.want(right))
        XCTAssertEqual(desktop.granted(main: one.screenFrame), right)

        // The display goes and comes back before Windows answers.
        XCTAssertTrue(desktop.want(one))
        XCTAssertTrue(desktop.want(right))
        desktop.size = one.pixelBounds
        XCTAssertNil(desktop.granted(main: one.screenFrame))
        desktop.size = right.pixelBounds
        XCTAssertEqual(desktop.granted(main: one.screenFrame), right)

        // A new connection starts at its first size again.
        desktop.size = one.pixelBounds
        XCTAssertTrue(desktop.want(right))

        // Not again and again when a connection made for the new size gets the old one.
        desktop.reconnectingToResize()
        XCTAssertFalse(desktop.want(right))
        XCTAssertEqual(desktop.granted(main: one.screenFrame), one)
        XCTAssertTrue(desktop.want(one))
        XCTAssertEqual(desktop.granted(main: one.screenFrame), one)
        XCTAssertTrue(desktop.want(right))
    }

    func testASmallerFirstDesktopCoversTheMainDisplay() {
        let main = CGRect(x: 0, y: 0, width: 800, height: 500)
        let both = DesktopGeometry(screenFrame: CGRect(x: -800, y: -100, width: 1600, height: 600), scale: 2)
        var desktop = DesktopRequest(both)
        desktop.size = KafesRect(x: 0, y: 0, width: 2000, height: 1200)
        let granted = desktop.granted(main: main)
        XCTAssertEqual(granted, DesktopGeometry(screenFrame: CGRect(x: 0, y: -100, width: 1000, height: 600), scale: 2))
        XCTAssertEqual(granted?.pixelBounds, desktop.size)
        XCTAssertFalse(desktop.want(both))
    }
}
