import Foundation
import XCTest

@testable import Kafes

final class AzureEnrollmentTests: XCTestCase {
    private let tenant = UUID().uuidString
    private let client = UUID().uuidString
    private let device = UUID().uuidString
    private let vmID = "/subscriptions/\(UUID())/resourceGroups/demo/providers/Microsoft.Compute/virtualMachines/different-resource-name"
    private let script = URL(fileURLWithPath: "/Kafes.app/Contents/Resources/entra.ps1")

    private func lookup(count: Int = 1, name: String = "DESK-42", truncated: Bool = false) throws -> Data {
        let vm = ["id": vmID, "tenantId": tenant, "computerName": name]
        return try JSONSerialization.data(withJSONObject: [
            "data": Array(repeating: vm, count: count), "resultTruncated": String(truncated),
        ])
    }

    private func response(name: String = "desk-42", wrongTenant: Bool = false, error: String = "") throws -> Data {
        let value = try JSONSerialization.data(withJSONObject: [
            "pc": name, "tenant": wrongTenant ? UUID().uuidString : tenant, "device": device,
            "issuer": Data([1, 2, 3]).base64EncodedString(), "client": UUID().uuidString,
        ])
        return try JSONSerialization.data(withJSONObject: [
            ["code": "ComponentStatus/StdOut/succeeded", "message": value.base64EncodedString() + "\r\n"],
            ["code": "ComponentStatus/StdErr/succeeded", "message": error],
        ])
    }

    func testReadsOnlyConfirmedVMAndUsesLocalClient() async throws {
        var calls: [[String]] = []
        let discovery = AzureEnrollment(run: { args in
            calls.append(args)
            return try args.first == "rest" ? self.lookup() : self.response()
        }, script: script, clientID: client)
        let setup = try await discovery.discover(host: "Desk-42:3390") { vm in
            XCTAssertEqual(vm.id, self.vmID)
            XCTAssertEqual(calls.count, 1)
            return true
        }
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(calls[0].last?.contains("'desk-42'") == true)
        XCTAssertEqual(calls[1], [
            "vm", "run-command", "invoke", "--ids", vmID, "--command-id", "RunPowerShellScript",
            "--scripts", "@" + script.path, "--query", "value",
        ])
        let data = try XCTUnwrap(Data(base64Encoded: setup))
        let result = try JSONDecoder().decode([String: String].self, from: data)
        XCTAssertEqual(result, ["pc": "desk-42", "device": device, "issuer": "AQID", "client": client, "tenant": tenant])
    }

    func testInvalidHostOrMissingRegistrationNeverStartsCLI() async throws {
        var discovery = AzureEnrollment(run: { _ in XCTFail("Unexpected lookup"); return Data() },
                                        script: script, clientID: client)
        for host in ["", "127.0.0.1", "pc.local", "pc:0", "desk' | take 1", "pc:3389:9"] {
            do {
                _ = try await discovery.discover(host: host) { _ in XCTFail("Unexpected prompt"); return false }
                XCTFail("Accepted invalid host")
            } catch is SessionError {}
        }
        for id in [nil, "invalid", "00000000-0000-0000-0000-000000000000"] {
            discovery.clientID = id
            do {
                _ = try await discovery.discover(host: "desk-42") { _ in XCTFail("Unexpected prompt"); return false }
                XCTFail("Accepted missing or malformed client")
            } catch is SessionError {}
        }
    }

    func testNoRemoteCommandForAmbiguousOrCancelledLookup() async throws {
        for result in try [lookup(count: 0), lookup(count: 2), lookup(name: "other"), lookup(truncated: true)] {
            let discovery = AzureEnrollment(run: { args in
                XCTAssertEqual(args.first, "rest")
                return result
            }, script: script, clientID: client)
            do {
                _ = try await discovery.discover(host: "desk-42") { _ in XCTFail("Unexpected prompt"); return false }
                XCTFail("Unexpected enrollment")
            } catch is SessionError {}
        }
        let discovery = AzureEnrollment(run: { args in
            XCTAssertEqual(args.first, "rest")
            return try self.lookup()
        }, script: script, clientID: "12345678-1234-1234-1234-123456789012")
        XCTAssertTrue(discovery.usesPlaceholder)
        do {
            _ = try await discovery.discover(host: "desk-42") { _ in false }
            XCTFail("Ignored cancellation")
        } catch is CancellationError {}
    }

    func testRejectsUnrelatedOrFailedRunCommandOutput() async throws {
        for output in try [response(name: "other"), response(wrongTenant: true), response(error: "failed"), Data()] {
            let discovery = AzureEnrollment(run: { args in
                try args.first == "rest" ? self.lookup() : output
            }, script: script, clientID: client)
            do {
                _ = try await discovery.discover(host: "desk-42") { _ in true }
                XCTFail("Accepted untrusted output")
            } catch is SessionError {}
        }
    }
}
