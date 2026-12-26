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
    let redirect: String
    let broker: Bool

    init(
        host: String, username: String, tunnel: Tailcat.Tunnel, remember: Bool = false, savedProfile: String? = nil,
        redirect: String = EntraBrowser.nativeRedirect, broker: Bool = false
    ) throws {
        guard let setup = tunnel.entraSetup else {
            throw SessionError(message: "Missing Microsoft Entra settings.")
        }
        var error = [CChar](repeating: 0, count: 512)
        let capacity = error.count
        guard let handle = kafes_entra_begin(
            host, username, setup, redirect, broker, tunnel.helper.path, tunnel.input, tunnel.macNumber != nil,
            remember, savedProfile, &error, capacity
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

/// Parse the plist once, keeping each callback with the flow that uses it.
enum EntraMode: Equatable {
    case embedded(redirect: String)
    case safari, native
    case broker(redirect: String)
    case systemSession(redirect: String)

    static let configured = Result { try EntraMode(Bundle.main.infoDictionary ?? [:]) }
    static var current: Self? { try? configured.get() }

    var usesBroker: Bool {
        if case .broker = self { return true }
        return false
    }

    init(_ info: [String: Any]) throws {
        let configured = info["KafesEntraRedirectURI"] as? String
        let broker = info["KafesEntraBroker"] as? Bool
        guard info["KafesEntraBroker"] == nil || broker != nil else {
            throw SessionError(message: "KafesEntraBroker must be true or false.")
        }
        switch (info["KafesEntraBrowser"] ?? "embedded") as? String {
        case "embedded":
            let bundle = info["CFBundleIdentifier"] as? String ?? ""
            let inferred = !bundle.isEmpty && configured == "msauth.\(bundle)://auth"
            let redirect = configured ?? EntraBrowser.nativeRedirect
            self = (broker ?? inferred) ? .broker(redirect: redirect) : .embedded(redirect: redirect)
            return
        case "safari": self = .safari
        case "safari-native": self = .native
        case "safari-session":
            guard let configured, ["msauth.com.microsoft.rdc.macos://auth", "msauth.dev.kafes.Kafes://auth"].contains(configured) else {
                throw SessionError(message: "The Safari system session requires a supported msauth callback.")
            }
            self = .systemSession(redirect: configured)
        default:
            throw SessionError(message: "KafesEntraBrowser must be embedded, safari, safari-native or safari-session.")
        }
        if broker == true { throw SessionError(message: "Choose either Safari sign-in or the Company Portal broker, not both.") }
    }

    var status: String {
        switch self {
        case .systemSession: return "Checking the PC over Tailcat before opening the system browser. Choose Disconnect to cancel."
        case .safari, .native: return "Checking the PC over Tailcat before opening Safari. Choose Disconnect to cancel."
        case .embedded, .broker: return browserStatus
        }
    }

    var browserStatus: String {
        switch self {
        case .native: return "Sign in with your work account in Safari. Copy the final URL, then choose Paste Safari URL in Kafes."
        case .systemSession: return "Sign in with your work account in the system browser. Choose Disconnect to cancel."
        case .safari: return "Sign in with your work account in Safari. Choose Disconnect to cancel."
        case .broker: return "Sign in with your work account through Company Portal."
        case .embedded: return "Sign in with your work account in the Microsoft sign-in window."
        }
    }
}

final class EntraSignIn: NSObject {
    private static let providerURL = URL(string: "https://login.microsoftonline.com/")!

    private let window: NSWindow
    private let confirmReplacement: (EntraEnrollment) -> Bool
    let mode: EntraMode
    private let openURL: (URL, @escaping (Bool) -> Void) -> Void
    private let sessionFactory: ((URL, String, @escaping (URL?, Error?) -> Void) -> any EntraAuthenticationSession)?
    private let onBrowserReady: (() -> Void)?
    private let ssoAvailable: () -> Bool
    // The broker hands off to a system session. Only the current step owns cancellation.
    private enum Presentation {
        case embedded(EntraBrowser)
        case safari(EntraSystemBrowser)
        case paste(EntraRequest, state: String)
        case system(any EntraAuthenticationSession)
        #if KAFES_ENTRA_BROKER
        case broker(Task<Void, Never>)
        #endif
    }
    private var presentation: Presentation?
    private var completion: ((Result<EntraRequest, Error>) -> Void)?

    init(
        window: NSWindow, confirmReplacement: @escaping (EntraEnrollment) -> Bool, mode: EntraMode,
        openURL: @escaping (URL, @escaping (Bool) -> Void) -> Void = EntraSystemBrowser.openSafari,
        sessionFactory: ((URL, String, @escaping (URL?, Error?) -> Void) -> any EntraAuthenticationSession)? = nil,
        onBrowserReady: (() -> Void)? = nil,
        ssoAvailable: @escaping () -> Bool = {
            ASAuthorizationSingleSignOnProvider(identityProvider: EntraSignIn.providerURL).canPerformAuthorization
        }
    ) {
        self.window = window
        self.confirmReplacement = confirmReplacement
        self.mode = mode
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
        let redirect: String
        switch mode {
        case let .systemSession(callback), let .embedded(callback): redirect = callback
        case .native: redirect = EntraBrowser.nativeRedirect
        case .safari:
            do {
                let browser = try EntraSystemBrowser(openURL: openURL)
                presentation = .safari(browser)
                redirect = browser.redirect.absoluteString
            } catch { return finish(.failure(error)) }
        case let .broker(callback):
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
            guard ssoAvailable() else {
                return finish(.failure(SessionError(message: "Set up Microsoft Enterprise SSO in Company Portal on this Mac.")))
            }
            redirect = callback
            #else
            return finish(.failure(SessionError(message: "Rebuild Kafes with Company Portal support for this registration.")))
            #endif
        }
        let broker = mode.usesBroker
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
        switch presentation {
        case let .embedded(browser): browser.cancel()
        case let .safari(browser): browser.cancel()
        case let .system(session): session.cancel()
        case .paste, nil: break
        #if KAFES_ENTRA_BROKER
        case let .broker(task):
            task.cancel()
            Broker.cancel()
        #endif
        }
        presentation = nil
    }

    func pasteSafariURL(_ text: String?) throws {
        guard case let .paste(request, state) = presentation else {
            throw SessionError(message: "This Microsoft sign-in has already ended.")
        }
        guard let text, let callback = EntraSystemBrowser.nativeCallback(text, state: state) else {
            throw SessionError(message: "Copy the full Microsoft callback URL from Safari, then choose Paste Safari URL.")
        }
        exchange(request, callback: callback)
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
        switch mode {
        case .broker:
            #if KAFES_ENTRA_BROKER
            presentBroker(request, url: url, host: host, username: username, savedProfile: savedProfile)
            #else
            finish(.failure(SessionError(message: "Rebuild Kafes with Company Portal support for this registration.")))
            #endif
        case .systemSession: authorizeRDP(request, url: url, profile: nil)
        case .native:
            guard let state = EntraSystemBrowser.authorizationState(in: url) else {
                return finish(.failure(SessionError(message: "Could not prepare Microsoft sign-in.")))
            }
            presentation = .paste(request, state: state)
            openURL(url) { [weak self] opened in
                DispatchQueue.main.async { [weak self] in
                    guard let self, case .paste = self.presentation else { return }
                    if opened { self.onBrowserReady?() }
                    else { self.finish(.failure(SessionError(message: "Could not open Safari for Microsoft sign-in."))) }
                }
            }
        case .safari:
            guard case let .safari(browser) = presentation else { return }
            browser.open(url, onOpen: onBrowserReady, completion: callback(for: request))
        case .embedded:
            let browser = EntraBrowser(redirect: request.redirect)
            presentation = .embedded(browser)
            browser.open(url, in: window, completion: callback(for: request))
        }
    }

    private func callback(for request: EntraRequest) -> (Result<URL, Error>) -> Void {
        { [weak self] result in
            guard let self, self.completion != nil else { return }
            do { self.exchange(request, callback: try result.get()) }
            catch { self.finish(.failure(error)) }
        }
    }

    #if KAFES_ENTRA_BROKER
    private func presentBroker(_ request: EntraRequest, url: URL, host: String, username: String, savedProfile: String?) {
        presentation = .broker(Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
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
        })
    }
    #endif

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
                guard let self, case .system = self.presentation else { return }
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
        presentation = .system(session)
        if !session.start() {
            finish(.failure(SessionError(message: "Could not start the system authorization session.")))
        } else if !request.broker {
            onBrowserReady?()
        }
    }

    private func exchange(_ request: EntraRequest, callback: URL, brokerProfile: String? = nil) {
        presentation = nil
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
        presentation = nil
        deliver?(result)
    }
}

extension EntraSignIn: ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }
}
