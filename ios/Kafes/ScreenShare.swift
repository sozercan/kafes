import ReplayKit
import SwiftUI

/// Shares the screen of this device as a camera. Only the user can start that, with a button of iOS.
struct ScreenShare: View {
    /// Without the app group of its extension, which it gets when it is signed, Kafes cannot do this.
    static let isAvailable: Bool = {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "KafesAppGroup") as? String, !group.isEmpty else { return false }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) != nil
    }()

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    BroadcastButton()
                        .frame(width: 72, height: 72)
                        .background(.tint, in: Circle())
                        .accessibilityLabel("Start or stop sharing")
                    Text("Tap the button and start the broadcast. Then choose **Kafes Screen** as the camera in the call.")
                    Text("Others can see everything on this screen, including notifications, until you stop it here or in the status bar. Without sound or the microphone in Kafes, their picture stands still while Kafes is in the background, but iOS goes on capturing.")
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
