import AppKit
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

    func testEditMenuKeysFollowTheLayoutWindowsHas() {
        func key(_ character: Character, _ layout: String) -> Int? {
            KeyboardLayout.keyCode(for: character, source: "com.apple.keylayout." + layout).map(Int.init)
        }
        XCTAssertEqual(key("a", "US"), kVK_ANSI_A)
        XCTAssertEqual(key("a", "French"), kVK_ANSI_Q)
        XCTAssertEqual(key("z", "German"), kVK_ANSI_Y)
        // Without Latin letters, the Mac's own shortcuts use another layout as well.
        XCTAssertEqual(key("c", "Russian"), KeyboardLayout.keyCode(for: "c").map(Int.init))
    }

    func testMacTextShortcutsHaveWindowsKeys() {
        func keys(_ code: Int, _ modifiers: NSEvent.ModifierFlags) -> [Int]? {
            TextShortcut(keyCode: UInt16(code), modifiers: modifiers.union([.function, .numericPad]))
                .map { [Int($0.key), $0.control ? 1 : 0] }
        }
        XCTAssertEqual(keys(kVK_LeftArrow, .command), [kVK_Home, 0])
        XCTAssertEqual(keys(kVK_RightArrow, [.command, .shift]), [kVK_End, 0])
        XCTAssertEqual(keys(kVK_UpArrow, .command), [kVK_Home, 1])
        XCTAssertEqual(keys(kVK_DownArrow, .command), [kVK_End, 1])
        XCTAssertEqual(keys(kVK_LeftArrow, [.option, .shift]), [kVK_LeftArrow, 1])
        XCTAssertEqual(keys(kVK_Delete, .option), [kVK_Delete, 1])
        XCTAssertNil(keys(kVK_LeftArrow, []))
        XCTAssertNil(keys(kVK_LeftArrow, [.command, .option]))
        XCTAssertNil(keys(kVK_LeftArrow, [.command, .control]))
        XCTAssertNil(keys(kVK_UpArrow, .option))
        XCTAssertNil(keys(kVK_ANSI_C, .command))
    }

    func testTerminalsKeepTheirKeys() {
        for id in ["Microsoft.WindowsTerminal_8wekyb3d8bbwe!App", #"C:\Windows\System32\cmd.exe"#, "PowerShell.exe",
                   #"{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe"#] {
            XCTAssertTrue(TextShortcut.isTerminal(appID: id), id)
        }
        for id in ["notepad.exe", #"C:\cmd.exe\editor.exe"#, ""] {
            XCTAssertFalse(TextShortcut.isTerminal(appID: id), id)
        }
    }
}
