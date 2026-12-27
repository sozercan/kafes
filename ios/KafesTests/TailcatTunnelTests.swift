#if canImport(TailcatKit)
import XCTest
@testable import Kafes

final class TailcatTunnelTests: XCTestCase {
    func testCoreClosesDuringStalledSend() throws { try stall(coreCloses: true) }
    func testRemoteClosesDuringStalledSend() throws { try stall(coreCloses: false) }

    private func stall(coreCloses: Bool) throws {
        var pair = [Int32](repeating: 0, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { return XCTFail("socketpair failed") }
        let core = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
        let socket = TailcatTunnel.Socket(pair[1])
        defer {
            socket.finish()
            socket.shutDown()
            try? core.close()
        }

        let done = expectation(description: "Forwarding ended")
        Thread.detachNewThread {
            socket.forward()
            done.fulfill()
        }
        // Observe each chunk before writing the next so the socket cannot coalesce them.
        // Only the first send completes. Eight more chunks fit before forwarding must stop.
        let received = (0..<10).map { expectation(description: "Chunk \($0)") }
        received[9].isInverted = true
        Task.detached { [stream = socket.outgoing.stream] in
            var chunks = stream.makeAsyncIterator()
            for (index, chunk) in received.enumerated() {
                guard let data = await chunks.next() else { return }
                XCTAssertEqual(data, Data([UInt8(index)]))
                chunk.fulfill()
            }
        }
        for (index, chunk) in received.enumerated() {
            try core.write(contentsOf: Data([UInt8(index)]))
            wait(for: [chunk], timeout: chunk.isInverted ? 0.1 : 2)
            if index == 0 { socket.sent.signal() }
        }

        if coreCloses {
            try core.close()
        } else {
            socket.finish()
            socket.shutDown()
        }
        wait(for: [done], timeout: 0.5)
    }
}
#endif
