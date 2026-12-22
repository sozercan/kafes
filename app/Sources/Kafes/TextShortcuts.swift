import AppKit
import Carbon.HIToolbox

/// The Windows keys for Mac shortcuts that move through text or delete words. Sent as they
/// are, ⌘← would become Ctrl+←, which moves by a word, and ⌥← would go back a page.
struct TextShortcut: Equatable {
    /// The Mac key code of the Windows key to press.
    let key: UInt16
    let control: Bool

    init?(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        switch (modifiers.intersection([.command, .option, .control]), Int(keyCode)) {
        case (.command, kVK_LeftArrow): (key, control) = (UInt16(kVK_Home), false)
        case (.command, kVK_RightArrow): (key, control) = (UInt16(kVK_End), false)
        case (.command, kVK_UpArrow): (key, control) = (UInt16(kVK_Home), true)
        case (.command, kVK_DownArrow): (key, control) = (UInt16(kVK_End), true)
        case (.option, kVK_LeftArrow), (.option, kVK_RightArrow), (.option, kVK_Delete), (.option, kVK_ForwardDelete):
            (key, control) = (keyCode, true)
        default: return nil
        }
    }

    /// Programs inside a terminal give these keys meanings of their own.
    static func isTerminal(appID: String) -> Bool {
        let id = appID.lowercased()
        if id.hasPrefix("microsoft.windowsterminal") { return true }
        let program = id.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init) ?? id
        return terminals.contains(program)
    }

    private static let terminals: Set<String> = [
        "windowsterminal.exe", "wt.exe", "conhost.exe", "cmd.exe", "powershell.exe", "pwsh.exe", "wsl.exe", "bash.exe",
        "mintty.exe", "putty.exe", "alacritty.exe", "wezterm-gui.exe",
    ]
}
