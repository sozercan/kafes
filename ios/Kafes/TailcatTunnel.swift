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
    static func run(_ operation: String, input: String?) -> String? {
        switch operation {
        case "generate": return try? Identity.generate().json
        case "validate": return input.flatMap(TailcatAddress.init(rawValue:)).flatMap { try? $0.parse().serverPublicKey.rawValue }
        default: return nil
        }
    }

    /// The end of the socket that the core handed over.
    private final class Socket: @unchecked Sendable {
        private let descriptor: Int32
        private let writes = DispatchQueue(label: "dev.kafes.tailcat.writes")

        init(_ descriptor: Int32) {
            self.descriptor = descriptor
            // Without this, writing after the core closed its end would end the app.
            var on: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        }

        deinit { close(descriptor) }

        /// Empty once the core has closed its end.
        func read(_ limit: Int = 64 << 10) -> Data {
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
                writes.async { [self] in
                    continuation.resume(with: Result {
                        try data.withUnsafeBytes { buffer in
                            var sent = 0
                            while sent < buffer.count {
                                let count = Darwin.write(descriptor, buffer.baseAddress! + sent, buffer.count - sent)
                                if count < 0, errno == EINTR { continue }
                                guard count > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPIPE) }
                                sent += count
                            }
                        }
                    })
                }
            }
        }

        /// Whether the core has closed its end, even if there is something left to read.
        var isHungUp: Bool {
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
        let outgoing = Outgoing()
        let task = Task {
            defer {
                outgoing.finish()
                socket.shutDown()
            }
            do {
                let (client, connection) = try await connect(address, identity, port, .seconds(Int(seconds)))
                try? await exchange(socket, outgoing, connection)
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
        while true {
            let data = socket.read()
            if data.isEmpty || !outgoing.send(data, unless: { socket.isHungUp }) { break }
        }
        // The core gave up, or the connection is over.
        outgoing.finish()
        task.cancel()
    }

    /// Tailcat itself gives up after ten seconds. Somebody may need longer to allow this device.
    private static func connect(_ server: TailcatAddress, _ identity: Identity, _ port: UInt16, _ limit: Duration)
        async throws -> (TailcatClient, TailcatKit.Connection) {
        let deadline = ContinuousClock.now + limit
        while true {
            let client = try TailcatClient(address: server, identity: identity)
            do {
                return (client, try await client.connect(port: port, timeout: deadline - .now))
            } catch {
                await client.close()
                guard case TailcatError.timeout = error, .now < deadline, !Task.isCancelled else { throw error }
            }
        }
    }

    private static func exchange(_ socket: Socket, _ outgoing: Outgoing, _ connection: TailcatKit.Connection) async throws {
        // The core waits for this byte before it writes RDP data.
        try await socket.write(Data([0]))
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for await data in outgoing.stream {
                    try await connection.send(data)
                    outgoing.sent()
                }
            }
            group.addTask {
                for try await data in connection.incoming { try await socket.write(data) }
            }
            // Either direction ends the other, also when it fails. The group waits for both, and
            // cancelling does not end a write to the core that is waiting.
            let first = await group.nextResult()
            outgoing.finish()
            socket.shutDown()
            group.cancelAll()
            await connection.close()
            try first?.get()
        }
    }

    /// Hands data from the reading thread to a task, a few pieces at a time.
    private final class Outgoing: @unchecked Sendable {
        let stream: AsyncStream<Data>
        private let continuation: AsyncStream<Data>.Continuation
        private let room = DispatchSemaphore(value: 8)
        private let lock = NSLock()
        private var isFinished = false

        init() { (stream, continuation) = AsyncStream.makeStream() }

        /// Waits while the connection is behind. `false` once it is over, or the core gave up:
        /// a connection that lost its network can stay behind forever.
        func send(_ data: Data, unless isOver: () -> Bool) -> Bool {
            while room.wait(timeout: .now() + .seconds(1)) == .timedOut {
                if isOver() { return false }
            }
            guard !lock.withLock({ isFinished }) else { return false }
            continuation.yield(data)
            return true
        }

        func sent() { room.signal() }

        func finish() {
            lock.withLock { isFinished = true }
            continuation.finish()
            room.signal()
        }
    }
    #else
    static let isAvailable = false

    static func register() {}

    static func run(_ operation: String, input: String?) -> String? { nil }
    #endif
}
