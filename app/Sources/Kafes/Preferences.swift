import Foundation

/// Choices for every connection, all on until turned off in Settings.
enum Preference: String, CaseIterable {
    case dockIconPerApp, useAllDisplays, macFiles, trayIcons, commandAsControl, macTextShortcuts, audio, video

    func isOn(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: rawValue) == nil || defaults.bool(forKey: rawValue)
    }
}
