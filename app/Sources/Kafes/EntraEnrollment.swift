import Foundation
import Security

/// A verified PC is bound to either the Tailcat server key or an administrator's
/// P2P issuer certificate. Imported data never chooses the Microsoft client ID.
struct EntraEnrollment: Codable {
    let pc: String
    let tenant: UUID
    let device: UUID
    let issuer: Data?
    let serverKey: String?
    private var client: UUID?

    private static let empty = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
    private static let placeholder = UUID(uuidString: "12345678-1234-1234-1234-123456789012")!

    private static func decode(_ value: String, pc: String, imported: Bool) throws -> Self {
        let invalid = SessionError(message: "Invalid Entra PC identity. Check the Windows computer name and Tailcat address.")
        guard value.utf8.count <= 32768, let data = Data(base64Encoded: value),
              let identity = try? JSONDecoder().decode(Self.self, from: data),
              identity.pc.lowercased() == pc.lowercased(),
              identity.tenant != empty, identity.device != empty else { throw invalid }
        if let issuer = identity.issuer {
            guard identity.serverKey == nil, SecCertificateCreateWithData(nil, issuer as CFData) != nil else { throw invalid }
        } else {
            // A pasted suffix must always be a complete administrator pairing.
            guard !imported, let key = identity.serverKey, key.hasPrefix("nodekey:"), key.count == 72 else { throw invalid }
        }
        return identity
    }

    // A newly pasted address may belong to a rebuilt PC. Check the actual
    // identity returned by the core before presenting Microsoft sign-in.
    func verifyDiscovery(_ value: String, confirm: (Self) -> Bool) throws {
        let discovered = try Self.decode(value, pc: pc, imported: false)
        guard issuer == nil, discovered.issuer == nil else {
            throw SessionError(message: "This PC requires its enrolled signing certificate.")
        }
        if tenant != discovered.tenant || device != discovered.device || serverKey != discovered.serverKey {
            guard confirm(discovered) else {
                throw SessionError(message: "The PC identity changed. Kafes kept the previous settings.")
            }
        }
    }

    static func savedDevice(_ value: String, host: String) throws -> Self? {
        let pc = String(host.prefix { $0 != ":" })
        let saved = try decode(value, pc: pc, imported: false)
        return saved.issuer == nil ? saved : nil
    }

    static func setup(
        host: String, supplied: String?, saved: String?, clientID: String?, serverKey: String? = nil,
        rediscovering: Self? = nil, confirmReplacement: (Self) -> Bool = { _ in false }
    ) throws -> String {
        let parts = host.split(separator: ":", omittingEmptySubsequences: false)
        guard let name = parts.first, (1...63).contains(name.utf8.count),
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
              name.contains(where: \.isLetter), name.first != "-", name.last != "-",
              parts.count == 1 || (parts.count == 2 && (UInt16(parts[1]) ?? 0) > 0) else {
            throw SessionError(message: "Enter the Windows computer name, optionally followed by a port.")
        }
        let pc = String(name)
        let previous = try saved.map { try decode($0, pc: pc, imported: false) }
        let identity = try supplied.map { try decode($0, pc: pc, imported: true) } ?? previous
        if identity?.issuer == nil {
            guard let serverKey, serverKey.hasPrefix("nodekey:"), serverKey.count == 72 else {
                throw SessionError(message: "Could not read the Tailcat server key.")
            }
            if let identity, identity.serverKey != serverKey {
                throw SessionError(message: "The saved Tailcat server changed. Verify and paste the PC’s address again.")
            }
        }
        let sameDevice = previous?.tenant == identity?.tenant && previous?.device == identity?.device
        if let previous, let identity,
           !sameDevice || identity.issuer != previous.issuer || identity.serverKey != previous.serverKey,
           !confirmReplacement(identity) {
            throw SessionError(message: "The PC identity changed. Kafes kept the previous settings.")
        }
        var client: UUID?
        // Never take a client ID from an imported pairing. Omit it to use the
        // core's default unless the build or a verified prior connection set one.
        if let clientID, clientID != placeholder.uuidString {
            guard let id = UUID(uuidString: clientID), id != empty else {
                throw SessionError(message: "This build has an invalid Kafes Entra client ID.")
            }
            client = id
        } else if sameDevice, let verified = previous?.client, verified != empty, verified != placeholder {
            client = verified
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if var identity {
            identity.client = client
            return try encoder.encode(identity).base64EncodedString()
        }
        // The core reuses a verified registration only if the discovered IDs match.
        var request = ["pc": pc]
        request["serverKey"] = serverKey
        request["client"] = client?.uuidString
        if client == nil, let previous = rediscovering, let verified = previous.client,
           verified != empty, verified != placeholder {
            request["previousClient"] = verified.uuidString
            request["previousTenant"] = previous.tenant.uuidString
            request["previousDevice"] = previous.device.uuidString
        }
        return try encoder.encode(request).base64EncodedString()
    }
}
