import AppKit
import CKafes
import IOSurface
import XCTest

@testable import Kafes

final class ScrollMotionTests: XCTestCase {
    func testStraightAlphaImageRejectsShortOrOverflowingRows() throws {
        let rgba = Data([0xff, 0, 0, 0x80])
        let icon = try XCTUnwrap(WindowManager.image(width: 1, height: 1, rgba: rgba, scale: 2))
        XCTAssertEqual(icon.size, CGSize(width: 0.5, height: 0.5))
        XCTAssertNil(WindowManager.image(width: 1, height: 2, rgba: rgba, scale: 1))
        XCTAssertNil(WindowManager.image(width: .max, height: 2, rgba: rgba, scale: 1))
    }

    func testFrameWaitsForAFreeBufferWithoutDiscardingPaints() throws {
        let surface = try XCTUnwrap(WindowSurface(width: 2, height: 2))
        var buffers: [WindowSurface.Buffer] = []
        guard case let .ready(front) = surface.frame(in: &buffers, replacing: nil, limit: 1) else { return XCTFail() }
        let dirty = CGRect(x: 0, y: 0, width: 1, height: 1)
        buffers[0].invalidate(dirty)
        guard case .busy = surface.frame(in: &buffers, replacing: front, limit: 1) else { return XCTFail() }
        XCTAssertEqual(buffers[0].dirty, [dirty])
        guard case let .ready(next) = surface.frame(in: &buffers, replacing: front, limit: 2) else { return XCTFail() }
        XCTAssertFalse(next === front)
        XCTAssertTrue(buffers[1].dirty.isEmpty)
    }

    func testScatteredUpdatesStaySmallUntilTheDisplayBufferIsReused() throws {
        let surface = try XCTUnwrap(WindowSurface(width: 640, height: 360))
        var buffers: [WindowSurface.Buffer] = []
        guard case let .ready(first) = surface.frame(in: &buffers, replacing: nil, limit: 2) else { return XCTFail() }
        // Each frame changes a different half of the grid. The first buffer
        // must catch up on both frames when it becomes the spare.
        func paint(_ parity: Int) {
            let tile = Data(repeating: UInt8(parity + 1), count: 16 * 16 * 4)
            for i in stride(from: parity, to: 96, by: 2) {
                let rect = KafesRect(x: Int32(i % 8 * 80), y: Int32(i / 8 * 30), width: 16, height: 16)
                XCTAssertTrue(surface.write(region: rect, bgra: tile))
                for index in buffers.indices { buffers[index].invalidate(rect.cgRect) }
            }
        }
        paint(0)
        guard case let .ready(second) = surface.frame(in: &buffers, replacing: first, limit: 2) else { return XCTFail() }
        paint(1)
        XCTAssertEqual(buffers[0].dirty.reduce(0) { $0 + $1.width * $1.height }, 96 * 16 * 16)
        guard case let .ready(next) = surface.frame(in: &buffers, replacing: second, limit: 2) else { return XCTFail() }
        XCTAssertTrue(next === first)
        XCTAssertTrue(buffers[0].dirty.isEmpty)
        assertPixels(next, match: surface)
    }

    private func assertPixels(_ image: IOSurface, match surface: WindowSurface) {
        guard image.lock(options: .readOnly, seed: nil) == 0 else { return XCTFail() }
        defer { _ = image.unlock(options: .readOnly, seed: nil) }
        for y in 0..<surface.height {
            let row = Data(bytes: image.baseAddress + y * image.bytesPerRow, count: surface.width * 4)
            XCTAssertEqual(row, surface.bgra(rows: y..<(y + 1)), "Row \(y)")
        }
    }

    func testScrollsAndPaintsMatchMovingEachRow() throws {
        let width = 40, height = 90
        let surface = try XCTUnwrap(WindowSurface(width: width, height: height))
        var expected = (0..<(width * height)).map { UInt32($0) | 0xff00_0000 }
        let all = KafesRect(x: 0, y: 0, width: UInt32(width), height: UInt32(height))
        XCTAssertTrue(surface.write(region: all, bgra: expected.withUnsafeBytes { Data($0) }))
        var buffers: [WindowSurface.Buffer] = []
        var front: IOSurface?
        var random = SystemRandomNumberGenerator()
        for step in 0..<600 {
            // Mostly one pane, with its margin and scroll bar in turn as in Edge, but sometimes other columns.
            let left = step % 23 == 22 ? Int.random(in: 0..<20, using: &random) : 3 - step % 2
            let columns = step % 23 == 22 ? Int.random(in: 1...20, using: &random) : 30 + step % 3 * 2
            let distance = Int.random(in: 1...20, using: &random) * (Bool.random(using: &random) ? 1 : -1)
            let count = Int.random(in: 1...(height - abs(distance) - 2), using: &random)
            let top = max(0, -distance) + Int.random(in: 0...(height - abs(distance) - count), using: &random)
            // Fractional scaling repeats some rows.
            let rows = (0..<count).map { i -> UInt16 in
                let row = top + i + distance
                return UInt16(i % 9 == 4 && abs(distance) > 1 ? row - distance.signum() : row)
            }
            var region = KafesRect(x: Int32(left), y: Int32(top), width: UInt32(columns), height: UInt32(count))
            let move = WindowScroll(contentWidth: width, contentHeight: height, region: region)
            XCTAssertTrue(surface.scroll(move, rows: rows.withUnsafeBytes { Data($0) }))
            for index in buffers.indices { buffers[index].invalidate(region.cgRect) }
            let old = expected
            for (i, row) in rows.enumerated() {
                for x in left..<(left + columns) { expected[(top + i) * width + x] = old[Int(row) * width + x] }
            }
            if step % 3 != 0 {
                let x = Int.random(in: 0..<30, using: &random), y = Int.random(in: 0..<80, using: &random)
                region = KafesRect(x: Int32(x), y: Int32(y), width: 10, height: 10)
                let tile = (0..<100).map { UInt32(step * 1000 + $0) | 0xff00_0000 }
                XCTAssertTrue(surface.write(region: region, bgra: tile.withUnsafeBytes { Data($0) }))
                for index in buffers.indices { buffers[index].invalidate(region.cgRect) }
                for i in 0..<100 { expected[(y + i / 10) * width + x + i % 10] = tile[i] }
            }
            if step % 50 == 49 {
                let image = try XCTUnwrap(surface.makeImage())
                let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
                for y in 0..<height {
                    let start = y * image.bytesPerRow
                    XCTAssertEqual(bytes[start..<(start + width * 4)],
                                   expected[(y * width)..<((y + 1) * width)].withUnsafeBytes { Data($0) })
                }
            }
            guard surface.bgra(rows: 0..<height) == expected.withUnsafeBytes({ Data($0) }) else {
                return XCTFail("Wrong pixels after step \(step)")
            }
            XCTAssertEqual(surface.pixel(x: 5, y: 40), expected[40 * width + 5] & 0xff_ffff)
            XCTAssertEqual(surface.bgra(rows: 7..<60, columns: 2..<35).prefix(4),
                           expected[7 * width + 2..<7 * width + 3].withUnsafeBytes { Data($0) })
            guard case let .ready(next) = surface.frame(in: &buffers, replacing: front, limit: 3) else { return XCTFail() }
            assertPixels(next, match: surface)
            front = next
        }
    }

    func testDirtyRegionsMergeTouchingStripsAndBoundScatteredPaints() throws {
        let surface = try XCTUnwrap(WindowSurface(width: 512, height: 32))
        var buffer = WindowSurface.Buffer(storage: try XCTUnwrap(surface.makeDisplayBuffer()), dirty: [])
        for x in 0..<512 {
            buffer.invalidate(CGRect(x: x, y: 0, width: 1, height: 16))
        }
        XCTAssertEqual(buffer.dirty, [CGRect(x: 0, y: 0, width: 512, height: 16)])
        for x in stride(from: 0, to: 512, by: 2) {
            buffer.invalidate(CGRect(x: x, y: 31, width: 1, height: 1))
            XCTAssertLessThanOrEqual(buffer.dirty.count, 128)
        }
        for x in stride(from: 0, to: 512, by: 2) {
            XCTAssertTrue(buffer.dirty.contains { $0.contains(CGRect(x: x, y: 31, width: 1, height: 1)) })
        }
    }

    func testSparseOverflowSurvivesScrollAndResetsOnReuse() throws {
        let surface = try XCTUnwrap(WindowSurface(width: 513, height: 257))
        var buffers: [WindowSurface.Buffer] = []
        guard case let .ready(first) = surface.frame(in: &buffers, replacing: nil, limit: 2),
              case let .ready(second) = surface.frame(in: &buffers, replacing: first, limit: 2) else { return XCTFail() }

        // Interleave distant paints, including tiles that straddle cell edges.
        for i in 0..<192 {
            let j = i * 37 % 192
            let rect = KafesRect(x: Int32(j % 16 * 32), y: Int32(j / 16 * 22), width: 5, height: 5)
            XCTAssertTrue(surface.write(region: rect, bgra: Data(repeating: UInt8(i + 1), count: 5 * 5 * 4)))
            for index in buffers.indices { buffers[index].invalidate(rect.cgRect) }
        }
        let dirty = buffers[0].dirty
        XCTAssertLessThanOrEqual(dirty.count, 128)
        XCTAssertLessThan(dirty.reduce(0) { $0 + $1.width * $1.height }, CGFloat(surface.width * surface.height) / 3)

        let step = ScrollMotion.Step(viewport: viewport, advance: 1, remaining: 2)
        guard case let .ready(intermediate) = surface.frame(in: &buffers, replacing: second, limit: 2, scroll: step)
        else { return XCTFail() }
        XCTAssertTrue(intermediate === first)
        XCTAssertEqual(buffers[0].dirty, [viewport])
        let corner = KafesRect(x: 512, y: 256, width: 1, height: 1)
        XCTAssertTrue(surface.write(region: corner, bgra: Data(repeating: 255, count: 4)))
        for index in buffers.indices { buffers[index].invalidate(corner.cgRect) }
        XCTAssertEqual(buffers[0].dirty, [viewport, corner.cgRect])

        // Both the spare and the intermediate image must return to the exact bitmap.
        var current = intermediate
        for index in [1, 0] {
            guard case let .ready(next) = surface.frame(in: &buffers, replacing: current, limit: 2) else {
                return XCTFail()
            }
            XCTAssertTrue(next === buffers[index].storage)
            XCTAssertTrue(buffers[index].dirty.isEmpty)
            assertPixels(next, match: surface)
            current = next
        }
    }

    private let viewport = CGRect(x: 3, y: 8, width: 64, height: 100)
    private let full = CGRect(x: 0, y: 0, width: 72, height: 116)

    private func scroll(_ distance: Int, origin: Int = 8) -> (WindowScroll, Data) {
        let top = origin + max(0, -distance)
        let height = 100 - abs(distance)
        let rect = KafesRect(x: 3, y: Int32(top), width: 64, height: UInt32(height))
        let rows = (0..<height).map { UInt16(top + $0 + distance) }
        return (WindowScroll(contentWidth: 72, contentHeight: 116, region: rect), rows.withUnsafeBytes { Data($0) })
    }

    func testMovingPaneEdgesNeverPullInPreviouslyFixedRows() throws {
        for direction in [1, -1] {
            var motion = ScrollMotion()
            motion.wheel(Int16(-direction), at: 0)
            let (first, rows) = scroll(14 * direction)
            motion.received(first, rows: rows, at: 0)
            _ = try XCTUnwrap(motion.step(at: 0.010))
            let shifted = 8 - 4 * direction
            let (second, nextRows) = scroll(direction, origin: shifted)
            motion.received(second, rows: nextRows, at: 0.011)
            let step = try XCTUnwrap(motion.step(at: 0.012))
            XCTAssertEqual(step.viewport, viewport.intersection(viewport.offsetBy(dx: 0, dy: CGFloat(shifted - 8))))
            XCTAssertGreaterThan(abs(step.remaining), 1)
        }
    }

    func testPresentationsJoinOutgoingAndNewRowsInBothDirections() throws {
        for distance in [14, -14] {
            let surface = try XCTUnwrap(WindowSurface(width: 72, height: 116))
            var front = try XCTUnwrap(surface.makeDisplayBuffer())
            var back = try XCTUnwrap(surface.makeDisplayBuffer())
            let all = KafesRect(x: 0, y: 0, width: 72, height: 116)
            func pixels(_ offset: Int, margin: UInt8) -> Data {
                var result = Data()
                for y in 0..<116 {
                    for x in 0..<72 {
                        let inside = (3..<67).contains(x) && (8..<108).contains(y)
                        result.append(contentsOf: [inside ? UInt8(60 + y + offset) : margin, UInt8(x), 0, 255])
                    }
                }
                return result
            }
            func read(_ buffer: IOSurface) -> Data {
                var data = Data()
                XCTAssertEqual(buffer.lock(options: .readOnly, seed: nil), 0)
                defer { _ = buffer.unlock(options: .readOnly, seed: nil) }
                for y in 0..<116 {
                    data.append(Data(bytes: buffer.baseAddress + y * buffer.bytesPerRow, count: 72 * 4))
                }
                return data
            }
            XCTAssertTrue(surface.write(region: all, bgra: pixels(0, margin: 0)))
            XCTAssertTrue(surface.copy(to: front, dirty: [full]))
            var motion = ScrollMotion()
            motion.wheel(Int16(-distance), at: 0)
            let (move, rows) = scroll(distance)
            var shown = 0
            var target = 0
            for time in [0.0, 0.016, 0.032, 0.048, 0.064, 0.083, 0.120] {
                if time == 0 || time == 0.032 {
                    target += distance
                    XCTAssertTrue(surface.scroll(move, rows: rows))
                    motion.received(move, rows: rows, at: time)
                    // Supply the exposed strip and update all four fixed margins.
                    XCTAssertTrue(surface.write(region: all, bgra: pixels(target, margin: 7)))
                }
                let step = motion.step(at: time)
                if let step {
                    XCTAssertEqual(step.viewport, viewport)
                    XCTAssertEqual(step.advance.signum(), distance.signum())
                    shown += step.advance
                    XCTAssertEqual(shown + step.remaining, target)
                } else {
                    XCTAssertEqual(time, 0.120)
                    shown = target
                }
                XCTAssertTrue(surface.copy(to: back, dirty: [full], scroll: step, previous: front))
                XCTAssertEqual(read(back), pixels(shown, margin: 7))
                XCTAssertEqual(surface.bgra(rows: 0..<116), pixels(target, margin: 7))
                swap(&front, &back)
            }
            XCTAssertFalse(motion.isMoving)
        }
    }

    func testOnlyRecentMatchingWheelMotionIsInterpolated() {
        var motion = ScrollMotion()
        let (move, rows) = scroll(14)
        motion.received(move, rows: rows, at: 0)
        XCTAssertFalse(motion.isMoving)
        motion.wheel(-1, at: 1)
        motion.received(move, rows: rows, at: 1.5)
        XCTAssertFalse(motion.isMoving)
        motion.wheel(-1, at: 2)
        motion.received(move, rows: rows, at: 2.01)
        motion.painted(CGRect(x: 3, y: 94, width: 64, height: 14))
        XCTAssertTrue(motion.isMoving)
        motion.wheel(1, at: 2.02)
        XCTAssertFalse(motion.isMoving)
        motion.received(move, rows: rows, at: 2.03)
        XCTAssertFalse(motion.isMoving)
        let (reverse, reverseRows) = scroll(-14)
        motion.received(reverse, rows: reverseRows, at: 2.04)
        XCTAssertTrue(motion.isMoving)
        motion.painted(full)
        XCTAssertFalse(motion.isMoving)
    }

    func testTiledPageReplacementCancelsMotionWithinOneRefresh() throws {
        let (move, rows) = scroll(14)
        var motion = ScrollMotion()
        motion.wheel(-32, at: 0)
        motion.received(move, rows: rows, at: 0)
        let tile = CGRect(x: 3, y: 8, width: 64, height: 25)
        motion.painted(tile)
        _ = try XCTUnwrap(motion.step(at: 0.01))
        motion.painted(tile)
        XCTAssertTrue(motion.isMoving)
        for row in 1...3 { motion.painted(tile.offsetBy(dx: 0, dy: CGFloat(row * 25))) }
        XCTAssertNil(motion.step(at: 0.02))
    }

    func testDisplayRefreshesBetweenBurstsAndLateRepliesSettleQuickly() throws {
        let (move, rows) = scroll(14)
        for rate in [60, 120] {
            var motion = ScrollMotion()
            var shown = 0
            for tick in 0..<rate {
                let now = Double(tick) / Double(rate)
                if tick.isMultiple(of: rate / 30) {
                    motion.wheel(-32, at: now)
                    motion.received(move, rows: rows, at: now)
                }
                let step = try XCTUnwrap(motion.step(at: now))
                XCTAssertGreaterThan(step.advance, 0)
                shown += step.advance
                XCTAssertEqual(shown + step.remaining, (tick / (rate / 30) + 1) * 14)
            }
            XCTAssertNil(motion.step(at: 1.055))
            motion.received(move, rows: rows, at: 1.06)
            XCTAssertTrue(motion.hasWork(at: 1.06))
            XCTAssertNil(motion.step(at: 1.08))
        }
    }

    func testSteadyScrollDoesNotJumpAtEachServerFrame() throws {
        // A 30 Hz Edge scroll on a 120 Hz display should keep moving through
        // the four refreshes between confirmations, including the boundary.
        let move = WindowScroll(contentWidth: 1200, contentHeight: 1800,
                                region: KafesRect(x: 0, y: 0, width: 1200, height: 1690))
        let rows = (110..<1800).map { UInt16($0) }.withUnsafeBytes { Data($0) }
        var motion = ScrollMotion()
        var advances: [Int] = []
        for tick in 0..<24 {
            let time = Double(tick) / 120
            if tick.isMultiple(of: 4) {
                motion.wheel(-32, at: time)
                motion.received(move, rows: rows, at: time)
            }
            let step = try XCTUnwrap(motion.step(at: time))
            advances.append(step.advance)
            XCTAssertEqual(advances.reduce(0, +) + step.remaining, (tick / 4 + 1) * 110)
        }
        XCTAssertGreaterThanOrEqual(advances[0], 10)
        let jumps = zip(advances, advances.dropFirst()).map { abs($1 - $0) }
        XCTAssertLessThanOrEqual(try XCTUnwrap(jumps.max()), 5)
        XCTAssertNil(motion.step(at: 0.251))
    }

    func testBusyDisplayBuffersAreNeverOverwrittenAndCancelShowsExactBitmap() throws {
        _ = NSApplication.shared
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let display = SurfaceView(frame: full)
        display.wantsLayer = true
        let surface = try XCTUnwrap(WindowSurface(width: 72, height: 116))
        display.surface = surface
        display.updateLayer()
        let first = try XCTUnwrap(display.layer?.contents as? IOSurface)
        let marker = KafesRect(x: 3, y: 22, width: 64, height: 1)
        XCTAssertTrue(surface.write(region: marker, bgra: Data(repeating: 255, count: 64 * 4)))
        display.surfaceChanged(in: marker)
        display.updateLayer()
        let second = try XCTUnwrap(display.layer?.contents as? IOSurface)
        first.incrementUseCount()
        second.incrementUseCount()
        defer { first.decrementUseCount(); second.decrementUseCount() }
        let (move, rows) = scroll(14)
        display.wheel(-32)
        XCTAssertTrue(surface.scroll(move, rows: rows))
        display.scrolled(move, rows: rows)
        display.updateLayer()
        let interim = try XCTUnwrap(display.layer?.contents as? IOSurface)
        XCTAssertFalse(interim === first || interim === second)
        display.cancelScroll()
        display.updateLayer()
        let snapshot = try XCTUnwrap(display.layer?.contents as! CGImage?)
        let bytes = try XCTUnwrap(snapshot.dataProvider?.data) as Data
        XCTAssertEqual(bytes[8 * snapshot.bytesPerRow + 3 * 4], 255)
    }

    func testThirdBufferStaysWhileFramesComeAndGoesOnceItIsQuiet() throws {
        _ = NSApplication.shared
        let display = SurfaceView(frame: full)
        display.wantsLayer = true
        let surface = try XCTUnwrap(WindowSurface(width: 72, height: 116))
        display.surface = surface
        let seen = NSHashTable<IOSurface>.weakObjects()
        func present(_ value: UInt8) throws -> IOSurface {
            let region = KafesRect(x: 0, y: 0, width: 1, height: 1)
            XCTAssertTrue(surface.write(region: region, bgra: Data(repeating: value, count: 4)))
            display.surfaceChanged(in: region)
            display.updateLayer()
            let image = try XCTUnwrap(display.layer?.contents as? IOSurface)
            seen.add(image)
            return image
        }
        try autoreleasepool {
            let first = try present(1), second = try present(2)
            first.incrementUseCount()
            second.incrementUseCount()
            let third = try present(3)
            first.decrementUseCount()
            second.decrementUseCount()
            for value in 4..<10 as Range<UInt8> {
                let next = try present(value)
                XCTAssertTrue(next === first || next === second || next === third)
            }
            XCTAssertEqual(seen.allObjects.count, 3)
        }
        wait(until: autoreleasepool { seen.allObjects.count } == 2)
        XCTAssertEqual(seen.allObjects.count, 2)
    }

    func testStationaryRefreshSkipsCopyButReplacementPaintCannotReuseOldRows() throws {
        _ = NSApplication.shared
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let display = SurfaceView(frame: full)
        display.wantsLayer = true
        let surface = try XCTUnwrap(WindowSurface(width: 72, height: 116))
        display.surface = surface
        display.updateLayer()
        func applyScroll(_ distance: Int) {
            let (move, rows) = scroll(distance)
            XCTAssertTrue(surface.scroll(move, rows: rows))
            display.scrolled(move, rows: rows)
        }
        func front() throws -> IOSurface {
            try XCTUnwrap(display.layer?.contents as? IOSurface)
        }
        display.wheel(-32)
        applyScroll(1)
        let now = CACurrentMediaTime()
        display.present(at: now)
        let initial = try front()
        display.present(at: now + 0.001)
        XCTAssertTrue(try front() === initial)

        // A correction still has to be presented, even without any travel.
        let caret = KafesRect(x: 0, y: 0, width: 1, height: 1)
        XCTAssertTrue(surface.write(region: caret, bgra: Data(repeating: 255, count: 4)))
        display.surfaceChanged(in: caret)
        display.present(at: now + 0.002)
        XCTAssertFalse(try front() === initial)

        let all = KafesRect(x: 0, y: 0, width: 72, height: 116)
        XCTAssertTrue(surface.write(region: all, bgra: Data(repeating: 255, count: 72 * 116 * 4)))
        display.surfaceChanged(in: all)
        applyScroll(14)
        display.updateLayer()
        let replacement = try front()
        XCTAssertEqual(replacement.lock(options: .readOnly, seed: nil), 0)
        defer { _ = replacement.unlock(options: .readOnly, seed: nil) }
        XCTAssertEqual(replacement.baseAddress.load(fromByteOffset: 8 * replacement.bytesPerRow + 12,
                                                    as: UInt8.self), 255)
    }
}
