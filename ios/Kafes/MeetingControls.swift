import AVFoundation
import CKafes
import SwiftUI

/// The mic button reflects the device input, not Teams' separate mute setting.
struct MeetingControls: View {
    let appWindow: AppWindow
    let share: () -> Void
    @EnvironmentObject private var connection: Connection
    @State private var muted = AVAudioApplication.shared.isInputMuted
    @State private var preview = false

    private var teams: RemoteWindowInfo? {
        connection.apps.first { app in
            guard let id = connection.windows[app.id]?.appID else { return false }
            return Program.isSame(#"shell:AppsFolder\MSTeams_8wekyb3d8bbwe!MSTeams"#, as: id) || Program.isSame("ms-teams.exe", as: id)
        }
    }

    var body: some View {
        let capture = connection.settings?.choices.capture
        HStack(spacing: 4) {
            if capture?.microphone == true {
                Button(muted ? "Unmute Device Microphone" : "Mute Device Microphone", systemImage: muted ? "mic.slash.fill" : "mic.fill") {
                    do { try AVAudioApplication.shared.setInputMuted(!muted) }
                    catch { connection.problem = .init(title: "Could not change the microphone", message: error.localizedDescription) }
                    muted = AVAudioApplication.shared.isInputMuted
                }
                .foregroundStyle(muted ? Color.red : .white)
                .onReceive(NotificationCenter.default.publisher(for: AVAudioApplication.inputMuteStateChangeNotification)) { _ in
                    muted = AVAudioApplication.shared.isInputMuted
                }
                .frame(width: 44, height: 44)
            }
            if capture?.camera == true {
                Button("Camera Preview", systemImage: "video.fill") { preview.toggle() }
                    .frame(width: 44, height: 44)
                    .popover(isPresented: $preview) { CameraPreview().presentationCompactAdaptation(.popover) }
            }
            if let teams {
                Menu("Teams", systemImage: "person.2.fill") {
                    Button("Show Teams", systemImage: "macwindow") { connection.show(teams.id, in: appWindow) }
                    Button("Toggle Teams Microphone", systemImage: "mic") { shortcut("m", in: teams) }
                    Button("Toggle Teams Video", systemImage: "video") { shortcut("o", in: teams) }
                    Button("Raise or Lower Hand", systemImage: "hand.raised") { shortcut("k", in: teams) }
                }.frame(width: 44, height: 44)
            }
            if connection.presenting != nil {
                Button("Stop Sharing", systemImage: "stop.circle.fill") { connection.stopPresenting() }
                    .foregroundStyle(.red).frame(width: 44, height: 44)
            } else if connection.settings?.choices.extras.screen == true {
                Button("Share Screen…", systemImage: "rectangle.inset.filled.badge.record", action: share).frame(width: 44, height: 44)
            }
        }
        .labelStyle(.iconOnly).font(.title3)
    }

    private func shortcut(_ letter: Character, in app: RemoteWindowInfo) {
        guard teams?.id == app.id, let key = KeyCode.key(for: letter) else { return }
        connection.show(app.id, in: appWindow)
        let keys = [KeyCode.Modifier.control.rawValue, KeyCode.Modifier.shift.rawValue, key]
        for code in keys { connection.key(code, pressed: true, in: appWindow) }
        for code in keys.reversed() { connection.key(code, pressed: false, in: appWindow) }
    }
}

private struct CameraPreview: View {
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit().scaleEffect(x: -1, y: 1)
            } else {
                Label("Camera not in use", systemImage: "video.slash").foregroundStyle(.secondary)
            }
        }
        .frame(width: 240, height: 150)
        .task {
            let context = CIContext()
            while !Task.isCancelled {
                if let buffer = kafes_camera_preview() {
                    let frame = CIImage(cvPixelBuffer: buffer)
                    let scale = min(480 / frame.extent.width, 300 / frame.extent.height)
                    let small = frame.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                    image = context.createCGImage(small, from: small.extent)
                } else { image = nil }
                try? await Task.sleep(for: .milliseconds(125))
            }
        }
    }
}
