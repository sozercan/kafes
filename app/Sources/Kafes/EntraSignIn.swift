import AppKit
import AuthenticationServices
import CKafes

/// A single Rust-owned sign-in, used serially on a worker queue and then borrowed
/// for session creation. Neither the PoP key nor its token crosses the C interface.
final class EntraRequest {
    let handle: OpaquePointer
    let setup: String

    init(host: String, username: String, setup: String) throws {
        var error = [CChar](repeating: 0, count: 512)
        let capacity = error.count
        guard let handle = kafes_entra_begin(host, username, setup, &error, capacity) else {
            throw SessionError(message: String(cString: error))
        }
        self.handle = handle
        self.setup = setup
    }

    deinit { kafes_entra_free(handle) }

    var url: URL? { URL(string: String(cString: kafes_entra_url(handle))) }

    var profileID: String? { kafes_entra_profile_id(handle).map { String(cString: $0) } }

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
    private var discovery: Task<Void, Never>?
    private var confirmation: NSAlert?
    private var browser: ASWebAuthenticationSession?
    private var completion: ((Result<EntraRequest, Error>) -> Void)?

    init(window: NSWindow) { self.window = window }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }

    func start(
        host: String, username: String, setup: EntraSetup,
        status: @escaping (String) -> Void, completion: @escaping (Result<EntraRequest, Error>) -> Void
    ) {
        self.completion = completion
        guard ASAuthorizationSingleSignOnProvider(identityProvider: Self.providerURL).canPerformAuthorization else {
            return finish(.failure(SessionError(message: "Set up Microsoft Enterprise SSO in Company Portal on this Mac.")))
        }
        switch setup {
        case let .enrolled(value):
            prepare(host: host, username: username, setup: value)
        case .azure:
            status("Finding \(host) in Azure…")
            discovery = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let azure = AzureEnrollment()
                    let value = try await azure.discover(host: host) { vm in
                        let alert = NSAlert()
                        alert.messageText = "Read the Entra identity of \(vm.computerName)?"
                        alert.informativeText = """
                            Kafes will use Azure VM Run Command to run a read-only script as SYSTEM. It reads the PC name, tenant, device ID and public signing certificate.

                            \(vm.id)
                            """
                        if azure.usesPlaceholder {
                            alert.informativeText += "\n\nThis build uses a placeholder client ID. You can test discovery, but sign-in requires an approved Kafes registration."
                        }
                        alert.addButton(withTitle: "Cancel")
                        alert.addButton(withTitle: "Read Identity")
                        self.confirmation = alert
                        let response = await alert.beginSheetModal(for: self.window)
                        self.confirmation = nil
                        guard response == .alertSecondButtonReturn, !Task.isCancelled else { return false }
                        status("Reading the PC’s public identity from Azure…")
                        return true
                    }
                    guard !Task.isCancelled else { return }
                    status(Self.status)
                    self.prepare(host: host, username: username, setup: value)
                } catch is CancellationError {
                    self.finish(.failure(SessionError(message: "Azure setup cancelled.")))
                } catch {
                    self.finish(.failure(error))
                }
            }
        }
    }

    private func prepare(host: String, username: String, setup: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try EntraRequest(host: host, username: username, setup: setup) }
            DispatchQueue.main.async { [weak self] in self?.present(result) }
        }
    }

    func cancel() {
        completion = nil
        discovery?.cancel()
        discovery = nil
        if let sheet = confirmation?.window { window.endSheet(sheet) }
        browser?.cancel()
        browser = nil
    }

    private func present(_ result: Result<EntraRequest, Error>) {
        guard completion != nil else { return }
        guard case let .success(request) = result else { return finish(result) }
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
