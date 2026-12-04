import Carbon.HIToolbox
@testable import Kafes
import XCTest

final class KeyboardLayoutTests: XCTestCase {
    func testISOKeyboardsSwapTheKeyLeftOfOneAndTheKeyNextToLeftShift() {
        let section = UInt16(kVK_ISO_Section), grave = UInt16(kVK_ANSI_Grave), a = UInt16(kVK_ANSI_A)
        XCTAssertEqual(KeyboardLayout.keyCode(section, iso: true), grave)
        XCTAssertEqual(KeyboardLayout.keyCode(grave, iso: true), section)
        XCTAssertEqual(KeyboardLayout.keyCode(a, iso: true), a)
        XCTAssertEqual(KeyboardLayout.keyCode(section, iso: false), section)
        XCTAssertEqual(KeyboardLayout.keyCode(grave, iso: false), grave)
    }
}
