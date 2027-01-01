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

    /// A page of `height` rows that Windows moves by `steps`, each with its time. Returns what each refresh moves.
    private func moves(_ steps: [(time: TimeInterval, pixels: Int)], height: Int = 1900, rate: Double = 60,
                       input: Int = -1, until end: TimeInterval = 3) -> (advances: [Int], remaining: [Int]) {
        var motion = ScrollMotion(), next = 0, advances: [Int] = [], remaining: [Int] = []
        motion.wheel(Int16(input), at: 0)
        for tick in 0..<Int(end * rate) {
            let time = Double(tick) / rate
            while next < steps.count, steps[next].time <= time {
                let pixels = steps[next].pixels, rows = height - abs(pixels), top = max(0, -pixels)
                let region = KafesRect(x: 0, y: Int32(top), width: 1200, height: UInt32(rows))
                motion.received(WindowScroll(contentWidth: 1200, contentHeight: height, region: region),
                                rows: (0..<rows).map { UInt16(top + $0 + pixels) }.withUnsafeBytes { Data($0) }, at: steps[next].time)
                next += 1
            }
            let step = motion.step(at: time)
            advances.append(step?.advance ?? (remaining.last ?? 0))
            remaining.append(step?.remaining ?? 0)
        }
        XCTAssertFalse(motion.isMoving)
        return (advances, remaining)
    }

    /// Edge on a PC, as it arrived at an iPhone: even steps, but several at once after a gap.
    private let bursts: [(time: TimeInterval, pixels: Int)] = [
        (0.10, 167), (0.24, 178), (0.27, 170), (0.30, 161), (0.31, 153), (0.35, 153), (0.36, 140), (0.361, 132), (0.37, 125),
        (0.40, 120), (0.44, 113), (0.45, 108), (0.54, 102), (0.543, 97), (0.545, 86), (0.546, 86), (0.547, 82), (0.59, 76), (0.62, 70),
    ]

    func testAPageMovesEvenlyWhileItsCopiesComeInBursts() throws {
        for (rate, most) in [(60.0, 41), (120, 11)] {
            for sign in [1, -1] {
                let (advances, remaining) = moves(bursts.map { ($0.time, $0.pixels * sign) }, rate: rate)
                XCTAssertEqual(advances.reduce(0, +), bursts.reduce(0) { $0 + $1.pixels } * sign, "it ends where Windows has it")
                XCTAssertEqual(remaining.last, 0)
                let changes = zip(advances, advances.dropFirst()).map { abs($1 - $0) }
                XCTAssertLessThanOrEqual(try XCTUnwrap(changes.max()), most, "\(rate) Hz")
                // It does not stop in a gap, or go past Windows and back.
                let moving = advances[Int(0.2 * rate)..<Int(0.6 * rate)]
                XCTAssertGreaterThan(try XCTUnwrap(moving.map { $0 * sign }.min()), 0)
                XCTAssertGreaterThanOrEqual(try XCTUnwrap(advances.map { $0 * sign }.min()), 0)
                XCTAssertGreaterThanOrEqual(try XCTUnwrap(remaining.map { $0 * sign }.min()), 0)
            }
        }
    }

    func testAPageThatTurnsOrStopsDoesNotJump() throws {
        func even(_ pixels: Int, from start: TimeInterval) -> [(time: TimeInterval, pixels: Int)] {
            (0..<8).map { index in (time: start + Double(index) / 30, pixels: pixels) }
        }
        let turn = even(150, from: 0.1) + even(-200, from: 0.4)
        // As at the end of the page.
        let stop = even(250, from: 0.1)
        // A page with pictures can take long to come.
        let late = [(time: 1.5, pixels: 700), (time: 1.6, pixels: 900)]
        for steps in [turn, stop, late] {
            let (advances, _) = moves(steps)
            XCTAssertEqual(advances.reduce(0, +), steps.reduce(0) { $0 + $1.pixels })
            XCTAssertLessThanOrEqual(try XCTUnwrap(zip(advances, advances.dropFirst()).map { abs($1 - $0) }.max()), 65)
        }
        // It does not go past the end and back.
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(moves(stop).advances.min()), 0)
    }

    private func receive(_ pixels: Int, by motion: inout ScrollMotion, at time: TimeInterval, height: Int = 1900) {
        let rows = height - abs(pixels), top = max(0, -pixels)
        motion.received(WindowScroll(contentWidth: 1200, contentHeight: height,
                                     region: KafesRect(x: 0, y: Int32(top), width: 1200, height: UInt32(rows))),
                        rows: (0..<rows).map { UInt16(top + $0 + pixels) }.withUnsafeBytes { Data($0) }, at: time)
    }

    /// Moves a finger up by 500 pixels within a tenth of a second. Windows answers after 0.2 seconds, if at all.
    private func swipe(_ motion: inout ScrollMotion, at start: TimeInterval, x: CGFloat = 600, sideways: Bool = false, rest: TimeInterval = 0,
                       answers: Bool) -> [(time: TimeInterval, page: Int, ahead: Int)] {
        var result: [(time: TimeInterval, page: Int, ahead: Int)] = [], page = 0, answered = 0
        motion.fingerDown(at: CGPoint(x: x, y: 1500), slop: 36, time: start)
        for tick in 1..<240 {
            let time = Double(tick) / 120
            if time > rest, time <= rest + 0.1 {
                let way = CGFloat((time - rest) * 5000)
                motion.fingerMoved(to: sideways ? CGPoint(x: x + way, y: 1500) : CGPoint(x: x, y: 1500 - way), time: start + time)
            }
            if time > rest + 0.1, time <= rest + 0.109 { motion.fingerUp(time: start + time) }
            if answers, time > 0.2, answered < 8, tick % 4 == 0 {
                receive(120, by: &motion, at: start + time)
                answered += 1
            }
            let step = motion.step(at: start + time)
            page = 120 * answered - (step?.remaining ?? 0)
            result.append((time, page, -(step?.remaining ?? 0)))
        }
        XCTAssertFalse(motion.isMoving)
        return result
    }

    func testAPageGoesAlongWithTheNextFinger() throws {
        var motion = ScrollMotion()
        let first = swipe(&motion, at: 0, answers: true)
        XCTAssertEqual(first.first { $0.page > 0 }.map { $0.time > 0.2 }, true, "nobody knows yet what the finger does")
        let next = swipe(&motion, at: 10, answers: true)
        // The finger is 5 pixels per millisecond fast, and Windows answers only later.
        for moment in next where moment.time > 0.03 && moment.time <= 0.1 {
            XCTAssertEqual(Double(moment.page), moment.time * 5000 - 36, accuracy: 110)
        }
        XCTAssertTrue(zip(next, next.dropFirst()).allSatisfy { $0.page <= $1.page }, "it never goes back")
        XCTAssertEqual(next.last?.page, 960)
        XCTAssertLessThan(try XCTUnwrap(next.map(\.ahead).max()), 1900 * 4 / 10)
        let pages = next.map(\.page), speeds = zip(pages, pages.dropFirst()).map { $1 - $0 }
        XCTAssertLessThan(try XCTUnwrap(zip(speeds, speeds.dropFirst()).map { abs($1 - $0) }.max()), 25)
    }

    func testAPageThatWindowsDoesNotScrollGoesBackOnce() throws {
        var motion = ScrollMotion()
        _ = swipe(&motion, at: 0, answers: true)
        let end = swipe(&motion, at: 10, answers: false)
        XCTAssertGreaterThan(try XCTUnwrap(end.map(\.page).max()), 20)
        XCTAssertEqual(end.last?.page, 0)
        XCTAssertTrue(swipe(&motion, at: 20, answers: false).allSatisfy { $0.page == 0 })
        _ = swipe(&motion, at: 30, answers: true)
        XCTAssertLessThan(try XCTUnwrap(swipe(&motion, at: 40, answers: true).first { $0.page >= 12 }).time, 0.06)
    }

    func testOtherFingersDoNotMoveThePage() {
        var motion = ScrollMotion()
        _ = swipe(&motion, at: 0, answers: true)
        XCTAssertTrue(swipe(&motion, at: 10, sideways: true, answers: false).allSatisfy { $0.page == 0 })
        XCTAssertTrue(swipe(&motion, at: 20, rest: 0.6, answers: false).allSatisfy { $0.page == 0 }, "it selects something")
        XCTAssertTrue(swipe(&motion, at: 30, x: 1210, answers: false).allSatisfy { $0.page == 0 }, "it is next to the page")
    }

    /// Windows can move a part of a page, and send the rest as pixels.
    func testAPageMovesOnWithACopyOfAPartOfIt() {
        var motion = ScrollMotion()
        motion.wheel(-1, at: 0)
        func receive(_ pixels: Int, x: Int32 = 0, width: UInt32 = 1200, rows: Int, at time: TimeInterval) {
            let region = KafesRect(x: x, y: 100, width: width, height: UInt32(rows))
            motion.received(WindowScroll(contentWidth: 1200, contentHeight: 1900, region: region),
                            rows: (0..<rows).map { UInt16(100 + $0 + pixels) }.withUnsafeBytes { Data($0) }, at: time)
        }
        receive(100, rows: 1600, at: 0)
        receive(150, rows: 400, at: 0.01)
        receive(200, width: 400, rows: 1300, at: 0.02)
        receive(70, x: 1180, width: 20, rows: 900, at: 0.02) // The scroll bar.
        let step = motion.step(at: 0.03)
        XCTAssertEqual(step.map { $0.advance + $0.remaining }, 450)
    }

    func testPanesThatScrollTogetherDoNotAddUp() {
        var motion = ScrollMotion()
        motion.wheel(-1, at: 0)
        for x in [0, 600] as [Int32] {
            motion.received(WindowScroll(contentWidth: 1200, contentHeight: 1900, region: KafesRect(x: x, y: 0, width: 590, height: 1800)),
                            rows: (0..<1800).map { UInt16($0 + 100) }.withUnsafeBytes { Data($0) }, at: 0)
        }
        let step = motion.step(at: 0.01)
        XCTAssertEqual(step.map { $0.advance + $0.remaining }, 100)
        XCTAssertEqual(step?.viewport.maxX, 590)
    }

    func testOnlyAPageThatTheUserMovesGlides() {
        let (move, rows) = scroll(14)
        var motion = ScrollMotion()
        motion.received(move, rows: rows, at: 0)
        XCTAssertFalse(motion.isMoving)
        motion.wheel(-1, at: 1)
        motion.received(move, rows: rows, at: 4.5)
        XCTAssertFalse(motion.isMoving, "something else moved long after")
        motion.wheel(-1, at: 5)
        // A scroll bar, which Windows can move first.
        let part = WindowScroll(contentWidth: move.contentWidth, contentHeight: move.contentHeight, region: KafesRect(x: 5, y: 60, width: 4, height: 20))
        let partRows = (58..<78).map { UInt16($0) }.withUnsafeBytes { Data($0) }
        motion.received(part, rows: partRows, at: 5.1)
        XCTAssertFalse(motion.isMoving)
        motion.received(move, rows: rows, at: 5.1)
        motion.received(part, rows: partRows, at: 5.1)
        let step = motion.step(at: 5.11)
        XCTAssertEqual(step.map { $0.advance + $0.remaining }, 14, "only the page moves")
        XCTAssertTrue(motion.hasWork(at: 5.2))
        XCTAssertFalse(motion.hasWork(at: 7))
    }

    /// Each row on the screen is the right one, or has the color of the page where nobody has its pixels yet.
    func testPresentationsShowTheRowsOfThePageAtItsPlace() throws {
        let surface = try XCTUnwrap(WindowSurface(width: 72, height: 116))
        var front = try XCTUnwrap(surface.makeDisplayBuffer()), back = try XCTUnwrap(surface.makeDisplayBuffer())
        let all = KafesRect(x: 0, y: 0, width: 72, height: 116), blank: UInt32 = 0xffff_ffff
        // A third of each row tells which it is.
        func pixel(_ x: Int, _ y: Int, _ offset: Int, _ margin: UInt32) -> UInt32 {
            guard (3..<67).contains(x), (8..<108).contains(y) else { return margin }
            return x < 25 ? 0xff00_0000 | UInt32(1000 + y + offset) : blank
        }
        func page(_ offset: Int, _ margin: UInt32) -> Data {
            (0..<116).flatMap { y in (0..<72).map { pixel($0, y, offset, margin) } }.withUnsafeBytes { Data($0) }
        }
        XCTAssertTrue(surface.write(region: all, bgra: page(0, 0xff00_0000)))
        XCTAssertTrue(surface.copy(to: front, dirty: [full]))
        var motion = ScrollMotion(), target = 0, shown = 0, filled = 0
        motion.wheel(-1, at: 0)
        for tick in 0..<200 {
            let time = Double(tick) / 60, margin = 0xff00_0000 | UInt32(tick)
            // Down, and then up before the page is there.
            let distance = tick < 12 && tick % 2 == 0 ? 9 : (14..<20).contains(tick) ? -11 : 0
            if distance != 0 {
                let (move, rows) = scroll(distance)
                XCTAssertTrue(surface.scroll(move, rows: rows))
                motion.received(move, rows: rows, at: time)
                target += distance
            }
            XCTAssertTrue(surface.write(region: all, bgra: page(target, margin)))
            let step = motion.step(at: time)
            shown = target - (step?.remaining ?? 0)
            XCTAssertTrue(surface.copy(to: back, dirty: [full], scroll: step, previous: front))
            XCTAssertEqual(back.lock(options: .readOnly, seed: nil), 0)
            for y in 0..<116 {
                let row = back.baseAddress + y * back.bytesPerRow
                let first = row.load(fromByteOffset: 12, as: UInt32.self)
                XCTAssertEqual(row.load(as: UInt32.self), margin)
                let inBitmap = (8..<108).contains(y - (step?.remaining ?? 0))
                if first == blank, !inBitmap { filled += 1 } else { XCTAssertEqual(first, pixel(3, y, shown, margin), "row \(y) at \(tick)") }
                XCTAssertEqual(row.load(fromByteOffset: 50 * 4, as: UInt32.self), pixel(50, y, shown, margin))
            }
            _ = back.unlock(options: .readOnly, seed: nil)
            swap(&front, &back)
        }
        XCTAssertFalse(motion.isMoving)
        XCTAssertEqual(shown, target)
        XCTAssertGreaterThan(filled, 0)
    }

    /// Large enough for the GPU, with columns that scroll apart.
    func testTheGPUCopiesTheSamePixelsAsTheCPU() throws {
        guard let renderer = PictureRenderer.shared else { throw XCTSkip("No GPU") }
        defer { PictureRenderer.isInBackground = false }
        let width = 1400, height = 1100, all = CGRect(x: 0, y: 0, width: width, height: height)
        let surface = try XCTUnwrap(WindowSurface(width: width, height: height))
        var seed: UInt64 = 7
        func random(_ range: Range<Int>) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return range.lowerBound + Int(seed >> 33) % range.count
        }
        func paint(_ region: KafesRect) {
            let pixels = (0..<Int(region.width * region.height)).map { _ in UInt32(random(0..<1 << 24)) | 0xff00_0000 }
            XCTAssertTrue(surface.write(region: region, bgra: pixels.withUnsafeBytes { Data($0) }))
        }
        func bytes(_ image: IOSurface) -> Data {
            XCTAssertEqual(image.lock(options: .readOnly, seed: nil), 0)
            defer { _ = image.unlock(options: .readOnly, seed: nil) }
            return (0..<height).reduce(into: Data()) { $0.append(Data(bytes: image.baseAddress + $1 * image.bytesPerRow, count: width * 4)) }
        }
        paint(KafesRect(x: 0, y: 0, width: UInt32(width), height: UInt32(height)))
        var front = try XCTUnwrap(surface.makeDisplayBuffer())
        XCTAssertTrue(surface.copy(to: front, dirty: [all]))
        XCTAssertTrue(renderer === PictureRenderer.current)
        for _ in 0..<12 {
            let left = random(0..<200), top = random(0..<60), offset = random(1..<90) * (random(0..<2) == 0 ? 1 : -1)
            let region = KafesRect(x: Int32(left), y: Int32(top + max(0, -offset)),
                                   width: UInt32(width - left - random(0..<100)), height: UInt32(height - 200))
            let rows = (0..<Int(region.height)).map { UInt16(Int(region.y) + $0 + offset) }
            XCTAssertTrue(surface.scroll(WindowScroll(contentWidth: width, contentHeight: height, region: region),
                                         rows: rows.withUnsafeBytes { Data($0) }))
            paint(KafesRect(x: Int32(random(0..<900)), y: Int32(random(0..<900)), width: 300, height: 90))
            // In turn with what the front lacks, and without.
            let page = CGRect(x: left, y: 60, width: width - left - 100, height: height - 120)
            let step = ScrollMotion.Step(viewport: page, advance: random(0..<40), remaining: random(-80..<80))
            var images: [IOSurface] = []
            for isInBackground in [false, true] {
                PictureRenderer.isInBackground = isInBackground
                let image = try XCTUnwrap(surface.makeDisplayBuffer())
                XCTAssertTrue(surface.copy(to: image, dirty: [all], scroll: step, previous: front))
                images.append(image)
            }
            PictureRenderer.isInBackground = false
            XCTAssertEqual(bytes(images[0]), bytes(images[1]))
            front = images[0]
        }
    }

    /// The rest of a page that only a part of has moved so far is in another place on the screen.
    func testAPageThatGrowsTakesNoRowsThatHaveNotMoved() throws {
        let surface = try XCTUnwrap(WindowSurface(width: 72, height: 116))
        let front = try XCTUnwrap(surface.makeDisplayBuffer()), back = try XCTUnwrap(surface.makeDisplayBuffer())
        func fill(_ value: UInt32) {
            let pixels = [UInt32](repeating: value, count: 72 * 116)
            XCTAssertTrue(surface.write(region: KafesRect(x: 0, y: 0, width: 72, height: 116), bgra: pixels.withUnsafeBytes { Data($0) }))
        }
        fill(0xff00_0001)
        XCTAssertTrue(surface.copy(to: front, dirty: [full]))
        fill(0xff00_0002)
        let page = CGRect(x: 3, y: 8, width: 64, height: 100)
        for (shown, strip) in [(nil as CGRect?, UInt32(0xff00_0001)), (CGRect(x: 3, y: 8, width: 64, height: 50), 0xff00_0002)] {
            let step = ScrollMotion.Step(viewport: page, advance: 1, remaining: -7, shown: shown)
            XCTAssertTrue(surface.copy(to: back, dirty: [full], scroll: step, previous: front))
            XCTAssertEqual(back.lock(options: .readOnly, seed: nil), 0)
            XCTAssertEqual((back.baseAddress + 103 * back.bytesPerRow + 12).load(as: UInt32.self), strip)
            _ = back.unlock(options: .readOnly, seed: nil)
        }
    }

    func testAPageThatGrowsWhileAllBuffersAreBusyTakesNoRowsThatHaveNotMoved() throws {
        let surface = try XCTUnwrap(WindowSurface(width: 72, height: 116))
        func fill(_ value: UInt32) {
            let pixels = [UInt32](repeating: value, count: 72 * 116)
            XCTAssertTrue(surface.write(region: KafesRect(x: 0, y: 0, width: 72, height: 116), bgra: pixels.withUnsafeBytes { Data($0) }))
        }
        var front: IOSurface?, held: [IOSurface] = []
        let frames = SurfaceFrames { front }
        var time = CACurrentMediaTime()
        func present() -> Bool {
            time += 1.0 / 120
            guard case let .ready(image) = frames.next(of: surface, at: time) else { return false }
            front = image
            return true
        }
        func scrollUp(_ region: KafesRect) {
            let rows = (0..<Int(region.height)).map { UInt16(Int(region.y) + $0 - 14) }.withUnsafeBytes { Data($0) }
            let move = WindowScroll(contentWidth: 72, contentHeight: 116, region: region)
            XCTAssertTrue(surface.scroll(move, rows: rows))
            frames.scrolled(move, rows: rows)
        }
        fill(0xff00_0001)
        XCTAssertTrue(present())
        frames.wheel(1)
        scrollUp(KafesRect(x: 3, y: 22, width: 64, height: 40))
        // The compositor takes each buffer until there is no other.
        for _ in 0..<3 where present() { if let front { front.incrementUseCount(); held.append(front) } }
        fill(0xff00_0002)
        frames.painted(KafesRect(x: 0, y: 0, width: 72, height: 116))
        scrollUp(KafesRect(x: 3, y: 22, width: 64, height: 86))
        XCTAssertFalse(present())
        held.dropLast().forEach { $0.decrementUseCount() }
        XCTAssertTrue(present())
        held.last?.decrementUseCount()
        let image = try XCTUnwrap(front)
        XCTAssertEqual(image.lock(options: .readOnly, seed: nil), 0)
        defer { _ = image.unlock(options: .readOnly, seed: nil) }
        // Below what moved before. It has the new color, from Windows or as the color of the page.
        for y in 76..<108 { XCTAssertEqual((image.baseAddress + y * image.bytesPerRow + 12).load(as: UInt32.self), 0xff00_0002, "row \(y)") }
    }

    func testAScrollDoesNotStartFromACanceledOne() throws {
        let surface = try XCTUnwrap(WindowSurface(width: 72, height: 116))
        var front: IOSurface?
        let frames = SurfaceFrames { front }
        func present() {
            if case let .ready(image) = frames.next(of: surface, at: CACurrentMediaTime()) { front = image }
        }
        func scrollPage() {
            let (move, rows) = scroll(14)
            frames.wheel(-1)
            XCTAssertTrue(surface.scroll(move, rows: rows))
            frames.scrolled(move, rows: rows)
        }
        present()
        scrollPage()
        present()
        XCTAssertTrue(frames.isMoving)
        frames.cancelScroll()
        scrollPage()
        XCTAssertFalse(frames.isMoving, "the page on the screen is still between two places")
        present()
        scrollPage()
        XCTAssertTrue(frames.isMoving)

        // Also if the first step never got to the screen.
        frames.cancelScroll()
        present()
        var held: [IOSurface] = []
        defer { held.forEach { $0.decrementUseCount() } }
        for _ in 0..<3 {
            guard let image = front else { break }
            image.incrementUseCount()
            held.append(image)
            frames.painted(KafesRect(x: 0, y: 0, width: 1, height: 1))
            present()
        }
        scrollPage()
        guard case .busy = frames.next(of: surface, at: CACurrentMediaTime()) else { return XCTFail("a buffer is free") }
        frames.cancelScroll()
        scrollPage()
        XCTAssertFalse(frames.isMoving)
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

    func testStationaryRefreshSkipsCopyAndAReplacementPaintEndsExact() throws {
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
        for tick in 0..<120 { display.present(at: now + 0.003 + Double(tick) / 60) }
        let replacement = try front()
        XCTAssertEqual(replacement.lock(options: .readOnly, seed: nil), 0)
        defer { _ = replacement.unlock(options: .readOnly, seed: nil) }
        XCTAssertEqual(replacement.baseAddress.load(fromByteOffset: 8 * replacement.bytesPerRow + 12,
                                                    as: UInt8.self), 255)
    }
}
