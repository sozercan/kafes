import CKafes
import Foundation
import Security

/// A single Rust-owned sign-in, used serially on a worker queue and then borrowed
/// for session creation. Neither the PoP key nor its token crosses the C interface.
final class EntraRequest: @unchecked Sendable {
    static let nativeRedirect = "https://login.microsoftonline.com/common/oauth2/nativeclient"

    let handle: OpaquePointer
    let setup: String
    let redirect: String
    let broker: Bool

    init(
        host: String, username: String, tunnel: Tailcat.Tunnel, remember: Bool = false, savedProfile: String? = nil,
        redirect: String = EntraRequest.nativeRedirect, broker: Bool = false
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
        #if os(iOS)
        default: return SessionError(message: "Could not remove the saved Microsoft sign-in (Keychain error \(status)). Try again.")
        #else
        case errSecInteractionNotAllowed:
            return SessionError(message: "Could not remove the sign-in. Unlock Keychain and try again.")
        case errSecAuthFailed, errSecUserCanceled:
            return SessionError(message: "Could not remove the sign-in. Allow Kafes access to this item in Keychain Access and try again.")
        case errSecNoSuchKeychain:
            return SessionError(message: "Could not remove the sign-in. Open the login Keychain in Keychain Access and try again.")
        default:
            return SessionError(message: "Could not remove the sign-in (Keychain error \(status)). Check Keychain Access and try again.")
        #endif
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
