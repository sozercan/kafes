import Foundation

/// Read public device identity through Azure's management plane, independently
/// of the RDP peer. Never send the tunnel address, a password or a token to az.
struct AzureEnrollment {
    struct VM: Decodable {
        let id: String
        let computerName: String
        let tenantId: UUID
    }

    private struct Matches: Decodable {
        let data: [VM]
        let resultTruncated: String
    }

    private struct Output: Decodable {
        let code: String
        let message: String
    }

    private struct Identity: Codable {
        let pc: String
        let tenant: UUID
        let device: UUID
        let issuer: Data
        var client: UUID?
    }

    var run: ([String]) async throws -> Data = AzureEnrollment.execute
    var script = Bundle.main.url(forResource: "entra", withExtension: "ps1")
    var clientID = Bundle.main.object(forInfoDictionaryKey: "KafesEntraClientID") as? String

    var usesPlaceholder: Bool { clientID == "12345678-1234-1234-1234-123456789012" }

    func discover(host: String, confirm: @MainActor (VM) async -> Bool) async throws -> String {
        guard let script, let clientID, let client = UUID(uuidString: clientID),
              client.uuidString != "00000000-0000-0000-0000-000000000000" else {
            throw SessionError(message: "This build lacks Azure setup or a Kafes client ID. Supply Entra setup under Options.")
        }
        let parts = host.split(separator: ":", omittingEmptySubsequences: false)
        guard let first = parts.first, (1...63).contains(first.utf8.count),
              first.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
              first.contains(where: \.isLetter), first.first != "-", first.last != "-",
              parts.count == 1 || (parts.count == 2 && (UInt16(parts[1]) ?? 0) > 0) else {
            throw SessionError(message: "Enter the Windows computer name, optionally followed by a port.")
        }
        let name = first.lowercased()
        // Look across the signed-in tenant. Never take the first of several PCs.
        let query = """
            Resources
            | where type =~ 'microsoft.compute/virtualmachines'
            | where tostring(properties.osProfile.computerName) =~ '\(name)'
            | where tostring(properties.storageProfile.osDisk.osType) =~ 'Windows'
            | project id, tenantId, computerName=tostring(properties.osProfile.computerName)
            | take 2
            """
        let body = try JSONSerialization.data(withJSONObject: [
            "query": query, "options": ["resultFormat": "objectArray"],
        ])
        try Task.checkCancellation()
        let result = try await run([
            "rest", "--method", "post", "--url",
            "https://management.azure.com/providers/Microsoft.ResourceGraph/resources?api-version=2022-10-01",
            "--body", String(decoding: body, as: UTF8.self),
        ])
        guard let matches = try? JSONDecoder().decode(Matches.self, from: result),
              matches.resultTruncated.lowercased() == "false", matches.data.count == 1,
              let vm = matches.data.first, vm.computerName.lowercased() == name,
              vm.id.range(of: #"^/subscriptions/[0-9a-f-]{36}/resourceGroups/[^/]+/providers/Microsoft\.Compute/virtualMachines/[a-z0-9_.-]+$"#,
                          options: [.regularExpression, .caseInsensitive]) != nil,
              !vm.id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw SessionError(message: "Couldn’t identify a unique Windows VM in Azure. Check the PC name or supply Entra setup under Options.")
        }

        try Task.checkCancellation()
        guard await confirm(vm) else { throw CancellationError() }
        try Task.checkCancellation()
        // The script is a fixed, signed bundle resource. No form input becomes PowerShell.
        let response = try await run([
            "vm", "run-command", "invoke", "--ids", vm.id, "--command-id", "RunPowerShellScript",
            "--scripts", "@" + script.path, "--query", "value",
        ])
        try Task.checkCancellation()
        guard let output = try? JSONDecoder().decode([Output].self, from: response),
              output.allSatisfy({ $0.code == "ComponentStatus/StdOut/succeeded" ||
                  ($0.code == "ComponentStatus/StdErr/succeeded" && $0.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }),
              output.filter({ $0.code == "ComponentStatus/StdOut/succeeded" }).count == 1,
              let text = output.first(where: { $0.code == "ComponentStatus/StdOut/succeeded" })?.message,
              let data = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              var identity = try? JSONDecoder().decode(Identity.self, from: data),
              identity.pc.lowercased() == name, identity.tenant == vm.tenantId, !identity.issuer.isEmpty else {
            throw SessionError(message: "Azure didn’t return a matching Entra identity. Check the VM’s Entra join and P2P certificate.")
        }
        // Only the Mac app chooses its registration. Rust checks the issuer,
        // device and tenant again when authenticating the TLS peer.
        identity.client = client
        return try JSONEncoder().encode(identity).base64EncodedString()
    }

    private static func execute(_ arguments: [String]) async throws -> Data {
        guard let path = ["/opt/homebrew/bin/az", "/usr/local/bin/az"].first(where: {
            FileManager.default.isExecutableFile(atPath: $0)
        }) else {
            throw SessionError(message: "Sign in with Azure CLI on this Mac or supply Entra setup under Options.")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments + ["--only-show-errors", "--output", "json"]
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            do { try process.run() } catch {
                throw SessionError(message: "Couldn’t start Azure CLI.")
            }
            if Task.isCancelled, process.isRunning { process.terminate() }
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
                    DispatchQueue.global().asyncAfter(deadline: .now() + 180, execute: timeout)
                    defer { timeout.cancel() }
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    guard process.terminationStatus == 0 else {
                        let message = arguments.first == "rest"
                            ? "Azure lookup failed. Check your Azure CLI sign-in or supply Entra setup under Options."
                            : "Azure couldn’t read the PC identity. Check VM Run Command access and the VM agent."
                        return continuation.resume(throwing: SessionError(message: message))
                    }
                    continuation.resume(returning: data)
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}
