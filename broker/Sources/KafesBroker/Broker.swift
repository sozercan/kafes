import AppKit
import AuthenticationServices
import MSAL

/// This build exercises the public MSAL API in isolation. It never uses the
/// browser client's default registration or chooses a callback on its behalf.
struct BrokerConfiguration {
    let client: UUID
    let redirect: String

    init(info: [String: Any], keychainGroups: [String]) throws {
        let id = (info["KafesEntraClientID"] as? String).flatMap(UUID.init(uuidString:))
        let bundle = info["CFBundleIdentifier"] as? String ?? ""
        let redirect = info["KafesEntraRedirectURI"] as? String
        var issues = [String]()
        if id == nil || id == .zero || id == UUID(uuidString: "63896e48-3d27-4ce2-9968-610b4af62c5d") {
            issues.append("Set KafesEntraClientID to an approved Kafes public client ID.")
        }
        if bundle.isEmpty || redirect != "msauth.\(bundle)://auth" {
            issues.append("The configured callback is incompatible with this app’s native MSAL broker.")
        }
        if !keychainGroups.contains(where: { $0.hasSuffix(".com.microsoft.identity.universalstorage") }) {
            issues.append("Sign the check with a Kafes profile that permits the MSAL Keychain group.")
        }
        guard issues.isEmpty, let id, let redirect else { throw CheckError(issues.joined(separator: "\n")) }
        self.client = id
        self.redirect = redirect
    }

    static func current() throws -> Self {
        let groups = SecTaskCreateFromSelf(nil).flatMap {
            SecTaskCopyValueForEntitlement($0, "keychain-access-groups" as CFString, nil) as? [String]
        }
        return try Self(info: Bundle.main.infoDictionary ?? [:], keychainGroups: groups ?? [])
    }
}

extension UUID {
    fileprivate static let zero = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
}

struct CheckError: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    init(_ message: String) { self.message = message }

    // MSAL errors may include request parameters or account information.
    static func describe(_ error: Error) -> String {
        if let failure = error as? CheckError { return failure.message }
        let error = error as NSError
        guard error.domain == MSALErrorDomain else { return "Could not complete the broker check." }
        switch error.code {
        case MSALError.userCanceled.rawValue: return "Sign-in cancelled."
        case MSALError.interactionRequired.rawValue: return "Microsoft requires interactive sign-in. Choose Sign In."
        default:
            return
                "Microsoft sign-in failed (MSAL \(error.code)). Check the registration, RDP permission and sign-in policy."
        }
    }
}

struct BrokerTarget {
    let tenant: UUID
    let username: String
    let resource: URL

    init(tenant: String, username: String, pc: String) throws {
        guard let id = UUID(uuidString: tenant), id != .zero else { throw CheckError("Enter a tenant UUID.") }
        guard username.split(separator: "@", omittingEmptySubsequences: false).count == 2,
            !username.hasPrefix("@"), !username.hasSuffix("@"),
            username.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
        else {
            throw CheckError("Enter the account’s work email address.")
        }
        // The same host-name resource used by IronRDP. Never accept an
        // arbitrary scope, authority or remote URL from the form.
        guard (1...63).contains(pc.utf8.count), !pc.hasPrefix("-"), !pc.hasSuffix("-"),
            pc.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
            pc.contains(where: \.isLetter),
            let url = URL(string: "ms-device-service://termsrv.wvd.microsoft.com/name/\(pc)/user_impersonation")
        else {
            throw CheckError("Enter the Windows computer name without a port.")
        }
        self.tenant = id
        self.username = username
        self.resource = url
    }

    func validate(tenantID: String?, account: String?, scopes: [String], scheme: String, expires: Date?) throws {
        guard tenantID.flatMap(UUID.init(uuidString:)) == tenant,
            account?.caseInsensitiveCompare(username) == .orderedSame
        else {
            throw CheckError("Microsoft returned another tenant or work account.")
        }
        guard scheme.lowercased() == "pop", let expires, expires > Date(),
            scopes.contains(where: { $0.caseInsensitiveCompare(resource.absoluteString) == .orderedSame })
        else {
            throw CheckError("Microsoft did not grant a current proof-of-possession token for this PC.")
        }
    }
}

/// MSAL signs its HTTP proof with a fresh, non-persistent key. Verify that
/// signature locally. Never extract the enclosed access token or pass the
/// signed HTTP request to IronRDP as an RDP assertion.
struct BrokerProof {
    let publicKey: SecKey
    let scheme: MSALAuthenticationSchemePop

    init(resource: URL) throws {
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary
        guard let key = SecKeyCreateRandomKey(attributes, nil) else {
            throw CheckError("Could not generate a signing key.")
        }
        try self.init(resource: resource, key: key)
    }

    init(resource: URL, key: SecKey) throws {
        guard let publicKey = SecKeyCopyPublicKey(key),
            let scheme = MSALAuthenticationSchemePop(
                httpMethod: .GET, request: resource, nonce: nil, additionalParameters: nil,
                externalKeyPair: try MSALExternalKeyPair(privateKey: key, publicKey: publicKey)
            )
        else { throw CheckError("Could not create the temporary signing key.") }
        self.publicKey = publicKey
        self.scheme = scheme
    }

    func verify(_ proof: String) throws {
        let parts = proof.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts.contains(where: \.isEmpty),
            let signature = Data(
                base64Encoded: parts[2].replacingOccurrences(of: "-", with: "+")
                    .replacingOccurrences(of: "_", with: "/")
                    + String(repeating: "=", count: (4 - parts[2].count % 4) % 4)),
            SecKeyVerifySignature(
                publicKey, .rsaSignatureMessagePKCS1v15SHA256,
                Data(proof[..<parts[1].endIndex].utf8) as CFData, signature as CFData, nil)
        else {
            throw CheckError("MSAL did not return a proof signed by this request’s key.")
        }
    }
}

@MainActor
final class Broker {
    private let app: MSALPublicClientApplication
    private let target: BrokerTarget

    init(configuration: BrokerConfiguration, target: BrokerTarget) throws {
        let url = URL(string: "https://login.microsoftonline.com/\(target.tenant.uuidString.lowercased())")!
        guard ASAuthorizationSingleSignOnProvider(identityProvider: url).canPerformAuthorization else {
            throw CheckError("Enable the Company Portal Enterprise SSO plug-in on this Mac.")
        }
        let config = MSALPublicClientApplicationConfig(
            clientId: configuration.client.uuidString.lowercased(), redirectUri: configuration.redirect,
            authority: try MSALAADAuthority(url: url)
        )
        app = try MSALPublicClientApplication(configuration: config)
        self.target = target
    }

    func check(silent: Bool, presenter: NSViewController) async throws -> Bool {
        let proof = try await Task.detached { [target] in try BrokerProof(resource: target.resource) }.value
        try Task.checkCancellation()
        let scopes = [target.resource.absoluteString]
        let result: MSALResult
        if silent {
            let filter = MSALAccountEnumerationParameters(identifier: nil, username: target.username)
            let matches = try await app.accountsFromDevice(for: filter).filter {
                $0.username?.caseInsensitiveCompare(target.username) == .orderedSame
            }
            guard matches.count == 1, let account = matches.first, let id = account.identifier, !id.isEmpty else {
                throw CheckError("Could not identify one cached account. Choose Sign In first.")
            }
            try Task.checkCancellation()
            let parameters = MSALSilentTokenParameters(scopes: scopes, account: account)
            parameters.authenticationScheme = proof.scheme
            parameters.forceRefresh = true
            parameters.allowUsingLocalCachedRtWhenSsoExtFailed = false
            result = try await app.acquireTokenSilent(with: parameters)
            guard result.account.identifier == id else { throw CheckError("The cached Microsoft account changed.") }
        } else {
            let web = MSALWebviewParameters(authPresentationViewController: presenter)
            let parameters = MSALInteractiveTokenParameters(scopes: scopes, webviewParameters: web)
            parameters.loginHint = target.username
            parameters.authenticationScheme = proof.scheme
            result = try await app.acquireToken(with: parameters)
        }
        try Task.checkCancellation()
        try target.validate(
            tenantID: result.tenantProfile.tenantId, account: result.account.username,
            scopes: result.scopes, scheme: result.authenticationScheme, expires: result.expiresOn)
        try proof.verify(result.accessToken)
        return result.account.isSSOAccount
    }
}
