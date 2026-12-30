import CKafes
import ReplayKit
import SwiftUI

extension RemoteWindow {
    /// Only the selected root surface. Never composite a sibling, menu or local overlay.
    func presentationImage() -> CGImage? {
        guard independent, !isStale, !info.isMinimized, info.id != 0 else { return nil }
        return visibleImage()
    }

    /// Clip to what Windows shows, including when its bitmap and frame differ in size.
    func visibleImage() -> CGImage? {
        let frame = info.frame.cgRect
        guard let surface, !frame.isEmpty, let visible = info.visible?.cgRect else { return nil }
        let x = CGFloat(surface.width) / frame.width, y = CGFloat(surface.height) / frame.height
        let part = CGRect(x: (visible.minX - frame.minX) * x, y: (visible.minY - frame.minY) * y,
                          width: visible.width * x, height: visible.height * y).integral
        return surface.makeImage()?.cropping(to: part)
    }
}

/// Shares the screen of this device as a camera. Only the user can start that, with a button of iOS.
struct ScreenShare: View {
    /// Without the app group of its extension, which it gets when it is signed, Kafes cannot do this.
    static let canBroadcast: Bool = {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "KafesAppGroup") as? String, !group.isEmpty else { return false }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) != nil
    }()

    @EnvironmentObject private var connection: Connection
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var unavailable = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    if let window = connection.presenting {
                        Label(window.info.title, systemImage: "macwindow").font(.headline)
                        Button("Stop Sharing", role: .destructive) { connection.stopPresenting() }.buttonStyle(.bordered)
                    } else {
                        if !connection.isDesktop && connection.phase == .connected {
                            Text("Share One Window").font(.headline)
                            ForEach(connection.apps, id: \.id) { app in
                                if let window = connection.windows[app.id], window.independent, !app.isMinimized {
                                    Button(app.title, systemImage: "macwindow") {
                                        if connection.present(window) { dismiss() } else { unavailable = true }
                                    }.buttonStyle(.bordered)
                                }
                            }
                            Text("Only apps with separate Windows pictures can be shared. Choose Kafes Screen in your call. Sharing stops when you leave Kafes.")
                                .font(.footnote).foregroundStyle(.secondary)
                            Divider()
                        }
                        if Self.canBroadcast {
                            NavigationLink {
                                ScrollView { deviceBroadcast.padding(24) }.navigationTitle("Share Entire Device")
                            } label: {
                                Label("Share Entire Device", systemImage: "rectangle.inset.filled.badge.record")
                            }.buttonStyle(.bordered)
                        } else {
                            Text("Sharing the entire device requires the Broadcast extension and a shared app group.").foregroundStyle(.secondary)
                        }
                    }
                }
                .multilineTextAlignment(.center)
                .padding(24)
            }
            .navigationTitle("Share Screen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .alert("Cannot share this window", isPresented: $unavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Stop any device broadcast and make sure the window is still open, then try again.")
        }
    }

    private var deviceBroadcast: some View {
        VStack(spacing: 16) {
            BroadcastButton()
                .frame(width: 72, height: 72)
                .background(.tint, in: Circle())
                .accessibilityLabel("Start or stop sharing")
            if connection.phase == .connected {
                Text("Tap the button and start the broadcast. Then choose **Kafes Screen** as the camera in the call.")
                Text("In Teams, choose **Share → Content from camera**. If it’s missing, enable Camera in Kafes Settings too.")
            } else {
                Text("Kafes is reconnecting. You can stop sharing now, and start again once it is back.")
            }
            Text("Others can see everything on this screen, including notifications, without device audio. Closing these instructions does not stop the broadcast. Stop it with the button above or in the status bar.")
            Text("Without sound or the microphone in Kafes, iOS pauses Kafes some time after you leave it, and sharing ends a minute later.")
                .foregroundStyle(.secondary)
        }
        .task(id: scenePhase == .background) {
            // iOS does not tell when its button is tapped. So the invitation is there for as long
            // as the whole-device picker. Choosing a single window never invites ReplayKit.
            // It lasts ten seconds longer, as iOS counts down before it starts. With sound, the
            // app goes on in the background, where nobody sees the sheet.
            guard scenePhase != .background else { return }
            while !Task.isCancelled && connection.presenting == nil {
                if connection.phase == .connected { kafes_screen_invite(true) }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private struct BroadcastButton: UIViewRepresentable {
        func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
            let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 72, height: 72))
            picker.preferredExtension = Bundle.main.bundleIdentifier.map { $0 + ".Broadcast" }
            // The sound of the call would come back to those in it.
            picker.showsMicrophoneButton = false
            picker.tintColor = .white
            return picker
        }

        func updateUIView(_ picker: RPSystemBroadcastPickerView, context: Context) {}
    }
}
