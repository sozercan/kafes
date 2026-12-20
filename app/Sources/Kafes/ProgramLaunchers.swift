import Foundation

/// Only programs the user requested and Windows reported as started get a launcher.
/// The bundle identifies a local record. A window title, remote app ID, or file opened
/// with Kafes can never supply the command to run.
struct ProgramLaunchers {
    struct Target: Codable, Equatable {
        let host: String
        let username: String
        let domain: String
        let program: String
        // Only an in-memory retry (e.g. Start > All Apps) can supply arguments.
        // Saved launchers still represent a program alone.
        var arguments = ""
        private enum CodingKeys: String, CodingKey { case host, username, domain, program }

        func matches(_ session: ConnectionSettings) -> Bool {
            !session.insecure && matches(host: session.host, username: session.username, domain: session.domain)
        }

        func matches(host: String, username: String, domain: String) -> Bool {
            self.host.lowercased() == host.lowercased()
                && self.username.lowercased() == username.lowercased()
                && self.domain.lowercased() == domain.lowercased()
        }
    }

    private let defaults: UserDefaults
    private let root: URL
    private let executable: String?
    private var pending: [(program: String, save: Bool)] = []
    private var bundles: [String: DockAppBundle] = [:]

    init(
        defaults: UserDefaults = .standard,
        root: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Kafes"),
        executable: String? = DockAppBundle.proxyExecutable
    ) {
        self.defaults = defaults
        self.root = root
        self.executable = executable
    }

    mutating func requested(_ program: String, arguments: String = "") {
        // Windows echoes only the executable. Keep All Apps in the queue so
        // its result cannot confirm a separate File Explorer request.
        pending.append((program, arguments.isEmpty))
    }

    mutating func completed(_ program: String, ok: Bool, settings: ConnectionSettings) throws {
        guard let index = pending.firstIndex(where: { $0.program == program }) else { return }
        let (requested, save) = pending.remove(at: index)
        guard save, ok, !settings.insecure else { return }
        let target = Target(host: settings.host, username: settings.username, domain: settings.domain, program: requested)
        let bundle = try DockAppBundle.prepare(
            host: target.host,
            appID: [target.domain, target.username, requested].joined(separator: "\0"),
            name: DockAppBundle.displayName(title: "", appID: requested),
            launcher: true,
            root: root,
            executable: executable
        )
        let data = try PropertyListEncoder().encode(target)
        defaults.set(data, forKey: Self.key(for: bundle.url))
        bundles[requested.lowercased()] = bundle
    }

    /// Different paths can end in the same executable name. Never guess between
    /// them or substitute a different full path for the one Windows reported.
    func bundle(for appID: String) -> DockAppBundle? {
        let id = appID.lowercased()
        let last = { (path: String) in path.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last }
        guard let name = last(id) else { return nil }
        if name != id, let exact = bundles[id] { return exact }
        let matches = bundles.filter { program, _ in
            last(program) == name && (name == id || name == program)
        }
        return matches.count == 1 ? matches.first?.value : nil
    }

    /// The Start menu reads the same local records as Spotlight. A bundle supplies
    /// its icon only, never the program to execute.
    static func savedPrograms(for session: ConnectionSettings, defaults: UserDefaults = .standard) -> [String: URL] {
        guard !session.insecure else { return [:] }
        var programs: [String: URL] = [:]
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix(keyPrefix) {
            guard let data = value as? Data,
                  let target = try? PropertyListDecoder().decode(Target.self, from: data),
                  target.matches(session) else { continue }
            let path = String(key.dropFirst(keyPrefix.count))
            if FileManager.default.fileExists(atPath: path + "/Contents/Info.plist") {
                programs[target.program] = URL(fileURLWithPath: path, isDirectory: true)
            }
        }
        return programs
    }

    /// Kafes can open one Windows session at a time. Without an active session,
    /// the first recognized launcher across open events determines the account.
    static func batch(
        for documents: [URL], session: ConnectionSettings?, pending: Target? = nil,
        defaults: UserDefaults = .standard
    ) -> (matching: [Target], other: [Target]) {
        let targets = documents.compactMap { target(for: $0, defaults: defaults) }
        guard let first = pending ?? targets.first else { return ([], []) }
        var matching: [Target] = []
        var other: [Target] = []
        for target in targets {
            let matches = session.map { target.matches($0) }
                ?? target.matches(host: first.host, username: first.username, domain: first.domain)
            if matches { matching.append(target) } else { other.append(target) }
        }
        return (matching, other)
    }

    /// A launcher opens its own Info.plist with Kafes, including when Kafes is already
    /// running. Consult local preferences by path without reading the file's contents.
    static func target(for document: URL, defaults: UserDefaults = .standard) -> Target? {
        guard document.isFileURL, document.lastPathComponent == "Info.plist" else { return nil }
        let contents = document.deletingLastPathComponent()
        guard contents.lastPathComponent == "Contents",
              let data = defaults.data(forKey: key(for: contents.deletingLastPathComponent())) else { return nil }
        return try? PropertyListDecoder().decode(Target.self, from: data)
    }

    private static let keyPrefix = "launcher."

    private static func key(for bundle: URL) -> String {
        keyPrefix + bundle.resolvingSymlinksInPath().path
    }
}
