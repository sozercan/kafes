import CKafes
import CoreVideo
import IOSurface
import XCTest

@testable import Kafes

final class WindowPictureTests: XCTestCase {
    private struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 29)
        }
    }

    static func buffer(width: Int, height: Int, seed: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &buffer)
        let pixels = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        for plane in 0..<2 {
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pixels, plane)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, plane)
            for y in 0..<CVPixelBufferGetHeightOfPlane(pixels, plane) {
                for x in 0..<stride { base[y * stride + x] = UInt8(truncatingIfNeeded: (x * 37 + y * 11) * (seed * 2 + 1) + plane * 90 + seed) }
            }
        }
        return pixels
    }

    static func picture(_ buffer: CVPixelBuffer, mapped: (Int, Int), isOpaque: Bool = false) throws -> WindowPicture {
        try XCTUnwrap(WindowPicture(.decoded(buffer), mappedWidth: mapped.0, mappedHeight: mapped.1, isOpaque: isOpaque))
    }

    /// MS-RDPEGFX 3.3.8.3.1 with the rounding of IronRDP, and rounded division by 255.
    private func color(_ buffer: CVPixelBuffer, _ x: Int, _ y: Int, alpha: Int) -> [UInt8] {
        let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
        let l = 256 * Int(luma[y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) + x])
        let at = y / 2 * CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) + x / 2 * 2
        let u = Int(chroma[at]) - 128, v = Int(chroma[at + 1]) - 128
        let bgr = [l + 475 * u, l - 48 * u - 120 * v, l + 403 * v].map { min(max($0 >> 8, 0), 255) }
        return bgr.map { UInt8((2 * $0 * alpha + 255) / 510) } + [UInt8(alpha)]
    }

    private func bytes(_ image: IOSurface, width: Int, height: Int) -> [UInt8] {
        image.lock(options: .readOnly, seed: nil)
        defer { image.unlock(options: .readOnly, seed: nil) }
        return (0..<height).flatMap { y in
            UnsafeRawBufferPointer(start: image.baseAddress + y * image.bytesPerRow, count: width * 4)
        }
    }

    /// A window with everything that can draw to it, against a plain array of its pixels.
    func testPicturesPaintsAndScrollsMatchPaintingEachPixel() throws {
        try XCTSkipIf(PictureRenderer.shared == nil, "No GPU")
        let width = 90, height = 70, mapped = (width: 86, height: 67)
        var random = Random(state: 7)
        let buffers = try (0..<6).map { try Self.buffer(width: 96, height: 80, seed: $0) }
        buffers.forEach { CVPixelBufferLockBaseAddress($0, .readOnly) }
        defer { buffers.forEach { CVPixelBufferUnlockBaseAddress($0, .readOnly) } }
        func rect(within: CGRect = CGRect(x: 0, y: 0, width: 90, height: 70)) -> KafesRect {
            let x = Int.random(in: 0..<Int(within.width), using: &random), y = Int.random(in: 0..<Int(within.height), using: &random)
            return KafesRect(x: Int32(x), y: Int32(y), width: UInt32(Int.random(in: 1...(Int(within.width) - x), using: &random)),
                             height: UInt32(Int.random(in: 1...(Int(within.height) - y), using: &random)))
        }
        for round in 0..<30 {
            let surface = try XCTUnwrap(WindowSurface(width: width, height: height))
            var expected = [UInt8](repeating: 0, count: width * height * 4)
            var display: [WindowSurface.Buffer] = []
            var front: IOSurface?
            for step in 0..<40 {
                switch step == 0 ? 9 : Int.random(in: 0..<10, using: &random) {
                case 0..<4:
                    let buffer = buffers.randomElement(using: &random)!, isOpaque = Bool.random(using: &random)
                    // Side by side, so that they do not overlap.
                    let split = CGFloat(Int.random(in: 1..<width, using: &random)), all = CGRect(x: 0, y: 0, width: width, height: height)
                    var regions = [rect().cgRect.intersection(all.divided(atDistance: split, from: .minXEdge).slice),
                                   rect().cgRect.intersection(all.divided(atDistance: split, from: .minXEdge).remainder)]
                    regions.removeAll(where: \.isEmpty)
                    guard !regions.isEmpty else { continue }
                    let picture = try Self.picture(buffer, mapped: mapped, isOpaque: isOpaque)
                    XCTAssertTrue(surface.show(picture, in: regions))
                    for region in regions {
                        for y in Int(region.minY)..<Int(region.maxY) {
                            for x in Int(region.minX)..<Int(region.maxX) {
                                let at = (y * width + x) * 4
                                let alpha = isOpaque ? 255 : Int(expected[at + 3])
                                expected.replaceSubrange(at..<(at + 4), with: color(buffer, x * mapped.width / width, y * mapped.height / height, alpha: alpha))
                            }
                        }
                        for index in display.indices { display[index].invalidate(region) }
                    }
                case 4..<6:
                    let distance = Int.random(in: 1...12, using: &random) * (Bool.random(using: &random) ? 1 : -1)
                    let left = Int.random(in: 0..<20, using: &random), columns = Int.random(in: 1...(width - left), using: &random)
                    let count = Int.random(in: 1...(height - abs(distance)), using: &random)
                    let top = max(0, -distance) + Int.random(in: 0...(height - abs(distance) - count), using: &random)
                    let region = KafesRect(x: Int32(left), y: Int32(top), width: UInt32(columns), height: UInt32(count))
                    let rows = (0..<count).map { UInt16(top + $0 + distance) }
                    XCTAssertTrue(surface.scroll(WindowScroll(contentWidth: width, contentHeight: height, region: region),
                                                 rows: rows.withUnsafeBytes { Data($0) }))
                    let old = expected
                    for (index, row) in rows.enumerated() {
                        let to = ((top + index) * width + left) * 4, from = (Int(row) * width + left) * 4
                        expected.replaceSubrange(to..<(to + columns * 4), with: old[from..<(from + columns * 4)])
                    }
                    for index in display.indices { display[index].invalidate(region.cgRect) }
                case 6:
                    XCTAssertEqual(Array(surface.bgra(rows: 0..<height)), expected, "round \(round), step \(step)")
                default:
                    let region = step == 0 ? KafesRect(x: 0, y: 0, width: UInt32(width), height: UInt32(height)) : rect()
                    let w = Int(region.width), h = Int(region.height)
                    let pixels = (0..<(w * h)).flatMap { index -> [UInt8] in
                        let alpha = UInt8(truncatingIfNeeded: index * 7 + step * 31 | (index & 3 == 0 ? 0 : 255))
                        return [alpha / 2, alpha / 3, alpha, alpha]
                    }
                    XCTAssertTrue(surface.write(region: region, bgra: Data(pixels)))
                    for y in 0..<h {
                        let at = ((Int(region.y) + y) * width + Int(region.x)) * 4
                        expected.replaceSubrange(at..<(at + w * 4), with: pixels[(y * w * 4)..<((y + 1) * w * 4)])
                    }
                    for index in display.indices { display[index].invalidate(region.cgRect) }
                }
                guard Bool.random(using: &random) else { continue }
                guard case let .ready(image) = surface.frame(in: &display, replacing: front, limit: 3) else { return XCTFail() }
                front = image
                guard bytes(image, width: width, height: height) == expected else {
                    return XCTFail("Wrong pixels in round \(round) after step \(step)")
                }
            }
            XCTAssertEqual(Array(surface.bgra(rows: 0..<height)), expected)
        }
    }

    func testTheCPUConvertsLikeTheGPU() throws {
        try XCTSkipIf(PictureRenderer.shared == nil, "No GPU")
        let buffer = try Self.buffer(width: 64, height: 48, seed: 3)
        for isOpaque in [false, true] {
            let picture = try Self.picture(buffer, mapped: (61, 45), isOpaque: isOpaque)
            let surface = try XCTUnwrap(WindowSurface(width: 67, height: 50))
            let base = (0..<(67 * 50)).flatMap { index -> [UInt8] in [0, 0, 0, UInt8(truncatingIfNeeded: index * 5)] }
            XCTAssertTrue(surface.write(region: KafesRect(x: 0, y: 0, width: 67, height: 50), bgra: Data(base)))
            let region = CGRect(x: 5, y: 3, width: 57, height: 44)
            XCTAssertTrue(surface.show(picture, in: [region]))
            var converted = base
            converted.withUnsafeMutableBytes {
                picture.convert(region, contentWidth: 67, contentHeight: 50, into: $0.baseAddress!, stride: 67 * 4)
            }
            XCTAssertEqual(Array(surface.bgra(rows: 0..<50)), converted)
        }
    }

    func testScalingFindsTheSameSampleAsADivision() {
        func check(_ mapped: Int, _ content: Int) {
            let scale = PictureRenderer.Scale(mapped: mapped, content: content)
            for position in 0..<content where scale(UInt32(position)) != UInt32(position * mapped / content) {
                return XCTFail("\(position) * \(mapped) / \(content)")
            }
        }
        for (mapped, content) in [(2078, 2112), (2115, 2176), (1, 1), (65535, 1), (1, 65535), (65535, 65534), (65534, 65535), (65535, 65535)] {
            check(mapped, content)
        }
        var random = Random(state: 3)
        for _ in 0..<2000 { check(Int.random(in: 1...65535, using: &random), Int.random(in: 1...4096, using: &random)) }
    }

    func testAPictureWithPaddedRowsKeepsItsPixelsInSharedMemory() throws {
        guard let renderer = PictureRenderer.shared else { throw XCTSkip("No GPU") }
        // Decoders use several of these.
        for (width, height, alignment) in [(96, 80, 16), (98, 50, 64), (100, 62, 256), (640, 360, 1)] {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, [
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferBytesPerRowAlignmentKey: alignment,
            ] as CFDictionary, &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            for plane in 0..<2 {
                let base = CVPixelBufferGetBaseAddressOfPlane(pixels, plane)!.assumingMemoryBound(to: UInt8.self)
                let count = CVPixelBufferGetBytesPerRowOfPlane(pixels, plane) * CVPixelBufferGetHeightOfPlane(pixels, plane)
                for index in 0..<count { base[index] = UInt8(truncatingIfNeeded: index &* 7 &+ index / 251 &+ plane) }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            let memory = try XCTUnwrap(renderer.device.makeBuffer(length: PictureMemory.capacity, options: .storageModeShared))
            let (commands, layout) = try XCTUnwrap(renderer.copy(Self.picture(pixels, mapped: (width, height)), into: memory))
            commands.waitUntilCompleted()
            XCTAssertTrue(layout.fits(PictureMemory.capacity))
            // Other rows mean that it took the way between textures, which works too but costs more.
            XCTAssertEqual(layout.stride, CVPixelBufferGetBytesPerRowOfPlane(pixels, 0))
            CVPixelBufferLockBaseAddress(pixels, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
            for (plane, offset) in [(0, 0), (1, layout.chromaOffset)] {
                for row in 0..<CVPixelBufferGetHeightOfPlane(pixels, plane) {
                    let from = CVPixelBufferGetBaseAddressOfPlane(pixels, plane)! + row * CVPixelBufferGetBytesPerRowOfPlane(pixels, plane)
                    XCTAssertEqual(memcmp(from, memory.contents() + offset + row * layout.stride, (width + 1) / 2 * 2), 0, "\(width) \(plane) \(row)")
                }
            }
        }
    }

    func testPicturesOutsideOfTheWindowAreRefused() throws {
        let surface = try XCTUnwrap(WindowSurface(width: 40, height: 30))
        let picture = try Self.picture(Self.buffer(width: 48, height: 32, seed: 1), mapped: (40, 30))
        for region in [CGRect(x: -1, y: 0, width: 5, height: 5), CGRect(x: 36, y: 0, width: 5, height: 5), .zero] {
            XCTAssertFalse(surface.show(picture, in: [region]))
        }
        XCTAssertFalse(surface.show(picture, in: []))
        XCTAssertNil(WindowPicture(picture.planes, mappedWidth: 0, mappedHeight: 32, isOpaque: true))
        XCTAssertNil(WindowPicture(picture.planes, mappedWidth: 70000, mappedHeight: 32, isOpaque: true))
    }

    func testAPictureCanBeSmallerThanTheWindow() throws {
        let buffer = try Self.buffer(width: 48, height: 32, seed: 1)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let picture = try Self.picture(buffer, mapped: (100, 60), isOpaque: true)
        let surface = try XCTUnwrap(WindowSurface(width: 200, height: 120))
        XCTAssertFalse(surface.show(picture, in: [CGRect(x: 0, y: 0, width: 97, height: 64)]), "It has no such column")
        XCTAssertFalse(surface.show(picture, in: [CGRect(x: 0, y: 0, width: 96, height: 65)]), "It has no such row")
        XCTAssertTrue(surface.show(picture, in: [CGRect(x: 0, y: 0, width: 96, height: 64)]))
        let shown = Array(surface.bgra(rows: 0..<120))
        for (x, y) in [(0, 0), (95, 63), (41, 20)] {
            let at = (y * 200 + x) * 4
            XCTAssertEqual(Array(shown[at..<(at + 4)]), color(buffer, x / 2, y / 2, alpha: 255))
        }
    }

    func testAWindowThatPaintedPicturesIsFreedWhenItCloses() throws {
        try XCTSkipIf(PictureRenderer.shared == nil, "No GPU")
        weak var bitmap: IOSurface?
        weak var display: IOSurface?
        try autoreleasepool {
            let surface = try XCTUnwrap(WindowSurface(width: 40, height: 30))
            var buffers: [WindowSurface.Buffer] = []
            let picture = try Self.picture(Self.buffer(width: 48, height: 32, seed: 1), mapped: (40, 30))
            XCTAssertTrue(surface.show(picture, in: [CGRect(x: 0, y: 0, width: 40, height: 30)]))
            guard case let .ready(image) = surface.frame(in: &buffers, replacing: nil, limit: 3) else { return XCTFail("No frame") }
            display = image
            bitmap = surface.storage
        }
        wait(until: display == nil && bitmap == nil)
        XCTAssertNil(display)
        XCTAssertNil(bitmap)
    }

    func testUncoveredPicturesAreReleased() throws {
        try XCTSkipIf(PictureRenderer.shared == nil, "The CPU converts them at once")
        let surface = try XCTUnwrap(WindowSurface(width: 40, height: 30))
        weak var first: WindowPicture?
        try autoreleasepool {
            let picture = try Self.picture(Self.buffer(width: 48, height: 32, seed: 1), mapped: (40, 30))
            first = picture
            XCTAssertTrue(surface.show(picture, in: [CGRect(x: 2, y: 2, width: 30, height: 20)]))
        }
        XCTAssertNotNil(first)
        try autoreleasepool {
            let next = try Self.picture(Self.buffer(width: 48, height: 32, seed: 2), mapped: (40, 30))
            XCTAssertTrue(surface.show(next, in: [CGRect(x: 0, y: 0, width: 40, height: 30)]))
        }
        XCTAssertNil(first)
    }
}

@MainActor
final class SharedPictureTests: XCTestCase {
    private func update(seed: Int) throws -> PictureUpdate {
        let picture = try WindowPictureTests.picture(WindowPictureTests.buffer(width: 640, height: 360, seed: seed), mapped: (640, 360), isOpaque: true)
        return PictureUpdate(picture, regions: [KafesRect(x: 0, y: 0, width: 640, height: 360)])
    }

    private func pixels(_ picture: WindowPicture?) throws -> Data {
        let surface = try XCTUnwrap(WindowSurface(width: 640, height: 360))
        XCTAssertTrue(surface.show(try XCTUnwrap(picture), in: [CGRect(x: 0, y: 0, width: 640, height: 360)]))
        return surface.bgra(rows: 0..<360)
    }

    private func send(_ update: PictureUpdate, on channel: DockChannel<DockRequest>) throws {
        var update = update
        let copy = try XCTUnwrap(channel.pictures.copy(try XCTUnwrap(update.picture)))
        update.slot = copy.slot
        update.layout = copy.layout
        update.copy = copy
        update.picture = nil
        channel.send(.display(.windowPicture(id: 7, contentWidth: 640, contentHeight: 360, update)))
    }

    func testADockAppGetsEachPictureAndGivesItsMemoryBack() throws {
        try XCTSkipIf(PictureRenderer.shared == nil, "No GPU")
        let (kafes, app) = try dockChannels()
        defer { kafes.close(); app.close() }
        var received: [PictureUpdate] = []
        app.onMessage = { if case let .windowPicture(_, _, _, update) = $0.update { received.append(update) } }
        app.start()
        kafes.start()

        // One that something newer replaced never arrives, and the first slot can come after the second.
        var replaced = kafes.pictures.copy(try XCTUnwrap(update(seed: 40).picture))
        XCTAssertEqual(replaced?.slot, 0)
        for seed in 0..<20 {
            if seed == 3 { replaced = nil }
            let sent = try update(seed: seed)
            wait(until: { kafes.pictures.copy(sent.picture!) != nil }())
            try send(sent, on: kafes)
            wait(until: !received.isEmpty)
            let arrived = try XCTUnwrap(received.popLast())
            XCTAssertTrue(received.isEmpty)
            XCTAssertEqual(try pixels(arrived.picture), try pixels(sent.picture), "picture \(seed)")
        }
        XCTAssertNil(replaced)
    }

    func testAPictureOnScreenKeepsItsMemoryAndTheRestRunsOut() throws {
        try XCTSkipIf(PictureRenderer.shared == nil, "No GPU")
        let (kafes, app) = try dockChannels()
        defer { kafes.close(); app.close() }
        var received: [PictureUpdate] = []
        app.onMessage = { if case let .windowPicture(_, _, _, update) = $0.update { received.append(update) } }
        app.start()
        kafes.start()

        let sent = try (0..<PictureSlots.limit).map { try update(seed: $0) }
        for update in sent { try send(update, on: kafes) }
        wait(until: received.count == PictureSlots.limit)
        let extra = try XCTUnwrap(update(seed: 9).picture)
        XCTAssertNil(kafes.pictures.copy(extra), "The Dock app still shows all of them")
        for (arrived, update) in zip(received, sent) { XCTAssertEqual(try pixels(arrived.picture), try pixels(update.picture)) }

        received.removeFirst()
        var next: PictureSlots.Copy?
        wait(until: { next = kafes.pictures.copy(extra); return next != nil }())
        XCTAssertNotNil(next)
        // Nothing took it, so its memory is free again.
        next = nil
        wait(until: { next = kafes.pictures.copy(extra); return next != nil }())
        XCTAssertNotNil(next)
    }

    func testANewerPictureReplacesOnlyWhatItHides() throws {
        let buffer = try WindowPictureTests.buffer(width: 64, height: 48, seed: 1)
        func update(_ regions: [KafesRect], isOpaque: Bool) throws -> PictureUpdate {
            PictureUpdate(try WindowPictureTests.picture(buffer, mapped: (64, 48), isOpaque: isOpaque), regions: regions)
        }
        let large = KafesRect(x: 0, y: 0, width: 64, height: 40), small = KafesRect(x: 4, y: 4, width: 20, height: 20)
        XCTAssertTrue(try update([large], isOpaque: false).covers(update([small, large], isOpaque: false)))
        XCTAssertFalse(try update([small], isOpaque: false).covers(update([large], isOpaque: false)))
        XCTAssertTrue(try update([large], isOpaque: true).covers(update([large], isOpaque: false)))
        XCTAssertFalse(try update([large], isOpaque: false).covers(update([large], isOpaque: true)), "It needs the alpha")
    }

    func testADockAppCannotReleaseMemoryThatItDoesNotHave() throws {
        let (kafes, app) = try dockChannels()
        defer { app.close() }
        let slots = kafes.pictures
        XCTAssertFalse(slots.release(0))
        XCTAssertFalse(slots.release(-1))
        XCTAssertFalse(slots.release(99))
        kafes.close()
    }
}
