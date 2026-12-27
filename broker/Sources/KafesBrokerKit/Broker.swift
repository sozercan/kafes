import AppKit
import AuthenticationServices
import CryptoKit
import MSAL

/// An explicitly configured Kafes client and its own bundle callback are
/// required for both the standalone check and real connection attempts.
public struct BrokerConfiguration {
    public let client: UUID
    public let redirect: String

    init(info: [String: Any], keychainGroups: [String]) throws {
        let id = (info["KafesEntraClientID"] as? String).flatMap(UUID.init(uuidString:))
        let bundle = info["CFBundleIdentifier"] as? String ?? ""
        let redirect = info["KafesEntraRedirectURI"] as? String
        var issues = [String]()
        if id == nil || id == .zero {
            issues.append("Set KafesEntraClientID to an approved Kafes public client ID.")
        } else if id == UUID(uuidString: "63896e48-3d27-4ce2-9968-610b4af62c5d") {
            issues.append("The Windows App client is browser-only. Set KafesEntraClientID to a dedicated Kafes registration for Company Portal.")
        }
        if bundle.isEmpty || redirect != "msauth.\(bundle)://auth" {
            issues.append("The configured callback is incompatible with this app’s native MSAL broker.")
        }
        if !keychainGroups.contains(where: { $0.hasSuffix(".com.microsoft.identity.universalstorage") }) {
            issues.append("Sign this build with a Kafes profile that permits the MSAL Keychain group.")
        }
        guard issues.isEmpty, let id, let redirect else { throw CheckError(issues.joined(separator: "\n")) }
        self.client = id
        self.redirect = redirect
    }

    public static func current() throws -> Self {
        let groups = SecTaskCreateFromSelf(nil).flatMap {
            SecTaskCopyValueForEntitlement($0, "keychain-access-groups" as CFString, nil) as? [String]
        }
        return try Self(info: Bundle.main.infoDictionary ?? [:], keychainGroups: groups ?? [])
    }
}

extension UUID {
    fileprivate static let zero = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
}

public struct CheckError: LocalizedError {
    let message: String
    public var errorDescription: String? { message }

    init(_ message: String) { self.message = message }

    // MSAL errors may include request parameters or account information.
    public static func describe(_ error: Error) -> String {
        if let failure = error as? CheckError { return failure.message }
        if error is Broker.Lookup { return "No cached Microsoft account. Choose Sign In first." }
        let error = error as NSError
        guard error.domain == MSALErrorDomain else { return "Could not complete Company Portal sign-in." }
        switch error.code {
        case MSALError.userCanceled.rawValue: return "Sign-in cancelled."
        case MSALError.interactionRequired.rawValue: return "Microsoft requires interactive sign-in. Choose Sign In."
        default:
            return
                "Microsoft sign-in failed (MSAL \(error.code)). Check the registration, RDP permission and sign-in policy."
        }
    }
}

public struct BrokerTarget {
    let tenant: UUID
    let username: String
    let resource: URL

    public init(tenant: String, username: String, pc: String) throws {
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

    @MainActor
    func interactiveParameters(presenter: NSViewController, proof: BrokerProof) -> MSALInteractiveTokenParameters {
        // MSAL selects the Enterprise SSO extension when available. If it needs
        // a browser, let macOS handle the relying party's passkey challenge.
        let web = MSALWebviewParameters(authPresentationViewController: presenter)
        web.webviewType = .authenticationSession
        web.prefersEphemeralWebBrowserSession = false
        let parameters = MSALInteractiveTokenParameters(scopes: [resource.absoluteString], webviewParameters: web)
        parameters.loginHint = username
        parameters.extraQueryParameters = ["webauthn": "1"]
        parameters.authenticationScheme = proof.scheme
        return parameters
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

/// Only comparison data leaves the broker. Keep the digest identical to
/// IronRDP's EntraAuthSession.profile_id() for the same app registration.
public struct BrokerIdentity {
    public let profileID: String
    public let deviceSSO: Bool

    init(tenant: UUID, client: UUID, claims: [String: Any]?, deviceSSO: Bool) throws {
        let issuer = "https://login.microsoftonline.com/\(tenant.uuidString.lowercased())/v2.0"
        guard let claims, claims["iss"] as? String == issuer,
            let audience = claims["aud"] as? String, UUID(uuidString: audience) == client,
            let subject = claims["sub"] as? String, !subject.isEmpty
        else {
            throw CheckError("Microsoft did not confirm this account for the configured tenant and registration.")
        }
        let bytes = SHA256.hash(data: Data("\(issuer)\0\(subject)".utf8))
        self.profileID = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        self.deviceSSO = deviceSSO
    }
}

@MainActor
public final class Broker {
    private let app: MSALPublicClientApplication
    private let target: BrokerTarget

    public init(configuration: BrokerConfiguration, target: BrokerTarget) throws {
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

    nonisolated public static func cancel() {
        MSALPublicClientApplication.cancelCurrentWebAuthSession()
    }

    /// A missing device account or Microsoft's interaction_required response
    /// permits one interactive attempt. Other failures must stop the connection.
    public func signIn(savedProfile: String?, presenter: NSViewController) async throws -> BrokerIdentity {
        try await Self.resolve(savedProfile: savedProfile) { silent in
            try await self.acquire(silent: silent, presenter: presenter)
        }
    }

    enum Lookup: Error { case missing }

    static func resolve(savedProfile: String?, acquire: (Bool) async throws -> BrokerIdentity) async throws
        -> BrokerIdentity
    {
        if let savedProfile {
            do {
                let cached = try await acquire(true)
                guard savedProfile == cached.profileID else { throw CheckError("The saved Microsoft account changed.") }
                return cached
            } catch Lookup.missing {
                // First use on this Mac.
            } catch let error as NSError
                where error.domain == MSALErrorDomain && error.code == MSALError.interactionRequired.rawValue
            {
                // The tenant requires a new interactive sign-in.
            }
        }
        try Task.checkCancellation()
        let identity = try await acquire(false)
        guard savedProfile == nil || savedProfile == identity.profileID else {
            throw CheckError("The saved Microsoft account changed.")
        }
        return identity
    }

    public func acquire(silent: Bool, presenter: NSViewController) async throws -> BrokerIdentity {
        let cached: (MSALAccount, String)?
        if silent {
            try Task.checkCancellation()
            let filter = MSALAccountEnumerationParameters(identifier: nil, username: target.username)
            let matches = try await app.accountsFromDevice(for: filter).filter {
                $0.username?.caseInsensitiveCompare(target.username) == .orderedSame
            }
            if matches.isEmpty { throw Lookup.missing }
            guard matches.count == 1, let account = matches.first, let id = account.identifier, !id.isEmpty else {
                throw CheckError("Could not identify one cached account. Choose Sign In first.")
            }
            try Task.checkCancellation()
            cached = (account, id)
        } else {
            cached = nil
        }

        let proof = try await Task.detached { [target] in try BrokerProof(resource: target.resource) }.value
        try Task.checkCancellation()
        let result: MSALResult
        if let (account, id) = cached {
            let parameters = MSALSilentTokenParameters(scopes: [target.resource.absoluteString], account: account)
            parameters.authenticationScheme = proof.scheme
            parameters.forceRefresh = true
            parameters.allowUsingLocalCachedRtWhenSsoExtFailed = false
            result = try await app.acquireTokenSilent(with: parameters)
            guard result.account.identifier == id else { throw CheckError("The cached Microsoft account changed.") }
        } else {
            let parameters = target.interactiveParameters(presenter: presenter, proof: proof)
            result = try await app.acquireToken(with: parameters)
        }
        try Task.checkCancellation()
        try target.validate(
            tenantID: result.tenantProfile.tenantId, account: result.account.username,
            scopes: result.scopes, scheme: result.authenticationScheme, expires: result.expiresOn)
        try proof.verify(result.accessToken)
        guard let client = UUID(uuidString: app.configuration.clientId) else {
            throw CheckError("Invalid Microsoft client registration.")
        }
        return try BrokerIdentity(
            tenant: target.tenant, client: client, claims: result.tenantProfile.claims,
            deviceSSO: result.account.isSSOAccount)
    }
}
