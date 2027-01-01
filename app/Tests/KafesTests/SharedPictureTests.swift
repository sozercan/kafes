import CKafes
import CoreVideo
import XCTest

@testable import Kafes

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
