import Foundation
import Security

/// A Mac has one client identity. Each PC has its own secret Tailcat address.
/// Neither belongs in the Windows host field, preferences or launcher records.
struct Tailcat {
    struct Tunnel {
        let helper: URL
        let input: String
    }

    static var bundledHelper: URL? {
        guard #available(macOS 14, *) else { return nil }
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/KafesTailcat")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    var helper: URL? = bundledHelper
    var read: (String) throws -> String? = Secrets.read
    var save: (String, String) throws -> Void = Secrets.save

    private static let clientAccount = "Mac identity"

    func publicKey() throws -> String {
        try identity().publicKey
    }

    func tunnel(host: String, address: String) throws -> Tunnel {
        guard let helper else { throw Self.unavailable }
        let account = "Server " + host.lowercased()
        let value = try address.isEmpty ? read(account) ?? "" : address
        guard value.hasPrefix("tc"), value.utf8.count <= 4096,
              !value.contains(where: \.isWhitespace), !value.utf8.contains(0) else {
            throw Self.invalidAddress
        }
        _ = try run("validate", input: value)
        let client = try identity()
        if !address.isEmpty { try save(account, value) }
        return Tunnel(helper: helper, input: value + "\n" + client.json + "\n")
    }

    private func identity() throws -> (json: String, publicKey: String) {
        guard helper != nil else { throw Self.unavailable }
        let saved = try read(Self.clientAccount)
        let json = try saved ?? run("generate")
        guard !json.contains("\n"), let fields = try? JSONDecoder().decode([String: String].self, from: Data(json.utf8)),
              let key = fields["public_key"], key.hasPrefix("nodekey:"), key.count == 72 else {
            throw SessionError(message: "Could not read this Mac’s Tailcat identity.")
        }
        if saved == nil { try save(Self.clientAccount, json) }
        return (json, key)
    }

    private static let unavailable = SessionError(message: "This build needs the Tailcat helper and macOS 14 or later.")
    private static let invalidAddress = SessionError(message: "Enter the complete Tailcat address starting with tc.")

    /// Only local operations run here. Network I/O runs on the session thread.
    private func run(_ operation: String, input: String? = nil) throws -> String {
        guard let helper else { throw Self.unavailable }
        let process = Process()
        let stdin = Pipe()
        let stdout = Pipe()
        process.executableURL = helper
        process.arguments = [operation]
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
        if let input { try stdin.fileHandleForWriting.write(contentsOf: Data((input + "\n").utf8)) }
        try stdin.fileHandleForWriting.close()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw input == nil ? SessionError(message: "Could not create a Tailcat identity.") : Self.invalidAddress
        }
        return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .newlines)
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
