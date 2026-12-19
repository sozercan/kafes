import CKafes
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

    // Older setups omit the client when using the Rust default. An explicit
    // override equal to that default must still enforce the same subject.
    static let defaultClient = UUID(uuidString: String(cString: kafes_entra_default_client_id()))!

    var registration: UUID {
        guard let client, client != Self.empty, client != Self.placeholder else { return Self.defaultClient }
        return client
    }

    // A pasted address can carry a tentative previousClient until Rust has
    // verified the device. Only use it to look up a candidate for renewal.
    static func renewalClient(_ setup: String) -> UUID? {
        struct Selection: Decodable {
            let client: UUID?
            let previousClient: UUID?
        }
        guard let data = Data(base64Encoded: setup),
              let selection = try? JSONDecoder().decode(Selection.self, from: data) else { return nil }
        return selection.client ?? selection.previousClient ?? defaultClient
    }

    static func verified(_ value: String, host: String) throws -> Self {
        try decode(value, pc: String(host.prefix { $0 != ":" }), imported: false)
    }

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
        let saved = try verified(value, host: host)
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

/// Entra subjects are pairwise per client. A new registration needs consent
/// before it can share the saved PC account and its launchers.
struct EntraProfiles: Codable {
    let tenant: UUID
    var subjects: [String: String]

    init(enrollment: EntraEnrollment, profile: String) {
        tenant = enrollment.tenant
        subjects = [enrollment.registration.uuidString: profile]
    }

    static func load(for settings: ConnectionSettings, defaults: UserDefaults) throws -> Self? {
        guard let stored = defaults.object(forKey: "entraProfiles." + settings.accountKey) else { return nil }
        guard let data = stored as? Data else { throw mismatch }
        return try PropertyListDecoder().decode(Self.self, from: data)
    }

    static let mismatch = SessionError(message: "This Microsoft account differs from the one saved for this PC and user name.")

    // Old builds used one subject per user but shared the last registration
    // across every user on the PC. Only a matching sign-in proves a legacy
    // subject belongs to that registration.
    struct Check {
        private let candidate: EntraProfiles
        private let requiredSubject: String?
        let verificationSetup: String?

        init(_ profiles: EntraProfiles, verification: (setup: String, subject: String)? = nil) {
            candidate = profiles
            requiredSubject = verification?.subject
            verificationSetup = verification?.setup
        }

        func finish(previousSubject: String? = nil) throws -> EntraProfiles {
            guard previousSubject == requiredSubject else {
                throw SessionError(message: "Could not verify the saved account. Sign in with its original client ID in this version of Kafes before switching registrations.")
            }
            return candidate
        }
    }

    func save(for settings: ConnectionSettings, defaults: UserDefaults) throws {
        let data = try PropertyListEncoder().encode(self)
        let legacyKey = "entraProfile." + settings.accountKey
        // Older builds must still check their original subject on rollback.
        if defaults.object(forKey: legacyKey) == nil, let setup = settings.entraSetup {
            let client = try EntraEnrollment.verified(setup, host: settings.host).registration
            guard let subject = subjects[client.uuidString] else { throw Self.mismatch }
            defaults.set(subject, forKey: legacyKey)
        }
        defaults.set(data, forKey: "entraProfiles." + settings.accountKey)
    }
}
