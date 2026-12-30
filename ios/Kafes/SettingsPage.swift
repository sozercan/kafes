import SwiftUI

/// What the user chose for all PCs, and what one PC gets.
struct Choices: Equatable {
    /// Text on an iPhone is read from closer than on an iPad, but its pixels are also smaller.
    static let defaultScale = UIDevice.current.userInterfaceIdiom == .pad ? 200 : 250

    /// Only until Kafes ends, so nothing goes on being shared that the user forgot about.
    struct Extras: Equatable {
        var folder: URL?
        var printer = false
        var screen = false
    }

    var scalePercent = Self.defaultScale
    var audio = true
    var notifications = false
    var removesEcho = true
    var capture = DeviceSharing()
    var clipboard = ClipboardMode.text
    var extras = Extras()

    static func saved(host: String, tailcat: Bool, extras: Extras = Extras(), defaults: UserDefaults = .standard) -> Choices {
        Choices(
            scalePercent: defaults.object(forKey: "scalePercent") as? Int ?? defaultScale,
            audio: defaults.object(forKey: "audio") as? Bool ?? true,
            notifications: defaults.bool(forKey: "windowsNotifications"),
            removesEcho: defaults.object(forKey: "removesEcho") as? Bool ?? true,
            capture: DeviceSharing(host: host, tailcat: tailcat, defaults: defaults),
            clipboard: ClipboardMode.saved(for: host, defaults: defaults),
            extras: extras
        )
    }

    static func forget(host: String, defaults: UserDefaults = .standard) {
        for tailcat in [false, true] { DeviceSharing().save(host: host, tailcat: tailcat, defaults: defaults) }
        defaults.removeObject(forKey: ClipboardMode.key(host))
    }
}

/// The settings that the user changes most. They are saved at once.
struct SettingsPage<Header: View>: View {
    let host: String
    /// The same name can lead to another PC through Tailcat.
    let tailcat: Bool
    /// The app window that this belongs to, to connect again from.
    let appWindow: AppWindow
    @ViewBuilder let header: Header

    @EnvironmentObject private var connection: Connection
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("scalePercent") private var scalePercent = Choices.defaultScale
    @AppStorage("audio") private var audio = true
    @AppStorage("windowsNotifications") private var notifications = false
    @AppStorage("removesEcho") private var removesEcho = true
    @State private var capture: DeviceSharing
    @State private var clipboard: ClipboardMode
    @State private var choosesFolder = false
    /// `replacements` when the user began to choose a folder, which is only for the PC of that time.
    @State private var replacements = 0
    @State private var problem: String?

    init(host: String, tailcat: Bool, appWindow: AppWindow, @ViewBuilder header: () -> Header) {
        (self.host, self.tailcat, self.appWindow, self.header) = (host, tailcat, appWindow, header())
        let saved = Choices.saved(host: host, tailcat: tailcat)
        _capture = State(initialValue: saved.capture)
        _clipboard = State(initialValue: saved.clipboard)
    }

    private var extras: Binding<Choices.Extras> {
        Binding(get: { connection.extras(host: host, tailcat: tailcat) },
                set: { connection.setExtras($0, host: host, tailcat: tailcat) })
    }

    private var choices: Choices {
        Choices(scalePercent: scalePercent, audio: audio, notifications: notifications, removesEcho: removesEcho,
                capture: capture, clipboard: clipboard, extras: extras.wrappedValue)
    }

    /// Windows takes these only when Kafes connects.
    private var needsConnection: Bool {
        guard let settings = connection.settings, connection.phase == .connected else { return false }
        var next = choices
        if settings.mode == .desktop { next.notifications = settings.choices.notifications }
        return next != settings.choices
    }

    var body: some View {
        Form {
            if needsConnection {
                Section {
                    Button("Reconnect Now", systemImage: "arrow.clockwise", action: reconnect)
                        .accessibilityHint("Reconnect to \(host) to apply these changes.")
                } footer: {
                    Text("Windows takes your changes the next time that Kafes connects. Your apps stay open on the PC.")
                }
            }
            header
            Section {
                Picker("Size of text and buttons", selection: $scalePercent) {
                    ForEach([150, 200, 250, 300], id: \.self) { scale in
                        Text(scale == Choices.defaultScale ? "\(scale)% (Default)" : "\(scale)%").tag(scale)
                    }
                }
                Toggle("Play sound", isOn: $audio)
                Toggle("Windows notifications", isOn: $notifications)
            } header: {
                Text("All PCs")
            } footer: {
                Text("Larger sizes fit less of Windows on screen. Notifications require Windows Apps mode and run a small helper on the PC.")
            }
            Section {
                Picker("Clipboard", selection: $clipboard) {
                    ForEach(ClipboardMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Toggle("Microphone", isOn: $capture.microphone)
                if capture.microphone { Toggle("Remove echo", isOn: $removesEcho) }
                Toggle("Camera", isOn: $capture.camera)
            } header: {
                Text("Share with \(host)").padding(.top, 12)
            } footer: {
                Text("Clipboard sharing works both ways. Any app on the PC can use what you share while connected.")
                if capture.microphone { Text("Remove echo affects calls on all PCs. Turn it on when using speakers.") }
            }
            Section {
                if ScreenShare.isAvailable { Toggle("Screen as a camera", isOn: extras.screen) }
                Button {
                    replacements = connection.replacements[host.lowercased()] ?? 0
                    choosesFolder = true
                } label: {
                    LabeledContent("Folder", value: extras.wrappedValue.folder?.lastPathComponent ?? "None").contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Choose a folder Windows apps can read, change and delete files in.")
                if extras.wrappedValue.folder != nil {
                    Button("Stop Sharing the Folder", role: .destructive) { extras.wrappedValue.folder = nil }
                }
                Toggle("Printer", isOn: extras.printer)
            } header: {
                Text("Until you close Kafes")
            } footer: {
                Text("Windows apps can read, change and delete files in a shared folder.")
                if extras.wrappedValue.folder != nil {
                    Text(#"Open \\tsclient\Files in Windows File Explorer."#).textSelection(.enabled)
                }
                if extras.wrappedValue.printer { Text("Choose Kafes Printer in Windows to print or save a PDF here.") }
                if extras.wrappedValue.screen { Text("Use Share Screen in the Kafes menu to start a broadcast, then choose Kafes Screen as the camera.") }
            }
        }
        .modifier(PageWidth())
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .animation(reduceMotion ? nil : .default, value: needsConnection)
        .onChange(of: capture) { _, capture in capture.save(host: host, tailcat: tailcat) }
        // Another window can have got another PC for this name, which gets nothing that was chosen here.
        .onChange(of: connection.replacements[host.lowercased()]) {
            let saved = Choices.saved(host: host, tailcat: tailcat)
            (capture, clipboard) = (saved.capture, saved.clipboard)
        }
        .onChange(of: clipboard) { _, clipboard in
            clipboard.save(for: host, defaults: .standard)
        }
        .fileImporter(isPresented: $choosesFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case let .success(url):
                guard replacements == connection.replacements[host.lowercased()] ?? 0 else { return }
                extras.wrappedValue.folder = url
            case let .failure(error): problem = error.localizedDescription
            }
        }
        .alert("Could not change this", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {} message: {
            Text(problem ?? "")
        }
    }

    private func reconnect() {
        let choices = choices
        guard let destination = connection.settings?.destination else { return }
        Task {
            if let refused = await choices.capture.request() {
                problem = "Kafes cannot use the \(refused). Allow it in Settings → Apps → Kafes, or do not share it with this PC."
                return
            }
            dismiss()
            // Kafes can be connected to another PC by now, which does not get these.
            guard connection.settings?.destination == destination else { return }
            connection.reconnect(with: choices, from: appWindow)
        }
    }
}

/// Lines that fill an iPad are too long to follow.
struct PageWidth: ViewModifier {
    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 12, for: .scrollContent)
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
            .background(Color.page)
    }
}
