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
