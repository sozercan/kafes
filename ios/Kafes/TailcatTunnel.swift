import CKafes
import Foundation
#if canImport(TailcatKit)
import TailcatKit
#endif

/// Does inside the app what the Tailcat helper does for the Mac app (tailcat/main.swift).
enum TailcatTunnel {
    #if canImport(TailcatKit)
    static let isAvailable = true

    static func register() {
        kafes_set_tunnel_handler { descriptor, port, seconds in
            // Reading the descriptor blocks, which the threads of Swift tasks must not do.
            let thread = Thread { TailcatTunnel.serve(TailcatTunnel.Socket(descriptor), port: port, seconds: seconds) }
            thread.name = "Tailcat"
            thread.start()
        }
    }

    /// The operations of the helper that need no network. `nil` if one fails.
    static func run(_ operation: Tailcat.Operation) -> String? {
        switch operation {
        case .generate: return try? Identity.generate().json
        case let .validate(address): return try? TailcatAddress(rawValue: address)?.parse().serverPublicKey.rawValue
        }
    }

    /// The end of the socket that the core handed over.
    final class Socket: Sendable {
        private let descriptor: Int32
        private let output: FileHandle
        private let writes = DispatchQueue(label: "dev.kafes.tailcat.writes")
        let outgoing = AsyncStream.makeStream(of: Data.self)
        // Count completed sends from zero. Cancellation can discard any unsent chunks.
        let sent = DispatchSemaphore(value: 0)

        init(_ descriptor: Int32) {
            self.descriptor = descriptor
            output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            // Without this, writing after the core closed its end would end the app.
            var on: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        }

        /// Return whatever is available. FileHandle.read(upToCount:) can wait for a full buffer.
        private func read(_ limit: Int = 64 << 10) -> Data {
            var data = Data(count: limit)
            let count = data.withUnsafeMutableBytes { buffer in
                var count: Int
                repeat { count = Darwin.read(descriptor, buffer.baseAddress, limit) } while count < 0 && errno == EINTR
                return count
            }
            return data.prefix(max(0, count))
        }

        /// Byte by byte, to leave what follows to the connection.
        func readLine() -> String? {
            var line = Data()
            while line.count < 64 << 10 {
                let byte = read(1)
                if byte.isEmpty { return nil }
                if byte.first == UInt8(ascii: "\n") { return String(data: line, encoding: .utf8) }
                line.append(byte)
            }
            return nil
        }

        func write(_ data: Data) async throws {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                writes.async { [output] in
                    continuation.resume(with: Result { try output.write(contentsOf: data) })
                }
            }
        }

        /// Read on this thread, keeping at most eight chunks queued for the sending task.
        func forward() {
            var free = 8
            while true {
                let data = read()
                if data.isEmpty { return }
                if free > 0 {
                    free -= 1
                } else {
                    // Check for a core disconnect only while the sender is stalled.
                    while sent.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
                        if isHungUp { return }
                    }
                }
                if case .terminated = outgoing.continuation.yield(data) { return }
            }
        }

        func finish() {
            outgoing.continuation.finish()
            sent.signal()
        }

        /// Whether the core has closed its end, even if there is something left to read.
        private var isHungUp: Bool {
            var state = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            return poll(&state, 1, 0) > 0 && state.revents & Int16(POLLHUP) != 0
        }

        /// Ends a `read` or `write` that is waiting on another thread.
        func shutDown() { shutdown(descriptor, SHUT_RDWR) }
    }

    /// Returns once the core has closed its end.
    private static func serve(_ socket: Socket, port: UInt16, seconds: UInt32) {
        guard let address = socket.readLine().flatMap(TailcatAddress.init(rawValue:)),
              let identity = socket.readLine().flatMap({ try? Identity(json: $0) }) else { return socket.shutDown() }
        let task = Task {
            defer {
                socket.finish()
                socket.shutDown()
            }
            do {
                let (client, connection) = try await TailcatClient.open(address, identity, port, .seconds(seconds))
                try? await exchange(socket, connection)
                await connection.close()
                // Closing does not wait until the PC knows, which would then keep the connection.
                // This task can be cancelled, so another one waits.
                await Task.detached {
                    try? await client.drain()
                    await client.close()
                }.value
            } catch {
                // The core turns this into a message. The error itself can name private details.
                if case TailcatError.timeout = error { try? await socket.write(Data([1])) }
            }
        }
        socket.forward()
        // The core gave up, or the connection is over.
        socket.finish()
        task.cancel()
    }

    private static func exchange(_ socket: Socket, _ connection: TailcatKit.Connection) async throws {
        // The core waits for this byte before it writes RDP data.
        try await socket.write(Data([0]))
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for await data in socket.outgoing.stream {
                    try await connection.send(data)
                    socket.sent.signal()
                }
            }
            group.addTask {
                for try await data in connection.incoming { try await socket.write(data) }
            }
            // Either direction ends the other, also when it fails. The group waits for both, and
            // cancelling does not end a write to the core that is waiting.
            let first = await group.nextResult()
            socket.finish()
            socket.shutDown()
            group.cancelAll()
            await connection.close()
            try first?.get()
        }
    }
    #else
    static let isAvailable = false

    static func register() {}

    static func run(_ operation: Tailcat.Operation) -> String? { nil }
    #endif
}
