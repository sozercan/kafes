import Foundation
import Security

/// A Mac has one client identity. Each PC has its own secret Tailcat address.
/// Neither belongs in the Windows host field, preferences or launcher records.
struct Tailcat {
    struct Tunnel {
        let helper: URL
        let input: String
        /// The public key of the server, which tells apart PCs that go by the same name.
        var serverKey: String?
        var entraSetup: String?
        var pendingPairing: String?
        var previousDevice: EntraEnrollment?
        /// Set if the PC may not know this Mac yet. Its user compares the number.
        var macNumber: String?

        var allowNote: String? {
            macNumber.map { "If Kafes Helper asks on the PC, allow this \(Tailcat.device): \($0)" }
        }
    }

    /// What Kafes Helper shows on the PC: its address, and what else the form needs.
    struct PairingCode {
        let address: String
        let pc: String
        let user: String
        let domain: String

        init?(_ text: String) {
            struct Details: Decodable {
                let pc: String
                let user: String
                let domain: String
            }
            let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "#")
            // The identity of an Entra PC also follows an address, and has no user.
            guard parts.count == 2, parts[0].hasPrefix("tc"), let data = Data(base64Encoded: String(parts[1])),
                  let details = try? JSONDecoder().decode(Details.self, from: data), !details.pc.isEmpty else { return nil }
            address = String(parts[0])
            (pc, user, domain) = (details.pc, details.user, details.domain)
        }
    }

    static var bundledHelper: URL? {
        #if os(iOS)
        // The app itself does what the helper does on the Mac.
        return TailcatTunnel.isAvailable ? URL(fileURLWithPath: "/") : nil
        #else
        guard #available(macOS 14, *) else { return nil }
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/KafesTailcat")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
        #endif
    }

    var helper: URL? = bundledHelper
    var read: (String) throws -> String? = Secrets.read
    var save: (String, String) throws -> Void = Secrets.save
    var clientID = Bundle.main.object(forInfoDictionaryKey: "KafesEntraClientID") as? String

    private static let clientAccount = "Mac identity"

    func publicKey() throws -> String {
        try identity().publicKey
    }

    func tunnel(
        host: String, address: String, isUnpaired: Bool = false, useEntra: Bool = false, savedSetup: String? = nil,
        confirmReplacement: (EntraEnrollment) -> Bool = { _ in false }
    ) throws -> Tunnel {
        guard let helper else { throw Self.unavailable }
        let account = "Server " + host.lowercased()
        let value = try address.isEmpty ? read(account) ?? "" : address
        guard value.utf8.count <= 4096 + 1 + 32768 else { throw Self.invalidAddress }
        let parts = value.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let server = String(parts[0])
        guard server.hasPrefix("tc"), server.utf8.count <= 4096,
              !server.contains(where: \.isWhitespace), !server.utf8.contains(0) else {
            throw Self.invalidAddress
        }
        let serverKey = try run(.validate(server))
        // A pasted pairing must never trigger password authentication. Password
        // accounts on an already paired PC can reuse just its saved address.
        let setup: String?
        var previous: EntraEnrollment?
        if useEntra {
            let supplied = parts.count == 2 ? String(parts[1]) : nil
            if !address.isEmpty, supplied == nil, let savedSetup {
                previous = try EntraEnrollment.savedDevice(savedSetup, host: host)
            }
            setup = try EntraEnrollment.setup(
                host: host, supplied: supplied, saved: previous == nil ? savedSetup : nil,
                clientID: clientID, serverKey: serverKey, rediscovering: previous,
                confirmReplacement: { !address.isEmpty && confirmReplacement($0) }
            )
        } else {
            guard address.isEmpty || parts.count == 1 else {
                throw SessionError(message: "Choose Sign in with Microsoft Entra to use this pairing.")
            }
            setup = nil
        }
        let client = try identity()
        if !useEntra, !address.isEmpty { try save(account, value) }
        // A cancelled sign-in or failed TLS handshake must leave a working pairing intact.
        return Tunnel(
            helper: helper, input: server + "\n" + client.json + "\n", serverKey: serverKey, entraSetup: setup,
            pendingPairing: useEntra && !address.isEmpty ? value : nil, previousDevice: previous,
            macNumber: address.isEmpty && !isUnpaired ? nil : Self.number(client.publicKey)
        )
    }

    /// Kafes Helper shows the same part of the key.
    static func number(_ publicKey: String) -> String {
        let digits = publicKey.dropFirst("nodekey:".count)
        return stride(from: 0, to: 16, by: 4).map { digits.dropFirst($0).prefix(4) }.joined(separator: " ")
    }

    func rememberPairing(_ tunnel: Tunnel, host: String) throws {
        if let value = tunnel.pendingPairing { try save("Server " + host.lowercased(), value) }
    }

    private func identity() throws -> (json: String, publicKey: String) {
        guard helper != nil else { throw Self.unavailable }
        let saved = try read(Self.clientAccount)
        let json = try saved ?? run(.generate)
        guard !json.contains("\n"), let fields = try? JSONDecoder().decode([String: String].self, from: Data(json.utf8)),
              let key = fields["public_key"], key.hasPrefix("nodekey:"), key.count == 72 else {
            throw SessionError(message: "Could not read this \(Self.device)’s Tailcat identity.")
        }
        if saved == nil { try save(Self.clientAccount, json) }
        return (json, key)
    }

    #if os(iOS)
    private static let device = "device"
    private static let unavailable = SessionError(message: "This copy of Kafes was built without Tailcat. Install Go on the Mac and build it again.")
    #else
    private static let device = "Mac"
    private static let unavailable = SessionError(message: "This build needs the Tailcat helper and macOS 14 or later.")
    #endif
    private static let invalidAddress = SessionError(message: "Enter the complete Tailcat address starting with tc.")

    enum Operation { case generate, validate(String) }

    /// Only local operations run here. Network I/O runs on the session thread.
    private func run(_ operation: Operation) throws -> String {
        guard let helper else { throw Self.unavailable }
        #if os(iOS)
        if let output = TailcatTunnel.run(operation) { return output }
        #else
        let process = Process()
        let stdin = Pipe()
        let stdout = Pipe()
        process.executableURL = helper
        switch operation {
        case .generate: process.arguments = ["generate"]
        case .validate: process.arguments = ["validate"]
        }
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        // waitUntilExit() can take tens of milliseconds to notice a helper that already exited.
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        // Writing to a helper that is already gone must not end Kafes. Its exit status says that it failed.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        if case let .validate(input) = operation { try? stdin.fileHandleForWriting.write(contentsOf: Data((input + "\n").utf8)) }
        try stdin.fileHandleForWriting.close()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        exited.wait()
        if process.terminationStatus == 0 {
            return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .newlines)
        }
        #endif
        switch operation {
        case .generate: throw SessionError(message: "Could not create a Tailcat identity.")
        case .validate: throw Self.invalidAddress
        }
    }

    private enum Secrets {
        static func query(_ account: String) -> [CFString: Any] {
            [
                kSecClass: kSecClassGenericPassword,
                kSecAttrService: "dev.kafes.Kafes.Tailcat",
                kSecAttrAccount: account,
            ]
        }

        static func read(_ account: String) throws -> String? {
            var request = query(account)
            request[kSecReturnData] = true
            var result: CFTypeRef?
            let status = SecItemCopyMatching(request as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
                throw SessionError(message: "Could not read Tailcat settings from Keychain.")
            }
            return value
        }

        static func save(_ account: String, _ value: String) throws {
            let attributes = [kSecValueData: Data(value.utf8)]
            let request = query(account)
            var status = SecItemAdd(request.merging(attributes) { _, new in new } as CFDictionary, nil)
            // A concurrent first use must never replace an already paired identity.
            if status == errSecDuplicateItem, account != clientAccount {
                status = SecItemUpdate(request as CFDictionary, attributes as CFDictionary)
            }
            guard status == errSecSuccess else {
                throw SessionError(message: "Could not save Tailcat settings in Keychain.")
            }
        }
    }
}
