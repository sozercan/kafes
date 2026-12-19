import AppKit
import AuthenticationServices
import CKafes
#if KAFES_ENTRA_BROKER
import KafesBrokerKit
#endif

/// A single Rust-owned sign-in, used serially on a worker queue and then borrowed
/// for session creation. Neither the PoP key nor its token crosses the C interface.
final class EntraRequest {
    let handle: OpaquePointer
    let setup: String
    static let configuredRedirect = Bundle.main.object(forInfoDictionaryKey: "KafesEntraRedirectURI") as? String
        ?? EntraBrowser.nativeRedirect
    let redirect: String

    init(
        host: String, username: String, tunnel: Tailcat.Tunnel, remember: Bool = false, savedProfile: String? = nil,
        redirect: String = EntraRequest.configuredRedirect
    ) throws {
        guard let setup = tunnel.entraSetup else {
            throw SessionError(message: "Missing Microsoft Entra settings.")
        }
        var error = [CChar](repeating: 0, count: 512)
        let capacity = error.count
        guard let handle = kafes_entra_begin(
            host, username, setup, redirect, tunnel.helper.path, tunnel.input, remember, savedProfile, &error, capacity
        ) else {
            throw SessionError(message: String(cString: error))
        }
        self.handle = handle
        self.redirect = redirect
        self.setup = String(cString: kafes_entra_setup(handle))
    }

    deinit { kafes_entra_free(handle) }

    var url: URL? { URL(string: String(cString: kafes_entra_url(handle))) }

    var profileID: String? { kafes_entra_profile_id(handle).map { String(cString: $0) } }

    func remember() -> Bool { kafes_entra_remember(handle) }

    static func forget(host: String, username: String) -> Bool {
        kafes_entra_forget(host, username)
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
    static func usesBroker(_ redirect: String) -> Bool {
        redirect == "msauth.dev.kafes.Kafes://auth"
    }

    static var status: String {
        usesBroker(EntraRequest.configuredRedirect)
            ? "Sign in with your work account through Company Portal."
            : "Sign in with your work account in the Microsoft sign-in window."
    }

    private let window: NSWindow
    private let confirmReplacement: (EntraEnrollment) -> Bool
    private var browser: EntraBrowser?
    #if KAFES_ENTRA_BROKER
    private var brokerTask: Task<Void, Never>?
    private var authorization: ASWebAuthenticationSession?
    #endif
    private var completion: ((Result<EntraRequest, Error>) -> Void)?

    init(window: NSWindow, confirmReplacement: @escaping (EntraEnrollment) -> Bool) {
        self.window = window
        self.confirmReplacement = confirmReplacement
    }

    func start(
        host: String, username: String, tunnel: Tailcat.Tunnel, remember: Bool, savedProfile: String?,
        completion: @escaping (Result<EntraRequest, Error>) -> Void
    ) {
        self.completion = completion
        guard ASAuthorizationSingleSignOnProvider(identityProvider: Self.providerURL).canPerformAuthorization else {
            return finish(.failure(SessionError(message: "Set up Microsoft Enterprise SSO in Company Portal on this Mac.")))
        }
        if Self.usesBroker(EntraRequest.configuredRedirect) {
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
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                try EntraRequest(host: host, username: username, tunnel: tunnel, remember: remember, savedProfile: savedProfile)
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
        authorization?.cancel()
        authorization = nil
        #endif
        browser?.cancel()
        browser = nil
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
        if Self.usesBroker(request.redirect) {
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

    #if KAFES_ENTRA_BROKER
    // MSAL's HTTP proof cannot answer the Windows server challenge. Ask the
    // shared SSO session for a prompt=none code bound to IronRDP's PKCE key.
    // No credential, session cookie or HTTP proof is copied between clients.
    private func authorizeRDP(_ request: EntraRequest, url: URL, profile: String) {
        guard let scheme = URL(string: request.redirect)?.scheme else {
            return finish(.failure(SessionError(message: "Invalid broker configuration.")))
        }
        // macOS delivers this callback to the session without registering
        // a system-wide URL handler in the app's Info.plist.
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { [weak self] callback, error in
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
        session.presentationContextProvider = self
        authorization = session
        if !session.start() {
            authorization = nil
            finish(.failure(SessionError(message: "Could not start the system authorization session.")))
        }
    }
    #endif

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
        deliver?(result)
    }
}

#if KAFES_ENTRA_BROKER
extension EntraSignIn: ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }
}
#endif
