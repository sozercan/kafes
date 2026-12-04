@testable import Kafes
import XCTest

final class ServerTrustTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suiteName = "dev.kafes.tests.\(UUID().uuidString)"

    override func setUp() {
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
    }

    func testStoreRemembersTrustPerHostIgnoringCase() {
        let store = ServerTrustStore(defaults: defaults)
        let sha256 = String(repeating: "ab", count: 32)
        XCTAssertEqual(store.trust(host: "pc.local"), .firstUse)

        store.remember(.fingerprint(sha256), host: "PC.local ")
        store.remember(.authority, host: "server.example.com")
        XCTAssertEqual(store.trust(host: "pc.local"), .fingerprint(sha256))
        XCTAssertEqual(store.trust(host: "server.example.com"), .authority)
        XCTAssertEqual(store.trust(host: "other"), .firstUse)

        store.remember(.firstUse, host: "pc.local")
        XCTAssertEqual(store.trust(host: "pc.local"), .firstUse)
    }

    func testTrustCrossesTheCoreInterface() {
        let sha256 = String(repeating: "0f", count: 32)
        for trust in [ServerTrust.firstUse, .authority, .fingerprint(sha256)] {
            XCTAssertEqual(ServerTrust(kind: trust.kind, sha256: trust.sha256), trust)
        }
        XCTAssertNil(ServerTrust(kind: ServerTrust.fingerprint(sha256).kind, sha256: nil))
        XCTAssertNil(ServerTrust(kind: 99, sha256: nil))
    }

    func testFingerprintIsShownAsTwoLinesOfBytePairs() {
        let sha256 = (0..<32).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(
            ServerTrust.readable(sha256),
            "00:01:02:03:04:05:06:07:08:09:0A:0B:0C:0D:0E:0F\n10:11:12:13:14:15:16:17:18:19:1A:1B:1C:1D:1E:1F"
        )
    }
}
