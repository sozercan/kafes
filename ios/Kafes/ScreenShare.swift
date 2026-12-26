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

    /// Counts the sheets.
    private static var latest = 0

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
                    Text("Others can see everything on this screen, including notifications, until you stop it here or in the status bar. Without sound or the microphone in Kafes, sharing ends a minute after you leave Kafes.")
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
        .task {
            // iOS does not tell when its button is tapped. So the invitation is there for as long
            // as this sheet. Each start uses it up, and the user can start again from here.
            Self.latest += 1
            while !Task.isCancelled {
                kafes_screen_invite(true)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        // iOS counts down before it starts.
        .onDisappear {
            let shown = Self.latest
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                // Another sheet has an invitation of its own.
                if shown == Self.latest { kafes_screen_invite(false) }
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
