import Foundation

/// PowerShell commands that Kafes runs on the PC, apart from what the user starts there. Each
/// answers in a file of its own, in the folder that Kafes shares for opened files.
@MainActor
final class PowerShell {
    // Windows echoes this in the launch result.
    nonisolated static let program = "powershell.exe"

    private let launch: (_ program: String, _ arguments: String) -> Bool
    private var running: [UUID: (timer: Timer, file: URL, completion: (Result<Data, Error>) -> Void)] = [:]
    /// Launches of `program` without a result yet, and the command each is for. The user can
    /// start PowerShell as well. Windows answers in the order of the launches.
    private var launches: [UUID?] = []

    init(launch: @escaping (_ program: String, _ arguments: String) -> Bool) {
        self.launch = launch
    }

    /// A new file for one command. Removes those of earlier ones that ended without Kafes.
    nonisolated static func file(_ prefix: String, _ suffix: String, in folder: URL) -> URL {
        let old = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in old {
            // Windows apps can save files of their own in the folder.
            let name = file.lastPathComponent
            guard name.hasPrefix(prefix), name.hasSuffix(suffix),
                  UUID(uuidString: String(name.dropFirst(prefix.count).dropLast(suffix.count))) != nil else { continue }
            unlink(file.path)
        }
        return folder.appendingPathComponent(prefix + UUID().uuidString + suffix)
    }

    /// PowerShell gets a single command line. Only Kafes supplies the script and filename.
    nonisolated static func command(_ lines: String) -> String {
        lines.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
    }

    /// Read a request and replace it with "OK" or the error in one round trip to the shared drive.
    nonisolated static func exchange(file: String, _ body: String) -> String {
        command(#"""
        $ErrorActionPreference = 'Stop';
        $file = [IO.File]::Open('\\tsclient\Kafes\\#(file)', 'Open', 'ReadWrite');
        try {
          \#(body)
          $answer = 'OK'
        } catch { $answer = $_.Exception.Message };
        $answer = [Text.Encoding]::UTF8.GetBytes($answer);
        $file.SetLength(0); $file.Write($answer, 0, $answer.Length); $file.Close()
        """#)
    }

    func send(_ request: Data, file: URL, script: String, timeout: TimeInterval,
              completion: @escaping (Result<Void, Error>) -> Void) -> Bool {
        run(script, file: file, request: request, limit: 1 << 12, timeout: timeout) { result in
            completion(result.flatMap { answer in
                let text = String(decoding: answer, as: UTF8.self)
                return text == "OK" ? .success(()) : .failure(SessionError(message: text))
            })
        }
    }

    /// Runs `script` and gives what it wrote to `file`, which goes away then. A `request` waits
    /// there for the script to replace it. Returns whether Kafes could ask for it.
    func run(
        _ script: String, file: URL, request: Data = Data(), limit: Int, timeout: TimeInterval,
        completion: @escaping (Result<Data, Error>) -> Void
    ) -> Bool {
        if !request.isEmpty {
            guard FileManager.default.createFile(atPath: file.path, contents: request, attributes: [.posixPermissions: 0o600]) else {
                return false
            }
        }
        guard launch(Self.program, "-NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -Command \"\(script)\"") else {
            unlink(file.path)
            return false
        }
        let id = UUID()
        let deadline = Date() + timeout
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            MainActor.assumeIsolated {
                if let answer = Self.answer(in: file, to: request, limit: limit) {
                    self.end(id, answer)
                } else if Date() > deadline {
                    self.end(id, .failure(SessionError(message: "The PC did not answer.")))
                }
            }
        }
        running[id] = (timer, file, completion)
        launches.append(id)
        RunLoop.main.add(timer, forMode: .common)
        return true
    }

    private func end(_ id: UUID, _ result: Result<Data, Error>) {
        guard let command = running.removeValue(forKey: id) else { return }
        command.timer.invalidate()
        unlink(command.file.path)
        command.completion(result)
    }

    /// What Windows wrote, once it is done with the file.
    private static func answer(in file: URL, to request: Data, limit: Int) -> Result<Data, Error>? {
        guard !OpenedFiles.isBeingWritten(file) else { return nil }
        // The PC can replace or grow the file at any time, so check and limit what is really read.
        let descriptor = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            return errno == ENOENT ? nil : .failure(CocoaError(.fileReadUnknown))
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            return .failure(CocoaError(.fileReadUnknown))
        }
        do {
            // PowerShell creates or empties the file before it writes.
            // Until then, it holds the request, which can be longer than any answer.
            guard let data = try handle.read(upToCount: max(limit, request.count) + 1), !data.isEmpty, data != request else {
                return nil
            }
            guard data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
            return .success(data)
        } catch {
            return .failure(error)
        }
    }

    /// PowerShell opens a console window for a moment before it hides it.
    func isConsole(appID: String) -> Bool { isRunning && Self.isConsole(appID: appID) }

    nonisolated static func isConsole(appID: String) -> Bool {
        let id = appID.lowercased()
        return id == "microsoft.windowsterminal_8wekyb3d8bbwe!app" || id.hasSuffix("\\" + program)
    }

    /// Whether a console window may come up now.
    var isRunning: Bool { !running.isEmpty }

    func userLaunched(_ program: String) {
        if program == Self.program { launches.append(nil) }
    }

    /// Windows does not answer launches from before.
    func connectionLost() { launches.removeAll() }

    /// Whether this was the answer to one of the commands above, which the user did not start.
    func completed(_ program: String, failure: String?) -> Bool {
        guard program == Self.program, !launches.isEmpty, let id = launches.removeFirst() else { return false }
        if let failure { end(id, .failure(SessionError(message: failure))) }
        return true
    }
}
