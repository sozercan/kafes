import XCTest
@testable import Kafes

final class CaptureTests: XCTestCase {
    func testAPCGetsOnlyWhatWasSharedWithIt() {
        let suite = "CaptureTests"
        UserDefaults().removePersistentDomain(forName: suite)
        let defaults = UserDefaults(suiteName: suite)!
        var choices = DeviceSharing(host: "Office", defaults: defaults)
        XCTAssertFalse(choices.microphone || choices.camera)
        choices.microphone = true
        choices.save(host: "Office", defaults: defaults)
        XCTAssertTrue(DeviceSharing(host: "office", defaults: defaults).microphone)
        XCTAssertFalse(DeviceSharing(host: "office", defaults: defaults).camera)
        XCTAssertFalse(DeviceSharing(host: "office2", defaults: defaults).microphone)
    }

    func testTailcatPairing() throws {
        try XCTSkipUnless(TailcatTunnel.isAvailable, "Built without Go")
        var secrets: [String: String] = [:]
        let tailcat = Tailcat(read: { secrets[$0] }, save: { secrets[$0] = $1 })
        let key = try tailcat.publicKey()
        XCTAssertTrue(key.hasPrefix("nodekey:"))
        XCTAssertEqual(try tailcat.publicKey(), key, "the identity stays")
        XCTAssertThrowsError(try tailcat.tunnel(host: "pc", address: "tcnonsense"))
        XCTAssertThrowsError(try tailcat.tunnel(host: "pc", address: ""), "there is no saved address")
    }

    func testTheQuestionOnThePCNamesNoMac() {
        let tunnel = Tailcat.Tunnel(helper: URL(fileURLWithPath: "/"), input: "", macNumber: "884d b9bb")
        XCTAssertEqual(tunnel.allowNote, "If Kafes Helper asks on the PC, allow this device: 884d b9bb")
        XCTAssertNil(Tailcat.Tunnel(helper: URL(fileURLWithPath: "/"), input: "").allowNote)
    }

    func testAPCThroughTailcatHasItsOwnFiles() {
        var settings = ConnectionSettings(host: "pc", username: "me", password: "")
        let direct = settings.filesKey
        settings.tunnel = Tailcat.Tunnel(helper: URL(fileURLWithPath: "/"), input: "tcone\n{}\n")
        let first = settings.filesKey
        settings.tunnel = Tailcat.Tunnel(helper: URL(fileURLWithPath: "/"), input: "tctwo\n{}\n")
        XCTAssertEqual(Set([direct, first, settings.filesKey]).count, 3)
    }

    func testAPairingCodeIsNotTheNameOfAPC() {
        for name in ["pc", "tc-office", "DESKTOP-1A2B3C4", "192.168.1.2", "fe80::1", "tc-a-rather-long-name.of-a-pc.example.com",
                     "tc-office-workstation-secondary-123456"] {
            XCTAssertFalse(TailcatRoute.isAddress(name), name)
        }
        for code in ["tcomFwWCCcjS5nKNqAod034nWoJZW0LZqDhhC8U_dKdnDRYQ8uNGFpGQEu", "tcabc#eyJwYyI6"] {
            XCTAssertTrue(TailcatRoute.isAddress(code), code)
        }
    }

    func testChoicesForTailcatAreSeparate() {
        let suite = "CaptureTests"
        UserDefaults().removePersistentDomain(forName: suite)
        let defaults = UserDefaults(suiteName: suite)!
        var choices = DeviceSharing(host: "pc", defaults: defaults)
        choices.camera = true
        choices.save(host: "pc", defaults: defaults)
        XCTAssertFalse(DeviceSharing(host: "pc", tailcat: true, defaults: defaults).camera)
    }

    func testNothingIsAskedForWithoutSharing() async {
        let refused = await DeviceSharing().request()
        XCTAssertNil(refused)
    }
}
