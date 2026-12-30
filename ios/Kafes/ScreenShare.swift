import CKafes
import ReplayKit
import SwiftUI

/// Shares the screen of this device as a camera. Only the user can start that, with a button of iOS.
struct ScreenShare: View {
    /// Without the app group of its extension, which it gets when it is signed, Kafes cannot do this.
    static let isAvailable: Bool = {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "KafesAppGroup") as? String, !group.isEmpty else { return false }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) != nil
    }()

    @EnvironmentObject private var connection: Connection
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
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
                    Text("Others can see everything on this screen, including notifications, without device audio. **Done** only closes these instructions. Stop the broadcast with the button above or in the status bar.")
                    Text("Without sound or the microphone in Kafes, iOS pauses Kafes some time after you leave it, and sharing ends a minute later.")
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .padding(24)
            }
            .navigationTitle("Share Screen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .task(id: scenePhase == .background) {
            // iOS does not tell when its button is tapped. So the invitation is there for as long
            // as this sheet. Each start uses it up, and the user can start again from here.
            // It lasts ten seconds longer, as iOS counts down before it starts. With sound, the
            // app goes on in the background, where nobody sees the sheet.
            guard scenePhase != .background else { return }
            while !Task.isCancelled {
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
