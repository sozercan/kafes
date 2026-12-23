import Foundation
import Security

/// Saved Windows passwords, one per domain, user and host, in the login keychain. Like Windows,
/// Kafes ignores the case of all three, but Keychain does not.
enum Keychain {
    private static let service = "dev.kafes.Kafes"
    private static let migrationKey = "domainAccountMigration"
    private static let deletionKey = "pendingPasswordDeletions"

    struct Operations {
        var rename: (String, String) -> OSStatus = Keychain.renameAccount
        var remove: (String) -> OSStatus = Keychain.delete
        var read: (String) -> String? = Keychain.password
        var save: (String, String) -> Bool = Keychain.save
    }

    private static func query(account: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
    }

    static func account(host: String, username: String, domain: String) -> String {
        let user = domain.isEmpty ? username : "\(domain)\\\(username)"
        return "\(user)@\(host)"
    }

    /// Only the connection saved before upgrade identifies the owner of a legacy
    /// password. Keep that identity across retries if the Keychain is locked.
    private static func prepareMigration(defaults: UserDefaults) {
        guard defaults.object(forKey: migrationKey) == nil else { return }
        let host = defaults.string(forKey: "host") ?? ""
        let username = defaults.string(forKey: "username") ?? ""
        let domain = defaults.string(forKey: "domain") ?? ""
        // Domain-qualified saves introduced the audio and video preferences
        // in the same release. Later connections may have a separate local item.
        guard !domain.isEmpty, !host.isEmpty, !username.isEmpty,
              defaults.object(forKey: "audio") == nil, defaults.object(forKey: "video") == nil,
              defaults.object(forKey: "savePassword") as? Bool != false else {
            defaults.set(true, forKey: migrationKey)
            return
        }
        let legacy = account(host: host, username: username, domain: "")
        let scoped = account(host: host, username: username, domain: domain)
        defaults.set(["legacy": legacy, "scoped": scoped], forKey: migrationKey)
    }

    /// Resolve ownership before deleting anything. A duplicate means the local
    /// and domain accounts have separate passwords. Retry opt-outs after unlock.
    static func reconcileSavedAccounts(
        defaults: UserDefaults,
        forgetting accountToForget: String? = nil,
        rename: (String, String) -> OSStatus = renameAccount,
        remove: (String) -> OSStatus = delete
    ) {
        prepareMigration(defaults: defaults)
        var deletions = Set(defaults.stringArray(forKey: deletionKey) ?? [])
        if let accountToForget {
            deletions.insert(accountToForget)
            defaults.set(Array(deletions), forKey: deletionKey)
        }
        if let pending = defaults.dictionary(forKey: migrationKey),
           let legacy = pending["legacy"] as? String, let scoped = pending["scoped"] as? String {
            switch rename(legacy, scoped) {
            case errSecSuccess:
                deletions.remove(legacy)
                defaults.set(true, forKey: migrationKey)
            // It can still be there in another spelling, for a deletion below to find.
            case errSecItemNotFound, errSecDuplicateItem:
                defaults.set(true, forKey: migrationKey)
            default:
                // Neither account can be touched until the rename is resolved.
                break
            }
        }
        for account in deletions where !awaitingMigration(account, defaults: defaults) {
            let status = remove(account)
            if status == errSecSuccess || status == errSecItemNotFound {
                deletions.remove(account)
            }
        }
        defaults.set(Array(deletions), forKey: deletionKey)
    }

    private static func awaitingMigration(_ account: String, defaults: UserDefaults) -> Bool {
        guard let pending = defaults.dictionary(forKey: migrationKey) else { return false }
        return ["legacy", "scoped"].contains { (pending[$0] as? String).map { isSame($0, account) } == true }
    }

    private static func isSame(_ account: String, _ other: String) -> Bool {
        account.lowercased() == other.lowercased()
    }

    static func isPendingAccount(_ account: String, defaults: UserDefaults) -> Bool {
        awaitingMigration(account, defaults: defaults)
            || defaults.stringArray(forKey: deletionKey)?.contains { isSame($0, account) } == true
    }

    private static func renameAccount(_ old: String, _ new: String) -> OSStatus {
        SecItemUpdate(query(account: old) as CFDictionary, [kSecAttrAccount: new] as CFDictionary)
    }

    /// Which of the `saved` accounts are `account`, however they were typed. The same spelling comes first.
    static func spellings(of account: String, in saved: [String]) -> [String] {
        let same = saved.filter { isSame($0, account) }
        return same.filter { $0 == account } + same.filter { $0 != account }
    }

    private static func savedSpellings(of account: String) -> (status: OSStatus, accounts: [String]) {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        let saved = (result as? [[CFString: Any]] ?? []).compactMap { $0[kSecAttrAccount] as? String }
        return (status, spellings(of: account, in: saved))
    }

    static func password(account: String) -> String? {
        guard let saved = savedSpellings(of: account).accounts.first else { return nil }
        var query = query(account: saved)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func save(password: String, account: String) -> Bool {
        let data = Data(password.utf8)
        let saved = savedSpellings(of: account).accounts
        // Each spelling gets it, so that none keeps an old password.
        return (saved.isEmpty ? [account] : saved).allSatisfy { account in
            let query = query(account: account)
            let status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
            if status == errSecItemNotFound {
                var item = query
                item[kSecValueData] = data
                return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
            }
            return status == errSecSuccess
        }
    }

    @discardableResult
    static func delete(account: String) -> OSStatus {
        let (status, accounts) = savedSpellings(of: account)
        guard status == errSecSuccess else { return status }
        let results = accounts.map { SecItemDelete(query(account: $0) as CFDictionary) }
        return results.first { $0 != errSecSuccess && $0 != errSecItemNotFound } ?? (results.isEmpty ? errSecItemNotFound : errSecSuccess)
    }
}
