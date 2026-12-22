import AppKit
import Carbon.HIToolbox

/// Mac key codes are named after places on an ANSI keyboard, but on ISO keyboards macOS
/// reports the key left of 1 as `kVK_ISO_Section` and the key next to the left Shift key as
/// `kVK_ANSI_Grave`. The core maps codes by place, so they are swapped back first.
enum KeyboardLayout {
    /// The key code to send for a key event, by the key's place on the keyboard.
    static func keyCode(for event: NSEvent) -> UInt16 {
        keyCode(event.keyCode, iso: isISO(event))
    }

    static func keyCode(_ code: UInt16, iso: Bool) -> UInt16 {
        guard iso else { return code }
        switch Int(code) {
        case kVK_ISO_Section: return UInt16(kVK_ANSI_Grave)
        case kVK_ANSI_Grave: return UInt16(kVK_ISO_Section)
        default: return code
        }
    }

    /// Whether the keyboard that sent `event` has the ISO layout.
    private static func isISO(_ event: NSEvent) -> Bool {
        let keyboardType = event.cgEvent.map {
            Int16(truncatingIfNeeded: $0.getIntegerValueField(.keyboardEventKeyboardType))
        } ?? Int16(LMGetKbdType())
        return KBGetLayoutType(keyboardType) == kKeyboardISO
    }
}

extension KeyboardLayout {
    /// The key that types `character` without modifiers in the layout `source`, or in the
    /// current one if that is missing or has no such key.
    static func keyCode(for character: Character, source: String? = nil) -> UInt16? {
        if let source {
            let filter = [kTISPropertyInputSourceID as String: source] as CFDictionary
            let found = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource]
            if let layout = found?.first, let code = keyCode(for: character, in: layout) { return code }
        }
        return TISCopyCurrentASCIICapableKeyboardLayoutInputSource().flatMap {
            keyCode(for: character, in: $0.takeRetainedValue())
        }
    }

    private static func keyCode(for character: Character, in source: TISInputSource) -> UInt16? {
        guard let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        return data.withUnsafeBytes { bytes in
            guard let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
            return (0..<UInt16(kVK_ANSI_KeypadDecimal)).first { code in
                var deadKeys: UInt32 = 0
                var text = [UniChar](repeating: 0, count: 4)
                var length = 0
                let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                            OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeys, text.count, &length, &text)
                return status == noErr && String(utf16CodeUnits: text, count: length) == String(character)
            }
        }
    }

    static var currentSourceID: String {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let value = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return "" }
        return Unmanaged<CFString>.fromOpaque(value).takeUnretainedValue() as String
    }

    /// Windows KLIDs for corresponding physical layouts. Unknown input sources
    /// keep the Windows session layout. An IME supplies its own composed text.
    private static let layouts: [Substring: UInt32] = [
        "ABC": 0x0409, "US": 0x0409, "USInternational-PC": 0x20409, "Dvorak": 0x10409,
        "British": 0x0809, "British-PC": 0x0809, "German": 0x0407, "German-DIN-2137": 0x0407,
        "French": 0x040C, "French-PC": 0x040C, "Spanish": 0x040A, "Spanish-ISO": 0x040A,
        "Italian": 0x0410, "Italian-Pro": 0x0410, "Portuguese": 0x0816, "Brazilian-ABNT2": 0x10416,
        "Turkish-QWERTY": 0x041F, "Turkish-QWERTY-PC": 0x041F, "Turkish": 0x1041F, "Turkish-Standard": 0x1041F,
        "Russian": 0x0419, "RussianWin": 0x0419, "Swedish": 0x041D, "Swedish-Pro": 0x041D,
        "Danish": 0x0406, "Finnish": 0x040B, "Norwegian": 0x0414, "PolishPro": 0x0415,
        "SwissGerman": 0x0807, "SwissFrench": 0x100C, "Belgian": 0x080C, "Greek": 0x0408,
        "Hebrew": 0x040D, "Hebrew-PC": 0x040D,
    ]

    static func windowsID(for source: String) -> UInt32 {
        let prefix = "com.apple.keylayout."
        guard source.hasPrefix(prefix) else { return 0 }
        return layouts[source.dropFirst(prefix.count)] ?? 0
    }
}
