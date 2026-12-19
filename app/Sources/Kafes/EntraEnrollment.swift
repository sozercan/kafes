import Foundation
import Security

/// The administrator supplies the PC identity with the Tailcat address, independently
/// of the TLS peer. Only the Mac app chooses the client used for Microsoft sign-in.
struct EntraEnrollment: Codable {
    let pc: String
    let tenant: UUID
    let device: UUID
    let issuer: Data
    private var client: UUID?

    private static let empty = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
    private static let placeholder = UUID(uuidString: "12345678-1234-1234-1234-123456789012")!

    private static func decode(_ value: String, host: String) throws -> Self {
        guard value.utf8.count <= 32768, let data = Data(base64Encoded: value),
              let identity = try? JSONDecoder().decode(Self.self, from: data),
              identity.tenant != empty, identity.device != empty,
              SecCertificateCreateWithData(nil, identity.issuer as CFData) != nil else {
            throw SessionError(message: "Invalid PC identity. Paste the complete pairing from windows/pair.ps1.")
        }
        let parts = host.split(separator: ":", omittingEmptySubsequences: false)
        guard let name = parts.first, (1...63).contains(name.utf8.count),
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
              name.contains(where: \.isLetter), name.first != "-", name.last != "-",
              parts.count == 1 || (parts.count == 2 && (UInt16(parts[1]) ?? 0) > 0),
              name.lowercased() == identity.pc.lowercased() else {
            throw SessionError(message: "Enter the exact Windows computer name for this pairing, optionally followed by a port.")
        }
        return identity
    }

    static func setup(
        host: String, supplied: String?, saved: String?, clientID: String?,
        confirmReplacement: (Self) -> Bool = { _ in false }
    ) throws -> String {
        let previous = try saved.map { try decode($0, host: host) }
        guard var identity = try supplied.map({ try decode($0, host: host) }) ?? previous else {
            throw SessionError(message: "Paste the pairing from windows/pair.ps1 in Tailcat to sign in with Microsoft Entra.")
        }
        let sameDevice = previous?.tenant == identity.tenant && previous?.device == identity.device
        if let previous, !sameDevice || identity.issuer != previous.issuer, !confirmReplacement(identity) {
            throw SessionError(message: "The PC identity changed. Kafes kept the previous pairing.")
        }
        // Never take a client ID from an imported pairing. Omit it to use the
        // core's default unless the build or a verified prior connection set one.
        if let clientID, clientID != placeholder.uuidString {
            guard let client = UUID(uuidString: clientID), client != empty else {
                throw SessionError(message: "This build has an invalid Kafes Entra client ID.")
            }
            identity.client = client
        } else if sameDevice, let verified = previous?.client, verified != empty, verified != placeholder {
            identity.client = verified
        } else {
            identity.client = nil
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(identity).base64EncodedString()
    }
}
