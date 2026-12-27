import AuthenticationServices
import UIKit

/// One sign-in to Windows with a Microsoft work account. The core checks the PC and keeps the
/// token. This shows Microsoft's page in the browser sheet of iOS, which has passkeys and the
/// sign-ins of Safari.
@MainActor
final class WorkAccount: NSObject {
    /// With what the core found out about the PC, once signed in.
    private(set) var settings: ConnectionSettings
    private let staysSignedIn: Bool
    private let defaults: UserDefaults
    private let redirect = Bundle.main.object(forInfoDictionaryKey: "KafesEntraRedirectURI") as? String ?? EntraRequest.nativeRedirect
    private var browser: ASWebAuthenticationSession?
    private var response: CheckedContinuation<URL, Error>?
    private var isCancelled = false
    private var stopWaiting: (() -> Void)?

    /// Where the user signs in. An iPad can show two windows of the app.
    private weak var window: UIWindow?

    init(settings: ConnectionSettings, staysSignedIn: Bool, window: UIWindow?, defaults: UserDefaults = .standard) {
        (self.settings, self.staysSignedIn, self.window, self.defaults) = (settings, staysSignedIn, window, defaults)
    }

    var status: String {
        guard let number = settings.tunnel?.macNumber else { return "Signing in…" }
        return "Waiting for the PC. If Kafes Helper asks there, allow this device: \(number). For a Tailcat server of your own, choose Copy Key of This Device and add the key to its allowed ones."
    }

    /// Throws `CancellationError` if the user stops it here, which needs no message.
    func start(confirm: (EntraEnrollment) async -> Bool) async throws -> EntraRequest {
        guard let tunnel = settings.tunnel, tunnel.entraSetup != nil else {
            throw SessionError(message: "Microsoft Entra sign-in requires Tailcat.")
        }
        defaults.set(staysSignedIn, forKey: Self.staysKey(settings.pc))
        if !staysSignedIn, let error = EntraRequest.forgetError(EntraRequest.forget(host: settings.host, username: settings.username)) {
            throw error
        }
        let (settings, remember, redirect) = (settings, staysSignedIn, redirect)
        let saved = try staysSignedIn ? EntraProfiles.load(for: settings, defaults: defaults) : nil
        let profile = tunnel.entraSetup.flatMap(EntraEnrollment.renewalClient).flatMap { saved?.subjects[$0.uuidString] }
        // This asks the PC for its identity, and can take a while.
        let request = try await work {
            try EntraRequest(host: settings.host, username: settings.username, tunnel: tunnel, remember: remember,
                             savedProfile: profile, redirect: redirect)
        }
        try checkCancelled()
        var changed: EntraEnrollment?
        do {
            try tunnel.previousDevice?.verifyDiscovery(request.setup) { changed = $0; return false }
        } catch {
            guard let changed else { throw error }
            let isAccepted = await confirm(changed)
            // The question goes away with the form.
            try checkCancelled()
            guard isAccepted else { throw error }
        }
        try checkCancelled()
        // A renewed sign-in needs no browser.
        if request.profileID == nil {
            guard let url = request.url else { throw SessionError(message: "Could not prepare Microsoft sign-in.") }
            let callback = try await browse(url)
            try await work { try request.complete(callback) }
            try checkCancelled()
        }
        self.settings.tunnel?.entraSetup = request.setup
        self.settings.tunnel?.previousDevice = nil
        self.settings.entraProfiles = try Self.verified(request.profileID, for: self.settings, defaults: defaults)
        return request
    }

    func cancel() {
        isCancelled = true
        stopWaiting?()
        browser?.cancel()
        respond(.failure(CancellationError()))
    }

    /// Runs what blocks elsewhere. Nothing can stop the core, which may wait for minutes until
    /// somebody allows the device. After `cancel`, this leaves it to end by itself, and what it
    /// used goes away then.
    func work<Value: Sendable>(_ body: @escaping @Sendable () throws -> Value) async throws -> Value {
        try checkCancelled()
        defer { stopWaiting = nil }
        return try await withCheckedThrowingContinuation { continuation in
            let answer = Answer(continuation)
            stopWaiting = { answer.give(.failure(CancellationError())) }
            // Not in a task: Swift has few threads for those, and Tailcat needs one meanwhile.
            Thread.detachNewThread {
                let result = Result { try body() }
                DispatchQueue.main.async { MainActor.assumeIsolated { answer.give(result) } }
            }
        }
    }

    /// Takes the first of two results.
    @MainActor
    private final class Answer<Value: Sendable> {
        private var continuation: CheckedContinuation<Value, Error>?
        init(_ continuation: CheckedContinuation<Value, Error>) { self.continuation = continuation }

        func give(_ result: Result<Value, Error>) {
            continuation?.resume(with: result)
            continuation = nil
        }
    }

    private func checkCancelled() throws {
        if isCancelled { throw CancellationError() }
    }

    private func browse(_ url: URL) async throws -> URL {
        guard let scheme = URL(string: redirect)?.scheme, scheme != "https" else {
            throw SessionError(message: "This build has an invalid Kafes Entra redirect URI.")
        }
        defer { browser = nil }
        return try await withCheckedThrowingContinuation { continuation in
            response = continuation
            let browser = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { [weak self] callback, error in
                let isCancelled = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if let callback { self?.respond(.success(callback)) }
                        else if isCancelled { self?.respond(.failure(CancellationError())) }
                        // The error can contain private sign-in parameters.
                        else { self?.respond(.failure(SessionError(message: "Could not complete Microsoft sign-in."))) }
                    }
                }
            }
            browser.presentationContextProvider = self
            self.browser = browser
            if !browser.start() { respond(.failure(SessionError(message: "Could not open Microsoft sign-in."))) }
        }
    }

    /// Only the first response counts: a browser that is cancelled may still answer.
    private func respond(_ result: Result<URL, Error>) {
        response?.resume(with: result)
        response = nil
    }

    // MARK: What stays

    static func isUsed(for pc: SavedPC, defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: loginKey(pc))
    }

    static func staysSignedIn(_ pc: SavedPC, defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: staysKey(pc)) as? Bool ?? true
    }

    /// The identity of the PC that answered for this name last.
    static func setup(host: String, defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: setupKey(host))
    }

    private static func loginKey(_ pc: SavedPC) -> String { "entraLogin." + pc.account.lowercased() }
    private static func staysKey(_ pc: SavedPC) -> String { "rememberEntra." + pc.account.lowercased() }
    private static func setupKey(_ host: String) -> String { "entraSetup." + host.lowercased() }
    private static func profileKeys(_ pc: SavedPC) -> [String] {
        ["entraProfiles.", "entraProfile."].map { $0 + pc.account.lowercased() }
    }

    /// Who signed in must be who did before, for the same PC and user name.
    static func verified(_ id: String?, for settings: ConnectionSettings, defaults: UserDefaults) throws -> EntraProfiles {
        guard let id, !id.isEmpty, let setup = settings.entraSetup else {
            throw SessionError(message: "Missing Microsoft Entra account identity.")
        }
        let identity = try EntraEnrollment.verified(setup, host: settings.host)
        guard let saved = try EntraProfiles.load(for: settings, defaults: defaults) else {
            return EntraProfiles(enrollment: identity, profile: id)
        }
        guard saved.tenant == identity.tenant else { throw EntraProfiles.mismatch }
        guard let known = saved.subjects[identity.registration.uuidString] else {
            // The ID of an account is another one for each registration, so they cannot be compared.
            throw SessionError(message: "This version of Kafes signs in with another registration. Remove the PC from the list of saved PCs, then sign in again.")
        }
        guard known == id else { throw EntraProfiles.mismatch }
        return saved
    }

    /// Windows accepted the account, so this is the time to save it. Returns whether the sign-in
    /// could be saved, if it should be.
    static func remember(_ settings: ConnectionSettings, _ request: EntraRequest?, defaults: UserDefaults) throws -> Bool {
        guard settings.entraSetup != nil, settings.entraProfiles != nil, let request else {
            defaults.removeObject(forKey: loginKey(settings.pc))
            return true
        }
        try save(settings, defaults: defaults)
        return request.remember()
    }

    static func save(_ settings: ConnectionSettings, defaults: UserDefaults, tailcat: Tailcat = Tailcat()) throws {
        guard let tunnel = settings.tunnel, let setup = tunnel.entraSetup, let profiles = settings.entraProfiles else { return }
        // First of all: this PC must not be used with a password, nor with another account or
        // identity, even if the Keychain does not take the pairing.
        defaults.set(true, forKey: loginKey(settings.pc))
        try profiles.save(for: settings, defaults: defaults)
        defaults.set(setup, forKey: setupKey(settings.host))
        try tailcat.rememberPairing(tunnel, host: settings.host)
        if tunnel.pendingPairing != nil {
            var capture = CaptureChoices(host: "")
            (capture.microphone, capture.camera) = (settings.microphone, settings.camera)
            capture.save(host: settings.host, tailcat: true, defaults: defaults)
        }
    }

    static func forget(_ pc: SavedPC, defaults: UserDefaults) throws {
        // A later connection with a password leaves the profile, and maybe the sign-in.
        guard isUsed(for: pc, defaults: defaults) || profileKeys(pc).contains(where: { defaults.object(forKey: $0) != nil }) else { return }
        if let error = EntraRequest.forgetError(EntraRequest.forget(host: pc.host, username: pc.username)) { throw error }
        for key in profileKeys(pc) + [loginKey(pc), staysKey(pc)] { defaults.removeObject(forKey: key) }
    }
}

extension WorkAccount: ASWebAuthenticationPresentationContextProviding {
    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        // iOS asks for this on the main thread.
        MainActor.assumeIsolated {
            if let window { return window }
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
            return scene?.keyWindow ?? ASPresentationAnchor()
        }
    }
}
