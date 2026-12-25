import AVFoundation
import UIKit

/// The microphone and camera, which Windows apps get only when the user shares them with a PC
/// and iOS allows it.
struct CaptureChoices: Equatable {
    var microphone = false
    var camera = false

    /// As the user left them for this PC. A new one starts without.
    init(host: String, defaults: UserDefaults = .standard) {
        let host = host.lowercased()
        guard !host.isEmpty else { return }
        microphone = defaults.bool(forKey: "microphone." + host)
        camera = defaults.bool(forKey: "camera." + host)
    }

    func save(host: String, defaults: UserDefaults = .standard) {
        let host = host.lowercased()
        defaults.set(microphone, forKey: "microphone." + host)
        defaults.set(camera, forKey: "camera." + host)
    }

    /// Asks for what iOS was not asked for before. Returns what it refuses, if anything.
    func request() async -> String? {
        if microphone, await !AVAudioApplication.requestRecordPermission() { return "microphone" }
        if camera, await !AVCaptureDevice.requestAccess(for: .video) { return "camera" }
        return nil
    }
}

/// How this app shares the speaker and microphone with others.
enum AudioSession {
    static func start(playback: Bool, microphone: Bool, removesEcho: Bool) {
        guard playback || microphone else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            if microphone {
                // The voice processing of the core removes the echo. This mode suits it.
                try session.setCategory(.playAndRecord, mode: removesEcho ? .videoChat : .default,
                                        options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP, .mixWithOthers])
            } else {
                try session.setCategory(.playback, options: .mixWithOthers)
            }
            try session.setActive(true)
        } catch {
            NSLog("Kafes could not set up sound: \(error.localizedDescription)")
        }
    }

    static func stop() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
