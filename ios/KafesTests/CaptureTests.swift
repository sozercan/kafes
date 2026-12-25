import XCTest
@testable import Kafes

final class CaptureTests: XCTestCase {
    func testAPCGetsOnlyWhatWasSharedWithIt() {
        let suite = "CaptureTests"
        UserDefaults().removePersistentDomain(forName: suite)
        let defaults = UserDefaults(suiteName: suite)!
        var choices = CaptureChoices(host: "Office", defaults: defaults)
        XCTAssertFalse(choices.microphone || choices.camera)
        choices.microphone = true
        choices.save(host: "Office", defaults: defaults)
        XCTAssertTrue(CaptureChoices(host: "office", defaults: defaults).microphone)
        XCTAssertFalse(CaptureChoices(host: "office", defaults: defaults).camera)
        XCTAssertFalse(CaptureChoices(host: "office2", defaults: defaults).microphone)
    }

    func testNothingIsAskedForWithoutSharing() async {
        let refused = await CaptureChoices(host: "").request()
        XCTAssertNil(refused)
    }
}
