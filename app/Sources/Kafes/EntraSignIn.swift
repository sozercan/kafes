import AppKit
import AuthenticationServices
import CKafes

/// A single Rust-owned sign-in, used serially on a worker queue and then borrowed
/// for session creation. Neither the PoP key nor its token crosses the C interface.
final class EntraRequest {
    let handle: OpaquePointer
    let setup: String

    init(
        host: String, username: String, tunnel: Tailcat.Tunnel, remember: Bool = false, savedProfile: String? = nil
    ) throws {
        guard let setup = tunnel.entraSetup else {
            throw SessionError(message: "Missing Microsoft Entra settings.")
        }
        var error = [CChar](repeating: 0, count: 512)
        let capacity = error.count
        guard let handle = kafes_entra_begin(
            host, username, setup, tunnel.helper.path, tunnel.input, remember, savedProfile, &error, capacity
        ) else {
            throw SessionError(message: String(cString: error))
        }
        self.handle = handle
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

/// The shared system authentication session allows the organization's Company
/// Portal SSO extension to participate. Kafes never asks for a passkey itself.
final class EntraSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private static let providerURL = URL(string: "https://login.microsoftonline.com/")!

    // macOS picks the web authentication handler. Safari participates in
    // Enterprise SSO by default. Other browsers may need managed configuration.
    static var status: String {
        if let browser = NSWorkspace.shared.urlForApplication(toOpen: providerURL),
           Bundle(url: browser)?.bundleIdentifier != "com.apple.Safari" {
            return "Use your Company Portal passkey. If it’s missing, cancel and try Safari as your default browser."
        }
        return "Use your Company Portal passkey in the Microsoft sign-in window."
    }

    private let window: NSWindow
    private let confirmReplacement: (EntraEnrollment) -> Bool
    private var browser: ASWebAuthenticationSession?
    private var completion: ((Result<EntraRequest, Error>) -> Void)?

    init(window: NSWindow, confirmReplacement: @escaping (EntraEnrollment) -> Bool) {
        self.window = window
        self.confirmReplacement = confirmReplacement
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }

    func start(
        host: String, username: String, tunnel: Tailcat.Tunnel, remember: Bool, savedProfile: String?,
        completion: @escaping (Result<EntraRequest, Error>) -> Void
    ) {
        self.completion = completion
        guard ASAuthorizationSingleSignOnProvider(identityProvider: Self.providerURL).canPerformAuthorization else {
            return finish(.failure(SessionError(message: "Set up Microsoft Enterprise SSO in Company Portal on this Mac.")))
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                try EntraRequest(host: host, username: username, tunnel: tunnel, remember: remember, savedProfile: savedProfile)
            }
            DispatchQueue.main.async { [weak self] in self?.present(result, previous: tunnel.previousDevice) }
        }
    }

    func cancel() {
        completion = nil
        browser?.cancel()
        browser = nil
    }

    private func present(_ result: Result<EntraRequest, Error>, previous: EntraEnrollment?) {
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
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "dev.kafes.kafes") { [weak self] url, error in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.completion != nil else { return }
                self.browser = nil
                guard let url, error == nil else {
                    let cancelled = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
                    let message = cancelled ? "Microsoft sign-in cancelled." : "Could not complete Microsoft sign-in."
                    return self.finish(.failure(SessionError(message: message)))
                }
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let result = Result {
                        try request.complete(url)
                        return request
                    }
                    DispatchQueue.main.async { [weak self] in self?.finish(result) }
                }
            }
        }
        session.prefersEphemeralWebBrowserSession = false
        session.presentationContextProvider = self
        browser = session
        if !session.start() {
            finish(.failure(SessionError(message: "macOS could not start Microsoft sign-in.")))
        }
    }

    private func finish(_ result: Result<EntraRequest, Error>) {
        let deliver = completion
        completion = nil
        browser = nil
        deliver?(result)
    }
}
