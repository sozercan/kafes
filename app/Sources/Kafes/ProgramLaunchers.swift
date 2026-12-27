import Foundation

/// Only programs the user requested and Windows reported as started get a launcher.
/// The bundle identifies a local record. A window title, remote app ID, or file opened
/// with Kafes can never supply the command to run.
struct ProgramLaunchers {
    // Windows reports these application IDs instead of the requested executable.
    // Match only the exact built-in command, never a similarly named path.
    static let programsByAppID = InstalledApp.builtInPrograms

    struct Target: Codable, Equatable {
        let host: String
        let username: String
        let domain: String
        let program: String
        // Only an in-memory retry (e.g. Start > All Apps) can supply arguments.
        // Saved launchers still represent a program alone.
        var arguments = ""
        /// Mac files to open with the program, also only in memory.
        var files: [URL] = []
        private enum CodingKeys: String, CodingKey { case host, username, domain, program }

        /// Opens Mac files with the program Windows uses for them, on whichever PC is connected.
        static func defaultProgram(for files: [URL]) -> Target {
            Target(host: "", username: "", domain: "", program: "explorer.exe", files: files)
        }

        /// Keep the flat launcher records readable. A file opened directly has no assigned PC.
        var pc: SavedPC? { host.isEmpty ? nil : SavedPC(host: host, username: username, domain: domain) }

        var builtInAppID: String? {
            programsByAppID.first { $0.value == program.lowercased() }?.key
        }

        func matches(_ pc: SavedPC?) -> Bool {
            // Compare the fields separately. “domain\user” can also be entered as a user name.
            host.isEmpty || host.lowercased() == pc?.host.lowercased()
                && username.lowercased() == pc?.username.lowercased() && domain.lowercased() == pc?.domain.lowercased()
        }
    }

    private let defaults: UserDefaults
    private let root: URL
    private let proxyRoot: URL?
    private let executable: String?
    private var pending: [(program: String, save: Bool)] = []
    private var bundles: [String: DockAppBundle] = [:]

    init(
        defaults: UserDefaults = .standard,
        root: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Kafes"),
        proxyRoot: URL? = nil,
        executable: String? = DockAppBundle.proxyExecutable
    ) {
        self.defaults = defaults
        self.root = root
        self.proxyRoot = proxyRoot
        self.executable = executable
    }

    mutating func requested(_ program: String, arguments: String = "") {
        // Windows echoes only the executable. Keep All Apps in the queue so
        // its result cannot confirm a separate File Explorer request.
        pending.append((program, arguments.isEmpty))
    }

    /// Windows does not answer launches from before. A later one of the same program must not
    /// take the place of one of those.
    mutating func connectionLost() { pending.removeAll() }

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
            program: requested,
            root: root,
            executable: executable
        )
        let data = try PropertyListEncoder().encode(target)
        defaults.set(data, forKey: Self.key(for: bundle.url))
        let program = requested.lowercased()
        bundles[program] = bundle
        guard let id = target.builtInAppID else { return }
        // A window may have arrived before its launch result. Keep its Dock identity
        // only if the pin can unambiguously reopen this account's launcher.
        bundles[id] = bundle
        if let proxy = DockAppBundle.existingProxy(host: target.host, appID: id, root: proxyRoot),
           Self.target(for: proxy.document, defaults: defaults, proxyRoot: proxyRoot) == target {
            try proxy.refreshPin(executable: executable, program: requested)
            bundles[id] = proxy
        }
    }

    /// Different paths can end in the same executable name. Never guess between
    /// them or substitute a different full path for the one Windows reported.
    func bundle(for appID: String) -> DockAppBundle? {
        let id = appID.lowercased()
        if Self.programsByAppID[id] != nil { return bundles[id] }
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
    static func savedPrograms(for pc: SavedPC?, defaults: UserDefaults = .standard) -> [String: URL] {
        guard let pc else { return [:] }
        return savedPrograms(for: [pc], defaults: defaults)[0].programs
    }

    /// Read and validate launchers once, keeping each saved account in its original position.
    static func savedPrograms(for pcs: [SavedPC], defaults: UserDefaults) -> [(pc: SavedPC, programs: [String: URL])] {
        guard !pcs.isEmpty else { return [] }
        let byHost = Dictionary(grouping: pcs.indices) { pcs[$0].host.lowercased() }
        var result = pcs.map { (pc: $0, programs: [String: URL]()) }
        for (url, target) in saved(defaults) {
            let candidates = target.host.isEmpty ? Array(pcs.indices) : byHost[target.host.lowercased()] ?? []
            for index in candidates where target.matches(pcs[index]) {
                result[index].programs[target.program] = url
            }
        }
        return result
    }

    private static func saved(_ defaults: UserDefaults) -> [(URL, Target)] {
        defaults.dictionaryRepresentation().compactMap { key, value in
            guard key.hasPrefix(keyPrefix), let data = value as? Data,
                  let target = try? PropertyListDecoder().decode(Target.self, from: data) else { return nil }
            let path = String(key.dropFirst(keyPrefix.count))
            guard FileManager.default.fileExists(atPath: path + "/Contents/Info.plist") else { return nil }
            return (URL(fileURLWithPath: path, isDirectory: true), target)
        }
    }

    private static func savedProxies(_ defaults: UserDefaults, root: URL?) -> [(DockAppBundle, Target)] {
        saved(defaults).compactMap { _, target in
            guard let id = target.builtInAppID,
                  let proxy = DockAppBundle.existingProxy(host: target.host, appID: id, root: root) else { return nil }
            return (proxy, target)
        }
    }

    /// Older pins run an executable that opens Kafes without identifying the app.
    /// Refresh those in place without creating proxies for unpinned launchers.
    func refreshDockPins() {
        for (proxy, target) in Self.savedProxies(defaults, root: proxyRoot) {
            do {
                try proxy.refreshPin(executable: executable, program: target.program)
            } catch {
                NSLog("Kafes: could not refresh %@: %@", proxy.url.path, error.localizedDescription)
            }
        }
    }

    /// Kafes can open one Windows session at a time. Without an active session,
    /// the first recognized launcher across open events determines the account.
    /// Files belong to the one launcher they came with. If its account is unknown or there are
    /// more, they are `unclaimed`: they must not reach another PC.
    static func batch(
        for documents: [URL], session: ConnectionSettings?, pending: Target? = nil,
        defaults: UserDefaults = .standard
    ) -> (matching: [Target], other: [Target], unclaimed: [URL]) {
        var targets = documents.compactMap { target(for: $0, defaults: defaults) }
        let launchers = documents.filter { bundle(of: $0) != nil }.count
        var files = documents.filter { $0.isFileURL && bundle(of: $0) == nil }
        if !files.isEmpty, launchers == targets.count, launchers <= 1 {
            if launchers == 1 { targets[0].files = files } else { targets.append(.defaultProgram(for: files)) }
            files = []
        }
        let pc = if let session { session.persistentPC } else { (pending ?? targets.first { $0.pc != nil })?.pc }
        var matching: [Target] = []
        var other: [Target] = []
        for target in targets {
            if target.matches(pc) { matching.append(target) } else { other.append(target) }
        }
        return (matching, other, files)
    }

    /// A launcher opens its own Info.plist with Kafes, including when Kafes is already
    /// running. Only the local record supplies the program and account.
    static func target(
        for document: URL, defaults: UserDefaults = .standard, proxyRoot: URL? = nil
    ) -> Target? {
        guard let bundle = bundle(of: document) else { return nil }
        let record = key(for: bundle)
        if let data = defaults.data(forKey: record) {
            return try? PropertyListDecoder().decode(Target.self, from: data)
        }
        // A legacy proxy is scoped to a PC, not a user. Never guess between accounts.
        let matches = savedProxies(defaults, root: proxyRoot).filter { key(for: $0.0.url) == record }
        return matches.count == 1 ? matches[0].1 : nil
    }

    private static func bundle(of document: URL) -> URL? {
        guard document.isFileURL, document.lastPathComponent == "Info.plist" else { return nil }
        let contents = document.deletingLastPathComponent()
        let bundle = contents.deletingLastPathComponent()
        guard contents.lastPathComponent == "Contents", bundle.pathExtension == "app" else { return nil }
        return bundle
    }

    private static let keyPrefix = "launcher."

    private static func key(for bundle: URL) -> String {
        keyPrefix + bundle.resolvingSymlinksInPath().path
    }
}
