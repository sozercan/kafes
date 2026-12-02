//! macOS virtual key codes to PC scancodes.
//!
//! macOS key codes name physical key positions (the `kVK_*` constants), and so do PC
//! scancodes, so the mapping does not depend on the keyboard layout: Windows applies its
//! own layout to the scancode.

use ironrdp::input::Scancode;

/// How the Command keys are sent.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CommandKey {
    /// Command is sent as Ctrl, so ⌘C, ⌘V and ⌘S work as they do on a Mac.
    Control,
    /// Command is sent as the Windows key.
    Windows,
}

const fn plain(code: u8) -> Option<Scancode> {
    Some(Scancode::from_u8(false, code))
}

const fn extended(code: u8) -> Option<Scancode> {
    Some(Scancode::from_u8(true, code))
}

/// Returns the scancode for a macOS virtual key code, or `None` for keys with no PC equivalent.
pub fn scancode(mac_key_code: u16, command: CommandKey) -> Option<Scancode> {
    match mac_key_code {
        // Letters and digits, in macOS key code order.
        0x00 => plain(0x1E), // A
        0x01 => plain(0x1F), // S
        0x02 => plain(0x20), // D
        0x03 => plain(0x21), // F
        0x04 => plain(0x23), // H
        0x05 => plain(0x22), // G
        0x06 => plain(0x2C), // Z
        0x07 => plain(0x2D), // X
        0x08 => plain(0x2E), // C
        0x09 => plain(0x2F), // V
        0x0A => plain(0x56), // ISO key next to left Shift
        0x0B => plain(0x30), // B
        0x0C => plain(0x10), // Q
        0x0D => plain(0x11), // W
        0x0E => plain(0x12), // E
        0x0F => plain(0x13), // R
        0x10 => plain(0x15), // Y
        0x11 => plain(0x14), // T
        0x12 => plain(0x02), // 1
        0x13 => plain(0x03), // 2
        0x14 => plain(0x04), // 3
        0x15 => plain(0x05), // 4
        0x16 => plain(0x07), // 6
        0x17 => plain(0x06), // 5
        0x18 => plain(0x0D), // =
        0x19 => plain(0x0A), // 9
        0x1A => plain(0x08), // 7
        0x1B => plain(0x0C), // -
        0x1C => plain(0x09), // 8
        0x1D => plain(0x0B), // 0
        0x1E => plain(0x1B), // ]
        0x1F => plain(0x18), // O
        0x20 => plain(0x16), // U
        0x21 => plain(0x1A), // [
        0x22 => plain(0x17), // I
        0x23 => plain(0x19), // P
        0x24 => plain(0x1C), // Return
        0x25 => plain(0x26), // L
        0x26 => plain(0x24), // J
        0x27 => plain(0x28), // '
        0x28 => plain(0x25), // K
        0x29 => plain(0x27), // ;
        0x2A => plain(0x2B), // \
        0x2B => plain(0x33), // ,
        0x2C => plain(0x35), // /
        0x2D => plain(0x31), // N
        0x2E => plain(0x32), // M
        0x2F => plain(0x34), // .
        0x30 => plain(0x0F), // Tab
        0x31 => plain(0x39), // Space
        0x32 => plain(0x29), // `
        0x33 => plain(0x0E), // Delete (Backspace)
        0x35 => plain(0x01), // Escape

        // Modifiers.
        0x36 => match command {
            CommandKey::Control => extended(0x1D), // Right Command as right Ctrl
            CommandKey::Windows => extended(0x5C),
        },
        0x37 => match command {
            CommandKey::Control => plain(0x1D), // Left Command as left Ctrl
            CommandKey::Windows => extended(0x5B),
        },
        0x38 => plain(0x2A),    // Left Shift
        0x39 => plain(0x3A),    // Caps Lock
        0x3A => plain(0x38),    // Left Option as left Alt
        0x3B => plain(0x1D),    // Left Control
        0x3C => plain(0x36),    // Right Shift
        0x3D => extended(0x38), // Right Option as right Alt
        0x3E => extended(0x1D), // Right Control

        // Keypad.
        0x41 => plain(0x53),    // .
        0x43 => plain(0x37),    // *
        0x45 => plain(0x4E),    // +
        0x47 => plain(0x45),    // Clear, where Num Lock sits on a PC keyboard
        0x4B => extended(0x35), // /
        0x4C => extended(0x1C), // Enter
        0x4E => plain(0x4A),    // -
        0x52 => plain(0x52),    // 0
        0x53 => plain(0x4F),    // 1
        0x54 => plain(0x50),    // 2
        0x55 => plain(0x51),    // 3
        0x56 => plain(0x4B),    // 4
        0x57 => plain(0x4C),    // 5
        0x58 => plain(0x4D),    // 6
        0x59 => plain(0x47),    // 7
        0x5B => plain(0x48),    // 8
        0x5C => plain(0x49),    // 9

        // Function keys.
        0x7A => plain(0x3B),    // F1
        0x78 => plain(0x3C),    // F2
        0x63 => plain(0x3D),    // F3
        0x76 => plain(0x3E),    // F4
        0x60 => plain(0x3F),    // F5
        0x61 => plain(0x40),    // F6
        0x62 => plain(0x41),    // F7
        0x64 => plain(0x42),    // F8
        0x65 => plain(0x43),    // F9
        0x6D => plain(0x44),    // F10
        0x67 => plain(0x57),    // F11
        0x6F => plain(0x58),    // F12
        0x69 => extended(0x37), // F13 as Print Screen
        0x6B => plain(0x46),    // F14 as Scroll Lock

        // Navigation.
        0x72 => extended(0x52), // Help, where Insert sits on a PC keyboard
        0x73 => extended(0x47), // Home
        0x74 => extended(0x49), // Page Up
        0x75 => extended(0x53), // Forward Delete
        0x77 => extended(0x4F), // End
        0x79 => extended(0x51), // Page Down
        0x7B => extended(0x4B), // Left
        0x7C => extended(0x4D), // Right
        0x7D => extended(0x50), // Down
        0x7E => extended(0x48), // Up
        0x6E => extended(0x5D), // Context menu

        // JIS keys.
        0x5D => plain(0x7D), // Yen
        0x5E => plain(0x73), // Underscore

        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn letters_map_by_position() {
        assert_eq!(scancode(0x00, CommandKey::Control), plain(0x1E)); // A
        assert_eq!(scancode(0x0D, CommandKey::Control), plain(0x11)); // W
        assert_eq!(scancode(0x24, CommandKey::Control), plain(0x1C)); // Return
    }

    #[test]
    fn command_follows_the_setting() {
        assert_eq!(scancode(0x37, CommandKey::Control), plain(0x1D));
        assert_eq!(scancode(0x37, CommandKey::Windows), extended(0x5B));
        assert_eq!(scancode(0x36, CommandKey::Control), extended(0x1D));
        assert_eq!(scancode(0x36, CommandKey::Windows), extended(0x5C));
    }

    #[test]
    fn arrows_are_extended_and_keypad_digits_are_not() {
        assert_eq!(scancode(0x7B, CommandKey::Control), extended(0x4B)); // Left arrow
        assert_eq!(scancode(0x56, CommandKey::Control), plain(0x4B)); // Keypad 4
    }

    #[test]
    fn unknown_key_has_no_scancode() {
        assert_eq!(scancode(0x3F, CommandKey::Control), None); // Fn
        assert_eq!(scancode(0xFFFF, CommandKey::Control), None);
    }

    #[test]
    fn no_two_keys_share_a_scancode_except_the_control_keys() {
        let mut seen = std::collections::BTreeMap::new();
        for key in 0..=0x7Fu16 {
            let Some(code) = scancode(key, CommandKey::Windows) else {
                continue;
            };
            if let Some(other) = seen.insert(code.as_u16(), key) {
                panic!(
                    "mac keys {other:#x} and {key:#x} both map to scancode {:#x}",
                    code.as_u16()
                );
            }
        }
    }
}
