import AppKit
import MSAL
import XCTest

@testable import KafesBroker
@testable import KafesBrokerKit

final class BrokerTests: XCTestCase {
    let tenant = UUID()
    let account = "user@example.com"

    private func target() throws -> BrokerTarget {
        try BrokerTarget(tenant: tenant.uuidString, username: account, pc: "DESK-42")
    }

    @MainActor
    func testUnconfiguredBuildShowsRequirementsAndDisablesBothActions() throws {
        _ = NSApplication.shared
        let controller = CheckViewController()
        let stack = try XCTUnwrap(controller.view as? NSStackView)
        let size = stack.fittingSize
        XCTAssertGreaterThanOrEqual(size.width, 420)
        XCTAssertGreaterThan(size.height, 240)
        XCTAssertLessThan(size.height, 650)
        let buttons = stack.arrangedSubviews.compactMap { $0 as? NSStackView }
            .flatMap { $0.arrangedSubviews.compactMap { $0 as? NSButton } }
        XCTAssertEqual(buttons.count, 2)
        XCTAssertTrue(buttons.allSatisfy { !$0.isEnabled })
        let status = try XCTUnwrap(stack.arrangedSubviews.last as? NSTextField)
        XCTAssertTrue(status.stringValue.contains("KafesEntraClientID"))
        XCTAssertTrue(status.stringValue.contains("callback"))
        XCTAssertTrue(status.stringValue.contains("Keychain"))
    }

    func testRequiresAnExplicitClientMatchingCallbackAndKeychainGroup() throws {
        let callback = "msauth.org.example.Test://auth"
        let groups = ["EXAMPLE.com.microsoft.identity.universalstorage"]
        let info = [
            "CFBundleIdentifier": "org.example.Test", "KafesEntraClientID": UUID().uuidString,
            "KafesEntraRedirectURI": callback,
        ]
        let configuration = try BrokerConfiguration(info: info, keychainGroups: groups)
        XCTAssertEqual(configuration.redirect, callback)
        XCTAssertEqual(configuration.client.uuidString, info["KafesEntraClientID"])
        XCTAssertThrowsError(try BrokerConfiguration(info: info, keychainGroups: []))
        for key in info.keys {
            var missing = info
            missing.removeValue(forKey: key)
            XCTAssertThrowsError(try BrokerConfiguration(info: missing, keychainGroups: groups))
        }
        for id in ["", "00000000-0000-0000-0000-000000000000", "63896e48-3d27-4ce2-9968-610b4af62c5d"] {
            var other = info
            other["KafesEntraClientID"] = id
            XCTAssertThrowsError(try BrokerConfiguration(info: other, keychainGroups: groups)) { error in
                if id == "63896e48-3d27-4ce2-9968-610b4af62c5d" {
                    XCTAssertTrue(error.localizedDescription.contains("Windows App client is browser-only"))
                    XCTAssertTrue(error.localizedDescription.contains("Company Portal"))
                }
            }
        }
        for redirect in ["https://example.org", "msauth.org.other.Test://auth", callback + "/extra", callback + "?x=1"]
        {
            var other = info
            other["KafesEntraRedirectURI"] = redirect
            XCTAssertThrowsError(try BrokerConfiguration(info: other, keychainGroups: groups))
        }
    }

    func testAuthorityAndResourceCannotBeSuppliedAsURLs() throws {
        XCTAssertEqual(
            try target().resource.absoluteString,
            "ms-device-service://termsrv.wvd.microsoft.com/name/DESK-42/user_impersonation")
        for pc in ["", "-pc", "pc-", "a.b", "1234", "a/other", "a?x", "a:3390", String(repeating: "a", count: 64)] {
            XCTAssertThrowsError(try BrokerTarget(tenant: tenant.uuidString, username: account, pc: pc))
        }
        XCTAssertThrowsError(try BrokerTarget(tenant: "common", username: account, pc: "desk"))
        XCTAssertThrowsError(try BrokerTarget(tenant: tenant.uuidString, username: "a@b@c", pc: "desk"))
    }

    func testGrantMatchesAccountTenantPCAndProofType() throws {
        let request = try target()
        func validate(
            id: UUID? = nil, name: String? = nil, scope: String? = nil,
            scheme: String = "PoP", expires: Date = .distantFuture
        ) throws {
            try request.validate(
                tenantID: (id ?? tenant).uuidString, account: name ?? account.uppercased(),
                scopes: [scope ?? request.resource.absoluteString], scheme: scheme, expires: expires)
        }
        try validate()
        XCTAssertThrowsError(try validate(id: UUID()))
        XCTAssertThrowsError(try validate(name: "other@example.com"))
        XCTAssertThrowsError(
            try validate(scope: request.resource.absoluteString.replacingOccurrences(of: "42", with: "41")))
        XCTAssertThrowsError(try validate(scheme: "Bearer"))
        XCTAssertThrowsError(try validate(expires: .distantPast))
    }

    @MainActor
    func testInteractiveMSALRequestOffersWebAuthnInTheSystemSession() throws {
        _ = NSApplication.shared
        let presenter = NSViewController()
        let target = try target()
        let proof = try BrokerProof(resource: target.resource)
        let request = target.interactiveParameters(presenter: presenter, proof: proof)

        XCTAssertEqual(MSALGlobalConfig.brokerAvailability, .auto)
        XCTAssertEqual(request.webviewParameters.webviewType, .authenticationSession)
        XCTAssertFalse(request.webviewParameters.prefersEphemeralWebBrowserSession)
        XCTAssertTrue(request.webviewParameters.parentViewController === presenter)
        XCTAssertEqual(request.extraQueryParameters, ["webauthn": "1"])
        XCTAssertEqual(request.loginHint, account)
        XCTAssertEqual(request.scopes, [target.resource.absoluteString])
        XCTAssertTrue(request.authenticationScheme as? MSALAuthenticationSchemePop === proof.scheme)
    }

    func testProofMustUseTheCurrentRequestsKey() throws {
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary
        let key = try XCTUnwrap(SecKeyCreateRandomKey(attributes, nil))
        let resource = try target().resource
        let proof = try BrokerProof(resource: resource, key: key)
        XCTAssertNotNil(proof.scheme.externalKeyPair)
        let message = "aGVhZGVy.c3ludGhldGlj"
        let signature =
            try XCTUnwrap(
                SecKeyCreateSignature(
                    key, .rsaSignatureMessagePKCS1v15SHA256,
                    Data(message.utf8) as CFData, nil)) as Data
        let signed =
            message + "."
            + signature.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        try proof.verify(signed)
        let other = try BrokerProof(resource: resource)
        XCTAssertThrowsError(try other.verify(signed))
        XCTAssertThrowsError(try proof.verify("x" + signed))
        XCTAssertThrowsError(try proof.verify("invalid"))
    }

    private func identity(_ subject: String = "subject") throws -> BrokerIdentity {
        let tenant = try XCTUnwrap(UUID(uuidString: "aed129f9-70d1-43d4-ac8a-83ad6196c584"))
        let client = UUID()
        return try BrokerIdentity(
            tenant: tenant, client: client,
            claims: [
                "iss": "https://login.microsoftonline.com/\(tenant.uuidString.lowercased())/v2.0",
                "aud": client.uuidString, "sub": subject,
            ], deviceSSO: true)
    }

    func testProfileMatchesIronRDPAndRequiresTenantClientAndSubject() throws {
        XCTAssertEqual(try identity().profileID, "fSJNp56N3UXfnPQiVNpde1luWLZu7ta4G0T-9MTTo0I")
        let client = UUID()
        let valid = [
            "iss": "https://login.microsoftonline.com/\(tenant.uuidString.lowercased())/v2.0",
            "aud": client.uuidString, "sub": "subject",
        ]
        for (field, value) in [("iss", "https://example.com"), ("aud", UUID().uuidString), ("sub", "")] {
            var claims = valid
            claims[field] = value
            XCTAssertThrowsError(try BrokerIdentity(tenant: tenant, client: client, claims: claims, deviceSSO: true))
        }
    }

    @MainActor
    func testRenewalUsesInteractionOnlyWhenRequired() async throws {
        let expected = try identity()
        for failure: Error in [
            Broker.Lookup.missing, NSError(domain: MSALErrorDomain, code: MSALError.interactionRequired.rawValue),
        ] {
            var calls = [Bool]()
            let resolved = try await Broker.resolve(savedProfile: expected.profileID) { silent in
                calls.append(silent)
                if silent { throw failure }
                return expected
            }
            XCTAssertEqual(calls, [true, false])
            XCTAssertEqual(resolved.profileID, expected.profileID)
        }
        for saved in [nil, expected.profileID] {
            var calls = [Bool]()
            _ = try await Broker.resolve(savedProfile: saved) { silent in
                calls.append(silent)
                return expected
            }
            XCTAssertEqual(calls, [saved != nil])
        }
    }

    @MainActor
    func testWrongAccountCancellationAndOtherErrorsStopSignIn() async throws {
        let expected = try identity()
        let other = try identity("different")
        for failure: Error? in [
            nil, CancellationError(), NSError(domain: NSURLErrorDomain, code: -1), Broker.Lookup.missing,
        ] {
            var calls = [Bool]()
            do {
                _ = try await Broker.resolve(savedProfile: expected.profileID) { silent in
                    calls.append(silent)
                    if silent, let failure { throw failure }
                    return other
                }
                XCTFail("Unexpected sign-in")
            } catch {
                XCTAssertEqual(calls, failure is Broker.Lookup ? [true, false] : [true])
            }
        }
    }

    func testSDKErrorDescriptionsAreNotShown() {
        for domain in [MSALErrorDomain, NSURLErrorDomain] {
            let error = NSError(domain: domain, code: -42, userInfo: [NSLocalizedDescriptionKey: "secret"])
            XCTAssertFalse(CheckError.describe(error).contains("secret"))
        }
    }
}
