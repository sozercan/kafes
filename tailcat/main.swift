// Keep the Go runtime in this helper, out of Kafes and its per-app Dock
// processes. Each connection uses its own helper and private stream.
import Foundation
import TailcatKit

func address() throws -> TailcatAddress {
    guard let text = readLine(), let address = TailcatAddress(rawValue: text) else {
        throw TailcatError.invalidAddress("Missing address")
    }
    return address
}

func bridge(_ connection: Connection) async throws {
    // Rust waits for this byte before writing RDP data. readLine() therefore
    // cannot buffer the start of the RDP handshake.
    try FileHandle.standardOutput.write(contentsOf: Data([0]))
    Task.detached {
        do {
            while true {
                let data = FileHandle.standardInput.availableData
                if data.isEmpty { break }
                try await connection.send(data)
            }
        } catch {
            // Closing the connection also wakes the pending receive.
        }
        await connection.close()
    }
    for try await data in connection.incoming {
        try FileHandle.standardOutput.write(contentsOf: data)
    }
}

/// Tailcat itself gives up after ten seconds. Somebody may need longer to allow this Mac.
func connect(_ server: TailcatAddress, _ identity: Identity, _ port: UInt16, _ limit: Duration)
    async throws -> (TailcatClient, Connection)
{
    let deadline = ContinuousClock.now + limit
    while true {
        let client = try TailcatClient(address: server, identity: identity)
        do {
            return (client, try await client.connect(port: port, timeout: deadline - .now))
        } catch TailcatError.timeout where .now < deadline {
            await client.close()
        }
    }
}

/// Ends this process a few seconds after Kafes closed its side, also if something here is stuck.
/// Kafes does the same, but the user can quit it.
func endWithKafes() {
    Thread.detachNewThread {
        while true {
            // Also tells while there is something left to read.
            var state = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            if poll(&state, 1, 0) > 0, state.revents & Int16(POLLHUP) != 0 { break }
            sleep(1)
        }
        sleep(3)
        exit(1)
    }
}

let args = CommandLine.arguments.dropFirst()
do {
    switch args.first {
    case "generate":
        print(try Identity.generate().json)
    case "validate":
        print(try address().parse().serverPublicKey.rawValue)
    case "connect":
        let server = try address()
        guard args.count == 3, let port = UInt16(args[args.startIndex + 1]), port > 0, let limit = Int(args.last!),
              let json = readLine() else { exit(1) }
        // Kafes can be gone before the PC knows that the connection is over.
        signal(SIGPIPE, SIG_IGN)
        endWithKafes()
        let (client, connection) = try await connect(server, Identity(json: json), port, .seconds(limit))
        // After the ready byte stdout belongs exclusively to the RDP stream.
        try? await bridge(connection)
        // Kafes sees the end now, and does not wait for the rest.
        shutdown(STDOUT_FILENO, SHUT_WR)
        await connection.close()
        // Closing does not wait until the PC knows, which would then keep the connection.
        try? await client.drain(timeout: .seconds(2))
        await client.close()
    default:
        exit(1)
    }
} catch {
    // The core maps this status to a public message. Never forward library
    // errors: they can include private connection details.
    if let error = error as? TailcatError, case .timeout = error {
        NSLog("KafesTailcat: timed out waiting for the server to acknowledge this Mac.")
        try? FileHandle.standardOutput.write(contentsOf: Data([1]))
    }
    exit(1)
}
