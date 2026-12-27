import XCTest
@testable import Kafes

final class KeyCodeTests: XCTestCase {
    func testHardwareKeysNameTheirPlace() {
        let places: [(UIKeyboardHIDUsage, UInt16?)] = [
            (.keyboardA, 0x00), (.keyboardZ, 0x06), (.keyboard1, 0x12), (.keyboard0, 0x1D), (.keyboardSpacebar, 0x31),
            (.keyboardHyphen, 0x1B), (.keyboardSlash, 0x2C), (.keyboardCapsLock, nil), (.keyboardF1, 0x7A), (.keyboardF12, 0x6F),
            (.keyboardDeleteForward, 0x75), (.keyboardUpArrow, 0x7E), (.keypadEnter, 0x4C), (.keypad0, 0x52),
            (.keyboardNonUSBackslash, 0x0A), (.keyboardApplication, 0x6E), (.keyboardLeftControl, nil),
        ]
        for (usage, place) in places {
            XCTAssertEqual(KeyCode.place(usage), place, "usage \(usage.rawValue)")
        }
    }

    func testShortcutsFromTheOnScreenKeyboard() {
        let keys: [(Character, UInt16?)] = [("c", 0x08), ("C", 0x08), ("0", 0x1D), (" ", 0x31), ("\\", 0x2A), (";", 0x29), ("/", 0x2C), ("é", nil)]
        for (character, key) in keys {
            XCTAssertEqual(KeyCode.key(for: character), key, "\(character)")
        }
        XCTAssertEqual(KeyCode.shiftedKey(for: "+"), KeyCode.key(for: "="))
        XCTAssertEqual(KeyCode.shiftedKey(for: "?"), KeyCode.key(for: "/"))
        XCTAssertEqual(KeyCode.shiftedKey(for: "|"), KeyCode.key(for: "\\"))
        XCTAssertNil(KeyCode.shiftedKey(for: "="))
        XCTAssertNil(KeyCode.key(for: "#"))
        XCTAssertNil(KeyCode.key(for: "İ"))
        XCTAssertEqual(KeyCode.shiftedKey(for: "#"), KeyCode.place(.keyboard3))
    }

    func testTheMenuAndNumLockKeysAreSentAsKeys() {
        XCTAssertTrue(KeyCode.isNamed(.keypadNumLock))
        XCTAssertTrue(KeyCode.isNamed(.keyboardApplication))
        XCTAssertNotNil(KeyCode.place(.keyboardApplication))
        XCTAssertFalse(KeyCode.isNamed(.keyboardA))
    }

    func testModifiers() {
        XCTAssertEqual(KeyCode.modifiers(.command), [.control])
        XCTAssertEqual(KeyCode.modifiers([.command, .shift]), [.control, .shift])
        XCTAssertEqual(KeyCode.modifiers(.alternate), [.alt])
        XCTAssertEqual(KeyCode.modifiers(.alternate, optionIsAlt: false), [])
        XCTAssertEqual(KeyCode.modifiers([.alternate, .command], sticky: [.control, .shift, .windows]),
                       [.control, .alt, .shift, .windows])
        XCTAssertTrue(KeyCode.isNamed(.keyboardLeftArrow))
        XCTAssertFalse(KeyCode.isNamed(.keyboardQ))
    }
}
