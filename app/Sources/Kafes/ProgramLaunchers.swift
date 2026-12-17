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

        func matches(_ session: ConnectionSettings) -> Bool {
            !session.insecure && host.lowercased() == session.host.lowercased()
                && username.lowercased() == session.username.lowercased()
                && domain.lowercased() == session.domain.lowercased()
        }
    }

    private let defaults: UserDefaults
    private let root: URL
    private let executable: String?
    private var pending: [String] = []
    private var bundles: [String: DockAppBundle] = [:]

    init(
        defaults: UserDefaults = .standard,
        root: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Kafes"),
        executable: String? = Bundle.main.executablePath
    ) {
        self.defaults = defaults
        self.root = root
        self.executable = executable
    }

    mutating func requested(_ program: String) {
        pending.append(program)
    }

    mutating func completed(_ program: String, ok: Bool, settings: ConnectionSettings) throws {
        guard let index = pending.firstIndex(of: program) else { return }
        let requested = pending.remove(at: index)
        guard ok, !settings.insecure else { return }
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
        if let exact = bundles[id] { return exact }
        let last = { (path: String) in path.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last }
        guard let name = last(id) else { return nil }
        let matches = bundles.filter { program, _ in
            last(program) == name && (name == id || name == program)
        }
        return matches.count == 1 ? matches.first?.value : nil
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

    private static func key(for bundle: URL) -> String {
        "launcher." + bundle.resolvingSymlinksInPath().path
    }
}
