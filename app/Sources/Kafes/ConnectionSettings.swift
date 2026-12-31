import Foundation
#if os(macOS)
import AVFoundation
#else
import CryptoKit
#endif

enum ClipboardMode: UInt32, CaseIterable {
    case off, text, full

    static func key(_ host: String) -> String { "clipboardMode." + host.lowercased() }

    static func saved(for host: String, defaults: UserDefaults) -> ClipboardMode {
        guard let stored = defaults.object(forKey: key(host)) as? UInt32 else { return .text }
        return ClipboardMode(rawValue: stored) ?? .text
    }

    func save(for host: String, defaults: UserDefaults) {
        defaults.set(Int(rawValue), forKey: Self.key(host))
    }

    var title: String {
        switch self {
        case .off: return "Off"
        case .text: return "Text only"
        #if os(macOS)
        case .full: return "Text, images and files"
        #else
        case .full: return "Text and images"
        #endif
        }
    }
}

struct DeviceSharing: Equatable {
    var microphone = false
    var camera = false
    #if os(macOS)
    /// A window or screen as another camera. macOS asks which one whenever an app starts it.
    var screen = false
    var folder: URL?
    var printer = false
    #endif
}

extension DeviceSharing {
    /// Direct and Tailcat can lead to different PCs with the same name.
    private static func keys(_ host: String, _ tailcat: Bool) -> (microphone: String, camera: String, screen: String) {
        let prefix = tailcat ? "tailcatCapture." : ""
        let pc = host.lowercased()
        return (prefix + "microphone." + pc, prefix + "camera." + pc, prefix + "screen." + pc)
    }

    init(host: String, tailcat: Bool = false, defaults: UserDefaults = .standard) {
        guard !host.isEmpty else { return }
        let keys = Self.keys(host, tailcat)
        microphone = defaults.bool(forKey: keys.microphone)
        camera = defaults.bool(forKey: keys.camera)
        #if os(macOS)
        screen = defaults.bool(forKey: keys.screen)
        #endif
    }

    func save(host: String, tailcat: Bool = false, defaults: UserDefaults = .standard) {
        let keys = Self.keys(host, tailcat)
        defaults.set(microphone, forKey: keys.microphone)
        defaults.set(camera, forKey: keys.camera)
        #if os(macOS)
        defaults.set(screen, forKey: keys.screen)
        #endif
    }
}

struct ConnectionSettings {
    enum Mode: String, CaseIterable {
        case apps, desktop
        mutating func toggle() { self = self == .desktop ? .apps : .desktop }
    }

    var host: String
    var username: String
    var password: String
    var domain = ""
    var mode = Mode.apps

    #if os(macOS)
    var commandAsControl: Bool
    /// No Network Level Authentication. Only for the mock host.
    var insecure: Bool
    /// The server certificates to accept.
    var serverTrust: ServerTrust = .firstUse
    var clipboard: ClipboardMode = .text
    var audio = true
    /// Keeps what the Mac plays out of its microphone.
    var removeEcho = true
    var video = true
    /// Paints H.264 pictures with the GPU rather than the CPU.
    var gpuVideo = true
    /// The notifications of all Windows apps, through a helper on the PC.
    var notifications = false
    var sharing = DeviceSharing()
    #else
    var choices = Choices(scalePercent: 200)
    var notifications: Bool { mode == .apps && choices.notifications }
    #endif

    /// The copies of files that Windows apps work on. Set while connected.
    var openedFiles: URL?
    var tunnel: Tailcat.Tunnel?
    var entraSetup: String? { tunnel?.entraSetup }
    /// Who signed in with a work account. Saved once Windows accepts it.
    var entraProfiles: EntraProfiles?
    #if os(macOS)
    var rememberEntra = false
    #else
    var savesPassword = true
    /// An explicit choice opens even when Windows restores other apps.
    enum Startup: Equatable {
        case automatic(String), requested(String)

        static func saved(_ program: String?) -> Self? {
            guard let program, !program.isEmpty else { return nil }
            return .automatic(program)
        }
    }
    var startup: Startup?
    /// No Network Level Authentication. Only for the mock host.
    var insecure = false
    #endif

    var pc: SavedPC { SavedPC(host: host, username: username, domain: domain) }
    /// Mock hosts have no access to saved programs or preferences.
    var persistentPC: SavedPC? { insecure ? nil : pc }
    var accountKey: String { pc.accountKey }

    /// Directly and through Tailcat, the same name can lead to different PCs.
    var filesKey: String {
        guard let tunnel else { return accountKey }
        #if os(macOS)
        return accountKey + "\n" + (tunnel.serverKey ?? tunnel.input)
        #else
        let address = String(tunnel.input.prefix { $0 != "\n" })
        return accountKey + "\n" + (TailcatTunnel.run(.validate(address)) ?? address)
        #endif
    }

    #if os(macOS)
    /// A retry may reuse the settings after an app permission has changed.
    func allowedSharing(
        status: (AVMediaType) -> AVAuthorizationStatus = AVCaptureDevice.authorizationStatus
    ) -> DeviceSharing {
        guard !insecure else { return DeviceSharing() }
        var allowed = sharing
        if allowed.microphone, status(.audio) != .authorized { allowed.microphone = false }
        if allowed.camera, status(.video) != .authorized { allowed.camera = false }
        return allowed
    }
    #else
    /// The same for what iOS keeps outside of Kafes, such as notifications. It names nothing.
    var destination: String {
        SHA256.hash(data: Data(filesKey.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
    #endif
}
