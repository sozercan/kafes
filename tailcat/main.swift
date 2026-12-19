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

let args = CommandLine.arguments.dropFirst()
do {
    switch args.first {
    case "generate":
        print(try Identity.generate().json)
    case "validate":
        print(try address().parse().serverPublicKey.rawValue)
    case "connect":
        let server = try address()
        guard args.count == 2, let port = UInt16(args.last!), port > 0,
              let json = readLine() else { exit(1) }
        let client = try TailcatClient(address: server, identity: Identity(json: json))
        let connection = try await client.connect(port: port)
        // After the ready byte stdout belongs exclusively to the RDP stream.
        try? await bridge(connection)
        await client.close()
    default:
        exit(1)
    }
} catch {
    // Library errors can contain details of a private connection.
    exit(1)
}
