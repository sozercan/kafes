import UIKit

/// macOS virtual key codes (kVK_*), which name places on the keyboard and are what the core
/// takes. iOS reports the same places as USB HID usages.
enum KeyCode {
    static let returnKey: UInt16 = 0x24
    static let tab: UInt16 = 0x30
    static let backspace: UInt16 = 0x33
    static let escape: UInt16 = 0x35
    static let forwardDelete: UInt16 = 0x75
    static let left: UInt16 = 0x7B
    static let right: UInt16 = 0x7C
    static let down: UInt16 = 0x7D
    static let up: UInt16 = 0x7E

    enum Modifier: UInt16, CaseIterable {
        case control = 0x3B
        case alt = 0x3A
        case shift = 0x38
        case windows = 0x37
    }

    /// By HID usage, from 0x04.
    private static let places: [UInt16?] = [
        0x00, 0x0B, 0x08, 0x02, 0x0E, 0x03, 0x05, 0x04, 0x22, 0x26, 0x28, 0x25, 0x2E, // A to M
        0x2D, 0x1F, 0x23, 0x0C, 0x0F, 0x01, 0x11, 0x20, 0x09, 0x0D, 0x07, 0x10, 0x06, // N to Z
        0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19, 0x1D, // 1 to 0
        0x24, 0x35, 0x33, 0x30, 0x31, // Return, Escape, Backspace, Tab, Space
        0x1B, 0x18, 0x21, 0x1E, 0x2A, 0x2A, 0x29, 0x27, 0x32, 0x2B, 0x2F, 0x2C, // - = [ ] \ # ; ' ` , . /
        nil, // Caps Lock, which iOS applies to the text itself
        0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F, // F1 to F12
        0x69, 0x6B, nil, // Print Screen, Scroll Lock, Pause
        0x72, 0x73, 0x74, 0x75, 0x77, 0x79, // Insert, Home, Page Up, Delete, End, Page Down
        0x7C, 0x7B, 0x7D, 0x7E, // right, left, down, up
        0x47, 0x4B, 0x43, 0x4E, 0x45, 0x4C, // keypad Clear / * - + Enter
        0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5B, 0x5C, 0x52, 0x41, // keypad 1 to 9, 0 and .
        0x0A, 0x6E, // the key next to the left Shift on ISO keyboards, and the menu key
    ]

    static func place(_ usage: UIKeyboardHIDUsage) -> UInt16? {
        let index = usage.rawValue - UIKeyboardHIDUsage.keyboardA.rawValue
        return places.indices.contains(index) ? places[index] : nil
    }

    /// Keys that type nothing, so that Windows needs the key itself.
    static func isNamed(_ usage: UIKeyboardHIDUsage) -> Bool {
        switch usage {
        case .keyboardReturnOrEnter, .keyboardEscape, .keyboardDeleteOrBackspace, .keyboardTab, .keypadEnter,
             .keyboardApplication, .keypadNumLock: return true
        default: return (UIKeyboardHIDUsage.keyboardF1.rawValue...UIKeyboardHIDUsage.keyboardUpArrow.rawValue).contains(usage.rawValue)
        }
    }

    // US shortcuts use the same HID positions as hardware keys, skipping control keys
    // and the non-US # key between backslash and semicolon.
    private static let positions = Dictionary(uniqueKeysWithValues: zip(
        "abcdefghijklmnopqrstuvwxyz1234567890 -=[]\\;'`,./".map(String.init),
        Array(0..<36) + Array(40..<46) + Array(47..<53)
    ))
    private static let unshifted = Dictionary(uniqueKeysWithValues: zip("!@#$%^&*()_+{}|:\"~<>?", "1234567890-=[]\\;'`,./"))

    static func key(for character: Character) -> UInt16? {
        positions[character.lowercased()].flatMap { places[$0] }
    }

    static func shiftedKey(for character: Character) -> UInt16? {
        unshifted[character].flatMap(key(for:))
    }

    /// What a modifier key itself is in Windows.
    static func modifier(_ usage: UIKeyboardHIDUsage) -> Modifier? {
        switch usage {
        case .keyboardLeftControl, .keyboardRightControl, .keyboardLeftGUI, .keyboardRightGUI: return .control
        case .keyboardLeftAlt, .keyboardRightAlt: return .alt
        case .keyboardLeftShift, .keyboardRightShift: return .shift
        default: return nil
        }
    }

    /// The Windows modifiers for those held on a hardware keyboard. Command is Ctrl, as in
    /// the Mac app. Option is Alt unless it types special characters.
    static func modifiers(_ flags: UIKeyModifierFlags, optionIsAlt: Bool = true, sticky: Set<Modifier> = []) -> [Modifier] {
        var held = sticky
        if !flags.isDisjoint(with: [.command, .control]) { held.insert(.control) }
        if flags.contains(.alternate), optionIsAlt { held.insert(.alt) }
        if flags.contains(.shift) { held.insert(.shift) }
        return Modifier.allCases.filter(held.contains)
    }
}
