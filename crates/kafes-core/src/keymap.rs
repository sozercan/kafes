//! macOS virtual keys and PC scancodes both name physical positions. Windows applies its layout.

use ironrdp::input::Scancode;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CommandKey {
    /// Send Ctrl so ⌘C, ⌘V and ⌘S work as they do on a Mac.
    Control,
    Windows,
}

// Indexed by macOS virtual key, eight keys per row. E0 is the PC extended prefix;
// zero means there is no PC equivalent. Command defaults to the Windows key.
const SCANCODES: [u16; 128] = [
    0x1E, 0x1F, 0x20, 0x21, 0x23, 0x22, 0x2C, 0x2D, // 00: A S D F H G Z X
    0x2E, 0x2F, 0x56, 0x30, 0x10, 0x11, 0x12, 0x13, // 08: C V ISO B Q W E R
    0x15, 0x14, 0x02, 0x03, 0x04, 0x05, 0x07, 0x06, // 10: Y T 1 2 3 4 6 5
    0x0D, 0x0A, 0x08, 0x0C, 0x09, 0x0B, 0x1B, 0x18, // 18: = 9 7 - 8 0 ] O
    0x16, 0x1A, 0x17, 0x19, 0x1C, 0x26, 0x24, 0x28, // 20: U [ I P Return L J '
    0x25, 0x27, 0x2B, 0x33, 0x35, 0x31, 0x32, 0x34, // 28: K ; \ , / N M .
    0x0F, 0x39, 0x29, 0x0E, 0, 0x01, 0xE05C, 0xE05B, // 30: Tab Space ` BS _ Esc RCmd LCmd
    0x2A, 0x3A, 0x38, 0x1D, 0x36, 0xE038, 0xE01D,
    0, // 38: Shift Caps Alt Ctrl RShift RAlt RCtrl Fn
    0, 0x53, 0, 0x37, 0, 0x4E, 0, 0x45, // 40: keypad _ . _ * _ + _ Clear
    0, 0, 0, 0xE035, 0xE01C, 0, 0x4A, 0, // 48: keypad _ _ _ / Enter _ - _
    0, 0, 0x52, 0x4F, 0x50, 0x51, 0x4B, 0x4C, // 50: keypad _ _ 0 1 2 3 4 5
    0x4D, 0x47, 0, 0x48, 0x49, 0x7D, 0x73, 0, // 58: keypad 6 7 _ 8 9 JIS-Yen JIS-Underscore _
    0x3F, 0x40, 0x41, 0x3D, 0x42, 0x43, 0, 0x57, // 60: F5 F6 F7 F3 F8 F9 _ F11
    0, 0xE037, 0, 0x46, 0, 0x44, 0xE05D, 0x58, // 68: _ PrtSc _ ScrollLock _ F10 Menu F12
    0, 0, 0xE052, 0xE047, 0xE049, 0xE053, 0x3E, 0xE04F, // 70: _ _ Ins Home PgUp Del F4 End
    0x3C, 0xE051, 0x3B, 0xE04B, 0xE04D, 0xE050, 0xE048, 0, // 78: F2 PgDn F1 ← → ↓ ↑ _
];

pub fn scancode(mac_key_code: u16, command: CommandKey) -> Option<Scancode> {
    let code = match (command, mac_key_code) {
        (CommandKey::Control, 0x36) => 0xE01D, // Right Ctrl
        (CommandKey::Control, 0x37) => 0x1D,   // Left Ctrl
        _ => *SCANCODES.get(usize::from(mac_key_code))?,
    };
    (code != 0).then(|| Scancode::from_u16(code))
}

/// Whether a key only changes what others do: Shift, Ctrl, Alt or the Windows key.
pub fn is_modifier(key: Scancode) -> bool {
    matches!(
        key.as_u16(),
        0x2A | 0x36 | 0x1D | 0xE01D | 0x38 | 0xE038 | 0xE05B | 0xE05C
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn plain(code: u8) -> Option<Scancode> {
        Some(Scancode::from_u8(false, code))
    }

    fn extended(code: u8) -> Option<Scancode> {
        Some(Scancode::from_u8(true, code))
    }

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
