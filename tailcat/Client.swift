#if canImport(TailcatKit)
import TailcatKit

extension TailcatClient {
    /// Tailcat itself gives up after ten seconds. Somebody may need longer to allow this device.
    static func open(_ server: TailcatAddress, _ identity: Identity, _ port: UInt16, _ limit: Duration)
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
}
#endif
