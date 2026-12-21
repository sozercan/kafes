import AppKit
import AuthenticationServices
import CKafes
import Security
#if KAFES_ENTRA_BROKER
import KafesBrokerKit
#endif

protocol EntraAuthenticationSession: AnyObject {
    func start() -> Bool
    func cancel()
}

extension ASWebAuthenticationSession: EntraAuthenticationSession {}

/// A single Rust-owned sign-in, used serially on a worker queue and then borrowed
/// for session creation. Neither the PoP key nor its token crosses the C interface.
final class EntraRequest {
    let handle: OpaquePointer
    let setup: String
    static let configuredRedirect = Bundle.main.object(forInfoDictionaryKey: "KafesEntraRedirectURI") as? String
        ?? EntraBrowser.nativeRedirect
    let redirect: String
    let broker: Bool

    init(
        host: String, username: String, tunnel: Tailcat.Tunnel, remember: Bool = false, savedProfile: String? = nil,
        redirect: String = EntraRequest.configuredRedirect, broker: Bool? = nil
    ) throws {
        guard let setup = tunnel.entraSetup else {
            throw SessionError(message: "Missing Microsoft Entra settings.")
        }
        let broker = broker ?? (redirect == Self.configuredRedirect && EntraSignIn.usesBroker(redirect))
        var error = [CChar](repeating: 0, count: 512)
        let capacity = error.count
        guard let handle = kafes_entra_begin(
            host, username, setup, redirect, broker, tunnel.helper.path, tunnel.input, remember, savedProfile,
            &error, capacity
        ) else {
            throw SessionError(message: String(cString: error))
        }
        self.handle = handle
        self.redirect = redirect
        self.broker = broker
        self.setup = String(cString: kafes_entra_setup(handle))
    }

    deinit { kafes_entra_free(handle) }

    var url: URL? { URL(string: String(cString: kafes_entra_url(handle))) }

    var profileID: String? { kafes_entra_profile_id(handle).map { String(cString: $0) } }

    var isCurrent: Bool { kafes_entra_is_current(handle) }

    func remember() -> Bool { kafes_entra_remember(handle) }

    static func forget(host: String, username: String) -> OSStatus {
        kafes_entra_forget_status(host, username)
    }

    static func forgetError(_ status: OSStatus) -> SessionError? {
        switch status {
        case errSecSuccess, errSecItemNotFound: return nil
        case errSecInteractionNotAllowed:
            return SessionError(message: "Could not remove the sign-in. Unlock Keychain and try again.")
        case errSecAuthFailed, errSecUserCanceled:
            return SessionError(message: "Could not remove the sign-in. Allow Kafes access to this item in Keychain Access and try again.")
        case errSecNoSuchKeychain:
            return SessionError(message: "Could not remove the sign-in. Open the login Keychain in Keychain Access and try again.")
        default:
            return SessionError(message: "Could not remove the sign-in (Keychain error \(status)). Check Keychain Access and try again.")
        }
    }

    func complete(_ callback: URL) throws {
        var error = [CChar](repeating: 0, count: 512)
        let capacity = error.count
        guard kafes_entra_complete(handle, callback.absoluteString, &error, capacity) else {
            throw SessionError(message: String(cString: error))
        }
    }
}

final class EntraSignIn: NSObject {
    private static let providerURL = URL(string: "https://login.microsoftonline.com/")!
    static func usesBroker(_ redirect: String, info: [String: Any] = Bundle.main.infoDictionary ?? [:]) -> Bool {
        if let broker = info["KafesEntraBroker"] as? Bool {
            guard broker else { return false }
            return (info["KafesEntraRedirectURI"] as? String).map { $0 == redirect } ?? true
        }
        if usesSystemBrowser(info) { return false }
        guard let configured = info["KafesEntraRedirectURI"] as? String, redirect == configured,
              let bundle = info["CFBundleIdentifier"] as? String, !bundle.isEmpty else { return false }
        return redirect == "msauth.\(bundle)://auth"
    }

    static func usesSystemBrowser(_ info: [String: Any] = Bundle.main.infoDictionary ?? [:]) -> Bool {
        ["safari", "safari-native", "safari-session"].contains(info["KafesEntraBrowser"] as? String ?? "")
    }

    static func usesNativeCallback(_ info: [String: Any] = Bundle.main.infoDictionary ?? [:]) -> Bool {
        info["KafesEntraBrowser"] as? String == "safari-native"
    }

    static func usesSystemSession(_ info: [String: Any] = Bundle.main.infoDictionary ?? [:]) -> Bool {
        info["KafesEntraBrowser"] as? String == "safari-session"
    }

    static func systemRedirect(_ info: [String: Any] = Bundle.main.infoDictionary ?? [:]) -> String? {
        guard let redirect = info["KafesEntraRedirectURI"] as? String,
              ["msauth.com.microsoft.rdc.macos://auth", "msauth.dev.kafes.Kafes://auth"].contains(redirect) else { return nil }
        return redirect
    }

    static func validateMode(_ info: [String: Any] = Bundle.main.infoDictionary ?? [:]) throws {
        if let browser = info["KafesEntraBrowser"] {
            guard let browser = browser as? String, ["embedded", "safari", "safari-native", "safari-session"].contains(browser) else {
                throw SessionError(message: "KafesEntraBrowser must be embedded, safari, safari-native or safari-session.")
            }
        }
        if usesSystemSession(info), systemRedirect(info) == nil {
            throw SessionError(message: "The Safari system session requires a supported msauth callback.")
        }
        if let broker = info["KafesEntraBroker"] {
            guard let broker = broker as? Bool else {
                throw SessionError(message: "KafesEntraBroker must be true or false.")
            }
            guard !broker || !usesSystemBrowser(info) else {
                throw SessionError(message: "Choose either Safari sign-in or the Company Portal broker, not both.")
            }
        }
    }

    static var status: String { status(for: Bundle.main.infoDictionary ?? [:]) }

    static func status(for info: [String: Any]) -> String {
        if usesSystemSession(info) { return "Checking the PC over Tailcat before opening the system browser. Choose Disconnect to cancel." }
        if usesSystemBrowser(info) { return "Checking the PC over Tailcat before opening Safari. Choose Disconnect to cancel." }
        return browserStatus(for: info)
    }

    static var browserStatus: String { browserStatus(for: Bundle.main.infoDictionary ?? [:]) }

    static func browserStatus(for info: [String: Any]) -> String {
        if usesNativeCallback(info) {
            return "Sign in with your work account in Safari. Copy the final URL, then choose Paste Safari URL in Kafes."
        }
        if usesSystemSession(info) { return "Sign in with your work account in the system browser. Choose Disconnect to cancel." }
        if usesSystemBrowser(info) { return "Sign in with your work account in Safari. Choose Disconnect to cancel." }
        let redirect = info["KafesEntraRedirectURI"] as? String ?? EntraBrowser.nativeRedirect
        return usesBroker(redirect, info: info)
            ? "Sign in with your work account through Company Portal."
            : "Sign in with your work account in the Microsoft sign-in window."
    }

    private let window: NSWindow
    private let confirmReplacement: (EntraEnrollment) -> Bool
    private let info: [String: Any]
    private let broker: Bool
    private let safari: Bool
    private let native: Bool
    private let sessionMode: Bool
    private let openURL: ((URL, @escaping (Bool) -> Void) -> Void)?
    private let sessionFactory: ((URL, String, @escaping (URL?, Error?) -> Void) -> any EntraAuthenticationSession)?
    private let onBrowserReady: (() -> Void)?
    private let ssoAvailable: () -> Bool
    private var browser: EntraBrowser?
    private var systemBrowser: EntraSystemBrowser?
    private var nativeRequest: (request: EntraRequest, state: String)?
    private var authorization: (any EntraAuthenticationSession)?
    #if KAFES_ENTRA_BROKER
    private var brokerTask: Task<Void, Never>?
    #endif
    private var completion: ((Result<EntraRequest, Error>) -> Void)?

    init(
        window: NSWindow, confirmReplacement: @escaping (EntraEnrollment) -> Bool, broker: Bool? = nil,
        info: [String: Any] = Bundle.main.infoDictionary ?? [:],
        openURL: ((URL, @escaping (Bool) -> Void) -> Void)? = nil,
        sessionFactory: ((URL, String, @escaping (URL?, Error?) -> Void) -> any EntraAuthenticationSession)? = nil,
        onBrowserReady: (() -> Void)? = nil,
        ssoAvailable: @escaping () -> Bool = {
            ASAuthorizationSingleSignOnProvider(identityProvider: EntraSignIn.providerURL).canPerformAuthorization
        }
    ) {
        self.window = window
        self.confirmReplacement = confirmReplacement
        self.info = info
        self.broker = broker ?? Self.usesBroker(EntraRequest.configuredRedirect, info: info)
        self.safari = Self.usesSystemBrowser(info)
        self.native = Self.usesNativeCallback(info)
        self.sessionMode = Self.usesSystemSession(info)
        self.openURL = openURL
        self.sessionFactory = sessionFactory
        self.onBrowserReady = onBrowserReady
        self.ssoAvailable = ssoAvailable
    }

    func start(
        host: String, username: String, tunnel: Tailcat.Tunnel, remember: Bool, savedProfile: String?,
        completion: @escaping (Result<EntraRequest, Error>) -> Void
    ) {
        self.completion = completion
        do { try Self.validateMode(info) } catch { return finish(.failure(error)) }
        var redirect = EntraRequest.configuredRedirect
        if sessionMode {
            redirect = Self.systemRedirect(info) ?? redirect
        } else if native {
            redirect = EntraBrowser.nativeRedirect
        } else if safari {
            do {
                let browser: EntraSystemBrowser
                if let openURL { browser = try EntraSystemBrowser(openURL: openURL) }
                else { browser = try EntraSystemBrowser() }
                systemBrowser = browser
                redirect = browser.redirect.absoluteString
            } catch {
                return finish(.failure(error))
            }
        }
        if broker {
            #if KAFES_ENTRA_BROKER
            do {
                let configuration = try BrokerConfiguration.current()
                guard let setup = tunnel.entraSetup,
                      EntraEnrollment.renewalClient(setup) == configuration.client else {
                    return finish(.failure(SessionError(message: "Verify the account with its original Kafes registration first.")))
                }
            } catch {
                return finish(.failure(SessionError(message: CheckError.describe(error))))
            }
            #else
            return finish(.failure(SessionError(message: "Rebuild Kafes with Company Portal support for this registration.")))
            #endif
        }
        if broker && !ssoAvailable() {
            return finish(.failure(SessionError(message: "Set up Microsoft Enterprise SSO in Company Portal on this Mac.")))
        }
        let broker = broker
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                try EntraRequest(host: host, username: username, tunnel: tunnel, remember: remember,
                                 savedProfile: savedProfile, redirect: redirect, broker: broker)
            }
            DispatchQueue.main.async { [weak self] in
                self?.present(result, previous: tunnel.previousDevice, host: host, username: username,
                              savedProfile: remember ? savedProfile : nil)
            }
        }
    }

    func cancel() {
        completion = nil
        #if KAFES_ENTRA_BROKER
        if let brokerTask {
            brokerTask.cancel()
            Broker.cancel()
            self.brokerTask = nil
        }
        #endif
        authorization?.cancel()
        authorization = nil
        browser?.cancel()
        browser = nil
        systemBrowser?.cancel()
        systemBrowser = nil
        nativeRequest = nil
    }

    func pasteSafariURL(_ text: String?) throws {
        guard let nativeRequest else { throw SessionError(message: "This Microsoft sign-in has already ended.") }
        guard let text, let callback = EntraSystemBrowser.nativeCallback(text, state: nativeRequest.state) else {
            throw SessionError(message: "Copy the full Microsoft callback URL from Safari, then choose Paste Safari URL.")
        }
        self.nativeRequest = nil
        exchange(nativeRequest.request, callback: callback, brokerProfile: nil)
    }

    private func present(
        _ result: Result<EntraRequest, Error>, previous: EntraEnrollment?, host: String, username: String,
        savedProfile: String?
    ) {
        guard completion != nil else { return }
        guard case let .success(request) = result else { return finish(result) }
        do {
            try previous?.verifyDiscovery(request.setup, confirm: confirmReplacement)
        } catch {
            return finish(.failure(error))
        }
        guard completion != nil else { return }
        // The core has already checked the renewed account against the saved profile.
        if request.profileID != nil { return finish(.success(request)) }
        guard let url = request.url else {
            return finish(.failure(SessionError(message: "Could not prepare Microsoft sign-in.")))
        }
        #if KAFES_ENTRA_BROKER
        if request.broker {
            brokerTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled else { return }
                defer { self.brokerTask = nil }
                do {
                    let pc = try EntraEnrollment.verified(request.setup, host: host)
                    let configuration = try BrokerConfiguration.current()
                    guard configuration.client == pc.registration, let presenter = window.contentViewController else {
                        return finish(.failure(SessionError(message: "Could not present Company Portal for this registration.")))
                    }
                    let target = try BrokerTarget(tenant: pc.tenant.uuidString, username: username, pc: pc.pc)
                    let broker = try Broker(configuration: configuration, target: target)
                    let identity = try await broker.signIn(savedProfile: savedProfile, presenter: presenter)
                    guard !Task.isCancelled, completion != nil else { return }
                    authorizeRDP(request, url: url, profile: identity.profileID)
                } catch {
                    guard !Task.isCancelled else { return }
                    finish(.failure(SessionError(message: CheckError.describe(error))))
                }
            }
            return
        }
        #endif
        if sessionMode {
            authorizeRDP(request, url: url, profile: nil)
            return
        }
        if native {
            guard let state = EntraSystemBrowser.authorizationState(in: url) else {
                return finish(.failure(SessionError(message: "Could not prepare Microsoft sign-in.")))
            }
            nativeRequest = (request, state)
            (openURL ?? EntraSystemBrowser.openSafari)(url) { [weak self] opened in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.nativeRequest != nil, self.completion != nil else { return }
                    if opened { self.onBrowserReady?() }
                    else { self.finish(.failure(SessionError(message: "Could not open Safari for Microsoft sign-in."))) }
                }
            }
            return
        }
        if let systemBrowser {
            systemBrowser.open(url, onOpen: { [weak self] in self?.onBrowserReady?() }) { [weak self] result in
                guard let self, self.completion != nil else { return }
                self.systemBrowser = nil
                switch result {
                case .failure(let error): self.finish(.failure(error))
                case .success(let callback): self.exchange(request, callback: callback, brokerProfile: nil)
                }
            }
            return
        }
        let browser = EntraBrowser(redirect: request.redirect)
        self.browser = browser
        browser.open(url, in: window) { [weak self] result in
            guard let self, self.completion != nil else { return }
            self.browser = nil
            switch result {
            case .failure(let error):
                self.finish(.failure(error))
            case .success(let callback):
                self.exchange(request, callback: callback, brokerProfile: nil)
            }
        }
    }

    // The system session can deliver a custom callback without MSAL or an
    // embedded window. The broker also uses it for its separate RDP grant.
    private func authorizeRDP(_ request: EntraRequest, url: URL, profile: String?) {
        guard let scheme = URL(string: request.redirect)?.scheme else {
            return finish(.failure(SessionError(message: "Invalid broker configuration.")))
        }
        // macOS delivers this callback to the session without registering
        // a system-wide URL handler in the app's Info.plist.
        let completion: (URL?, Error?) -> Void = { [weak self] callback, error in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.completion != nil else { return }
                self.authorization = nil
                guard let callback, error == nil else {
                    let cancelled = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
                    let message = cancelled ? "Microsoft sign-in cancelled." : "Could not complete the RDP sign-in."
                    return self.finish(.failure(SessionError(message: message)))
                }
                self.exchange(request, callback: callback, brokerProfile: profile)
            }
        }
        let session: any EntraAuthenticationSession
        if let sessionFactory {
            session = sessionFactory(url, scheme, completion)
        } else {
            let native = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme, completionHandler: completion)
            native.presentationContextProvider = self
            native.prefersEphemeralWebBrowserSession = false
            session = native
        }
        authorization = session
        if !session.start() {
            authorization = nil
            finish(.failure(SessionError(message: "Could not start the system authorization session.")))
        } else if !request.broker {
            onBrowserReady?()
        }
    }

    private func exchange(_ request: EntraRequest, callback: URL, brokerProfile: String?) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                try request.complete(callback)
                if let brokerProfile, request.profileID != brokerProfile {
                    throw SessionError(message: "The RDP sign-in differs from the Company Portal account.")
                }
                return request
            }
            DispatchQueue.main.async { [weak self] in self?.finish(result) }
        }
    }

    private func finish(_ result: Result<EntraRequest, Error>) {
        let deliver = completion
        completion = nil
        browser = nil
        systemBrowser?.cancel()
        systemBrowser = nil
        authorization?.cancel()
        authorization = nil
        nativeRequest = nil
        deliver?(result)
    }
}

extension EntraSignIn: ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }
}
