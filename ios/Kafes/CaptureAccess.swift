import AVFoundation
import UIKit

/// The microphone and camera, which Windows apps get only when the user shares them with a PC
/// and iOS allows it.
struct CaptureChoices: Equatable {
    var microphone = false
    var camera = false

    init(microphone: Bool, camera: Bool) { (self.microphone, self.camera) = (microphone, camera) }

    /// As the user left them for this PC. A new one starts without.
    init(host: String, tailcat: Bool = false, defaults: UserDefaults = .standard) {
        guard !host.isEmpty else { return }
        microphone = defaults.bool(forKey: Self.key("microphone", host, tailcat))
        camera = defaults.bool(forKey: Self.key("camera", host, tailcat))
    }

    func save(host: String, tailcat: Bool = false, defaults: UserDefaults = .standard) {
        defaults.set(microphone, forKey: Self.key("microphone", host, tailcat))
        defaults.set(camera, forKey: Self.key("camera", host, tailcat))
    }

    /// The same name can lead to another PC through Tailcat.
    private static func key(_ device: String, _ host: String, _ tailcat: Bool) -> String {
        (tailcat ? "tailcatCapture." : "") + device + "." + host.lowercased()
    }

    /// Asks for what iOS was not asked for before. Returns what it refuses, if anything.
    func request() async -> String? {
        if microphone, await !AVAudioApplication.requestRecordPermission() { return "microphone" }
        if camera, await !AVCaptureDevice.requestAccess(for: .video) { return "camera" }
        return nil
    }
}

/// How to reach a PC, remembered for each.
enum TailcatRoute {
    /// Whether this looks like an address or a part of a pairing code, where the name of a PC
    /// belongs. Names have no "#". A long one can start in the same way, but it does not mix small
    /// and capital letters as the text of a key does.
    static func isAddress(_ host: String) -> Bool {
        if host.contains("#") { return true }
        return host.hasPrefix("tc") && host.count > 32 && !host.contains(".")
            && host.dropFirst(2).contains(where: \.isLowercase) && host.contains(where: \.isUppercase)
    }

    static func isUsed(host: String, defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: "tailcat." + host.lowercased())
    }

    static func setUsed(_ used: Bool, host: String, defaults: UserDefaults = .standard) {
        defaults.set(used, forKey: "tailcat." + host.lowercased())
    }

    /// Whether the PC has a new address and no connection since. It may still have to allow this device.
    static func isUnpaired(host: String, defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: "tailcatUnpaired." + host.lowercased())
    }

    static func setUnpaired(_ unpaired: Bool, host: String, defaults: UserDefaults = .standard) {
        defaults.set(unpaired, forKey: "tailcatUnpaired." + host.lowercased())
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
