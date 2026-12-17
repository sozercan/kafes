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
    /// Windows KLIDs for corresponding physical layouts. Unknown input sources
    /// keep the Windows session layout. An IME supplies its own composed text.
    static var currentWindowsID: UInt32 {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let value = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return 0 }
        return windowsID(for: Unmanaged<CFString>.fromOpaque(value).takeUnretainedValue() as String)
    }

    static func windowsID(for source: String) -> UInt32 {
        guard source.hasPrefix("com.apple.keylayout.") else { return 0 }
        switch source.dropFirst("com.apple.keylayout.".count) {
        case "ABC", "US": return 0x0409
        case "USInternational-PC": return 0x00020409
        case "Dvorak": return 0x00010409
        case "British", "British-PC": return 0x0809
        case "German", "German-DIN-2137": return 0x0407
        case "French", "French-PC": return 0x040C
        case "Spanish", "Spanish-ISO": return 0x040A
        case "Italian", "Italian-Pro": return 0x0410
        case "Portuguese": return 0x0816
        case "Brazilian-ABNT2": return 0x00010416
        case "Turkish-QWERTY", "Turkish-QWERTY-PC": return 0x041F
        case "Turkish", "Turkish-Standard": return 0x0001041F
        case "Russian", "RussianWin": return 0x0419
        case "Swedish", "Swedish-Pro": return 0x041D
        case "Danish": return 0x0406
        case "Finnish": return 0x040B
        case "Norwegian": return 0x0414
        case "PolishPro": return 0x0415
        case "SwissGerman": return 0x0807
        case "SwissFrench": return 0x100C
        case "Belgian": return 0x080C
        case "Greek": return 0x0408
        case "Hebrew", "Hebrew-PC": return 0x040D
        default: return 0
        }
    }
}
