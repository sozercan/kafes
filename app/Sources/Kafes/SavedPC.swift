import Foundation

/// A PC and account that connected before, to connect to again with one click. Passwords
/// and Microsoft sign-ins stay in Keychain.
struct SavedPC: Hashable {
    let host: String
    let username: String
    let domain: String

    var loginName: String { domain.isEmpty ? username : "\(domain)\\\(username)" }

    var account: String { Keychain.account(host: host, username: username, domain: domain) }

    var accountKey: String { account.lowercased() }

    func preferenceKey(_ name: String) -> String {
        #if os(macOS)
        // Punctuation in a user name or host:port must not alias another account.
        let fields = [host, domain, username].map { Data($0.lowercased().utf8).base64EncodedString() }
        return name + "." + fields.joined(separator: ".")
        #else
        return name + "." + accountKey
        #endif
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.accountKey == rhs.accountKey
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(accountKey)
    }

    private static let key = "savedPCs"

    static func all(in defaults: UserDefaults) -> [SavedPC] {
        (defaults.array(forKey: key) as? [[String: Any]] ?? []).compactMap { record in
            guard let host = record["host"] as? String, let username = record["username"] as? String,
                  !host.isEmpty, !username.isEmpty else { return nil }
            return SavedPC(host: host, username: username, domain: record["domain"] as? String ?? "")
        }
    }

    /// Kafes used to keep only the last connection. Start the list with it, before the next
    /// one replaces it.
    static func migrate(_ defaults: UserDefaults) {
        guard defaults.object(forKey: key) == nil else { return }
        var last: [String: String] = [:]
        for field in ["host", "username", "domain"] { last[field] = defaults.string(forKey: field) }
        defaults.set([last], forKey: key)
        set(all(in: defaults), in: defaults)
    }

    func save(in defaults: UserDefaults) {
        Self.set(Self.all(in: defaults).filter { $0 != self } + [self], in: defaults)
    }

    func remove(from defaults: UserDefaults) {
        Self.set(Self.all(in: defaults).filter { $0 != self }, in: defaults)
    }

    private static func set(_ pcs: [SavedPC], in defaults: UserDefaults) {
        let sorted = pcs.sorted { $0.sortKey.localizedStandardCompare($1.sortKey) == .orderedAscending }
        defaults.set(sorted.map { ["host": $0.host, "username": $0.username, "domain": $0.domain] }, forKey: key)
    }

    private var sortKey: String { "\(host) \(username) \(domain)" }
}
