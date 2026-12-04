import CKafes
import Foundation

/// The TLS certificates a connection accepts from a PC. Windows signs its Remote Desktop
/// certificate itself, so Kafes trusts the one a PC presents the first time and remembers
/// it; a different certificate later stops the connection before the password is sent.
enum ServerTrust: Equatable {
    /// Nothing is known about the PC yet.
    case firstUse
    /// Only certificates a root the Mac trusts issued for the PC's name.
    case authority
    /// Only the certificate with this SHA-256 fingerprint, as 64 lowercase hex digits.
    case fingerprint(String)

    init?(kind: UInt32, sha256: String?) {
        switch Int(kind) {
        case KAFES_TRUST_FIRST_USE: self = .firstUse
        case KAFES_TRUST_AUTHORITY: self = .authority
        case KAFES_TRUST_FINGERPRINT:
            guard let sha256 else { return nil }
            self = .fingerprint(sha256)
        default: return nil
        }
    }

    var kind: UInt32 {
        switch self {
        case .firstUse: return UInt32(KAFES_TRUST_FIRST_USE)
        case .authority: return UInt32(KAFES_TRUST_AUTHORITY)
        case .fingerprint: return UInt32(KAFES_TRUST_FINGERPRINT)
        }
    }

    var sha256: String? {
        if case let .fingerprint(sha256) = self {
            return sha256
        }
        return nil
    }

    /// A fingerprint as people compare it: uppercase byte pairs separated by colons, on
    /// two lines.
    static func readable(_ sha256: String) -> String {
        let pairs = stride(from: 0, to: sha256.count, by: 2).map { offset -> String in
            let start = sha256.index(sha256.startIndex, offsetBy: offset)
            let end = sha256.index(start, offsetBy: 2, limitedBy: sha256.endIndex) ?? sha256.endIndex
            return sha256[start..<end].uppercased()
        }
        let half = (pairs.count + 1) / 2
        return [pairs[..<half], pairs[half...]]
            .filter { !$0.isEmpty }
            .map { $0.joined(separator: ":") }
            .joined(separator: "\n")
    }
}

/// The trust remembered for each PC, by the name or address it was reached at.
struct ServerTrustStore {
    private static let key = "serverCertificates"
    private static let authority = "authority"

    var defaults: UserDefaults = .standard

    func trust(host: String) -> ServerTrust {
        let saved = (defaults.dictionary(forKey: Self.key) as? [String: String])?[Self.normalized(host)]
        switch saved {
        case nil: return .firstUse
        case Self.authority: return .authority
        case let sha256?: return .fingerprint(sha256)
        }
    }

    func remember(_ trust: ServerTrust, host: String) {
        var saved = defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:]
        switch trust {
        case .firstUse: saved[Self.normalized(host)] = nil
        case .authority: saved[Self.normalized(host)] = Self.authority
        case let .fingerprint(sha256): saved[Self.normalized(host)] = sha256
        }
        defaults.set(saved, forKey: Self.key)
    }

    private static func normalized(_ host: String) -> String {
        host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
