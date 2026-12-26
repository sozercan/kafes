import SwiftUI

/// Choices that apply to every PC.
struct SettingsView: View {
    @AppStorage(Preference.dockIconPerApp.rawValue) private var dockIconPerApp = true
    @AppStorage(Preference.useAllDisplays.rawValue) private var useAllDisplays = true
    @AppStorage(Preference.macFiles.rawValue) private var macFiles = true
    @AppStorage(Preference.trayIcons.rawValue) private var trayIcons = true
    @AppStorage(Preference.commandAsControl.rawValue) private var commandAsControl = true
    @AppStorage(Preference.macTextShortcuts.rawValue) private var macTextShortcuts = true
    @AppStorage(Preference.audio.rawValue) private var audio = true
    @AppStorage(Preference.removeEcho.rawValue) private var removeEcho = true
    @AppStorage(Preference.video.rawValue) private var video = true
    @AppStorage(Preference.windowsNotifications.rawValue) private var windowsNotifications = false

    static func makeWindow() -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView()))
        window.title = "Settings"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }

    var body: some View {
        Form {
            Section("Windows Apps") {
                Toggle("Show each app in the Dock", isOn: $dockIconPerApp)
                Toggle("Use all displays", isOn: $useAllDisplays)
                Toggle(isOn: $macFiles) {
                    Text("Open Mac files in Windows apps")
                    Text("Windows gets a copy of each file you open. Changes it saves go back to the original.")
                }
            }
            Section("Notifications") {
                Toggle(isOn: $trayIcons) {
                    Text("Show tray icons in the menu bar")
                    Text("Their balloons appear as Mac notifications.")
                }
                Toggle(isOn: $windowsNotifications) {
                    Text("Show the notifications of all Windows apps")
                    Text("Kafes copies a small helper to the PC and runs it while you’re connected.")
                }
                // The helper travels in the same folder.
                .disabled(!macFiles)
            }
            Section("Keyboard") {
                Toggle("Send ⌘ as Ctrl", isOn: $commandAsControl)
                Toggle(isOn: $macTextShortcuts) {
                    Text("Mac text editing shortcuts")
                    Text("⌘ or ⌥ with an arrow key and ⌥⌫ work as in Mac apps, except in terminals.")
                }
                .disabled(!commandAsControl)
            }
            Section {
                Toggle("Play Windows audio on this Mac", isOn: $audio)
                Toggle(isOn: $removeEcho) {
                    Text("Remove echo from the microphone")
                    Text("For calls without headphones. Other Mac apps play more quietly while Windows records.")
                }
                Toggle("Hardware H.264 decoding", isOn: $video)
            } header: {
                Text("Audio and Video")
            } footer: {
                Text("Changes apply the next time you connect.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize()
    }
}
