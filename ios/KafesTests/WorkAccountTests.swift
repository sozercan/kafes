import CKafes
import XCTest
@testable import Kafes

@MainActor
final class WorkAccountTests: XCTestCase {
    private nonisolated static let tenant = UUID().uuidString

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

    func testAPCKeepsItsAccountEvenIfThePairingIsNotSaved() throws {
        let defaults = emptyDefaults()
        var settings = try settings()
        settings.choices.capture.microphone = true
        settings.tunnel?.pendingPairing = "tcnew"
        settings.entraProfiles = try WorkAccount.verified("me", for: settings, defaults: defaults)

        let locked = Tailcat(save: { _, _ in throw SessionError(message: "The Keychain is locked.") })
        XCTAssertThrowsError(try WorkAccount.save(settings, defaults: defaults, tailcat: locked))
        XCTAssertTrue(WorkAccount.isUsed(for: settings.pc, defaults: defaults), "a password is not used instead")
        XCTAssertEqual(WorkAccount.setup(host: settings.host, defaults: defaults), settings.entraSetup)
        XCTAssertThrowsError(try WorkAccount.verified("someone else", for: settings, defaults: defaults))
        XCTAssertFalse(DeviceSharing(host: settings.host, tailcat: true, defaults: defaults).microphone, "the old pairing is still there")

        var secrets: [String: String] = [:]
        try WorkAccount.save(settings, defaults: defaults, tailcat: Tailcat(save: { secrets[$0] = $1 }))
        XCTAssertEqual(secrets, ["Server desk-42": "tcnew"])
        XCTAssertTrue(DeviceSharing(host: settings.host, tailcat: true, defaults: defaults).microphone)
    }

    func testRemovingAPCForgetsItsAccount() throws {
        let defaults = emptyDefaults()
        let settings = try settings()
        try WorkAccount.verified("me", for: settings, defaults: defaults).save(for: settings, defaults: defaults)
        try WorkAccount.forget(settings.pc, defaults: defaults)
        XCTAssertNoThrow(try WorkAccount.verified("someone else", for: settings, defaults: defaults))
    }

    func testAConnectionWithAPasswordKeepsWhoseWorkAccountItWas() throws {
        let defaults = emptyDefaults()
        var settings = try settings()
        settings.entraProfiles = try WorkAccount.verified("me", for: settings, defaults: defaults)
        try WorkAccount.save(settings, defaults: defaults, tailcat: Tailcat(save: { _, _ in }))
        XCTAssertTrue(WorkAccount.isUsed(for: settings.pc, defaults: defaults))

        var direct = settings
        (direct.tunnel, direct.entraProfiles) = (nil, nil)
        XCTAssertTrue(try WorkAccount.remember(direct, nil, defaults: defaults), "there is no sign-in to save")
        XCTAssertFalse(WorkAccount.isUsed(for: settings.pc, defaults: defaults))
        XCTAssertThrowsError(try WorkAccount.verified("someone else", for: settings, defaults: defaults))
    }

    func testCancellingDoesNotWaitForThePC() async throws {
        for fails in [false, true] {
            let account = WorkAccount(settings: try settings(), staysSignedIn: true, window: nil, defaults: emptyDefaults())
            let (started, ended) = (expectation(description: "started"), expectation(description: "ended"))
            let gate = DispatchSemaphore(value: 0)
            let cancelled = expectation(description: "cancelled while waiting for the PC")
            Task {
                do {
                    _ = try await account.work { () -> Int in
                        started.fulfill()
                        gate.wait()
                        defer { ended.fulfill() }
                        if fails { throw SessionError(message: "too late") }
                        return 1
                    }
                    XCTFail("It was cancelled")
                } catch {
                    XCTAssertTrue(error is CancellationError, "\(error)")
                }
                cancelled.fulfill()
            }
            await fulfillment(of: [started], timeout: 30)
            account.cancel()
            // A regression must fail the test rather than leave both sides waiting forever.
            await fulfillment(of: [cancelled], timeout: 5)
            // A second answer to the same question would end the app.
            gate.signal()
            await fulfillment(of: [ended], timeout: 30)
            try await Task.sleep(nanoseconds: 100_000_000)
            account.cancel()
            do {
                _ = try await account.work { XCTFail("Cancelled sign-in started more work") }
                XCTFail("A late answer revived the cancelled sign-in")
            } catch is CancellationError {}
        }
    }

    func testAWorkAccountNeedsASignIn() throws {
        let settings = try settings()
        XCTAssertThrowsError(try RemoteSession(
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
