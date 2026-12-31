import Foundation

/// Choices for every connection. All but one are on until turned off in Settings.
enum Preference: String, CaseIterable {
    case dockIconPerApp, useAllDisplays, macFiles, trayIcons, commandAsControl, macTextShortcuts, audio, removeEcho, video, gpuVideo
    /// Runs a program on the PC, so only when asked for.
    case windowsNotifications

    func isOn(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: rawValue) == nil ? self != .windowsNotifications : defaults.bool(forKey: rawValue)
    }
}
