import XCTest
@testable import Kafes

@MainActor
final class WorkAccountTests: XCTestCase {
    private static let tenant = UUID().uuidString

    private func emptyDefaults() -> UserDefaults {
        let suite = "WorkAccountTests"
        UserDefaults().removePersistentDomain(forName: suite)
        return UserDefaults(suiteName: suite)!
    }

    private func settings(tenant: String = WorkAccountTests.tenant, client: String? = nil) throws -> ConnectionSettings {
        var identity = ["pc": "desk-42", "tenant": tenant, "device": UUID().uuidString,
                        "serverKey": "nodekey:" + String(repeating: "a", count: 64)]
        identity["client"] = client
        let setup = try JSONEncoder().encode(identity).base64EncodedString()
        var settings = ConnectionSettings(host: "desk-42", username: "me@example.com", password: "")
        settings.tunnel = Tailcat.Tunnel(helper: URL(fileURLWithPath: "/"), input: "", entraSetup: setup)
        return settings
    }

    func testAPCKeepsItsAccount() throws {
        let defaults = emptyDefaults()
        let settings = try settings()
        let profiles = try WorkAccount.verified("me", for: settings, defaults: defaults)
        try profiles.save(for: settings, defaults: defaults)

        XCTAssertNoThrow(try WorkAccount.verified("me", for: settings, defaults: defaults))
        XCTAssertThrowsError(try WorkAccount.verified("someone else", for: settings, defaults: defaults))
        XCTAssertThrowsError(try WorkAccount.verified(nil, for: settings, defaults: defaults))
        XCTAssertThrowsError(try WorkAccount.verified("me", for: self.settings(tenant: UUID().uuidString), defaults: defaults))
        XCTAssertThrowsError(try WorkAccount.verified("me", for: self.settings(client: UUID().uuidString), defaults: defaults))
    }

    func testRemovingAPCForgetsItsAccount() throws {
        let defaults = emptyDefaults()
        let settings = try settings()
        try WorkAccount.verified("me", for: settings, defaults: defaults).save(for: settings, defaults: defaults)
        try WorkAccount.forget(settings.pc, defaults: defaults)
        XCTAssertNoThrow(try WorkAccount.verified("someone else", for: settings, defaults: defaults))
    }

    func testAWorkAccountNeedsASignIn() throws {
        let settings = try settings()
        XCTAssertThrowsError(try CoreSession(
            settings: settings, trust: .firstUse, desktop: PixelSize(width: 800, height: 600), workArea: KafesRect()
        ) { _ in })
    }

    func testANewPCStartsWithAPassword() {
        let defaults = emptyDefaults()
        let pc = SavedPC(host: "desk-42", username: "me@example.com", domain: "")
        XCTAssertFalse(WorkAccount.isUsed(for: pc, defaults: defaults))
        XCTAssertTrue(WorkAccount.staysSignedIn(pc, defaults: defaults))
    }
}
