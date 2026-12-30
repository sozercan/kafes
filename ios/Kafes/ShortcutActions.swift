import AppIntents
import SwiftUI

/// A program that Kafes offers on one of these PCs.
struct ShortcutApp: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Windows App"
    static let defaultQuery = AppQuery()

    let pc: SavedPC
    let program: Program
    /// A PNG from the PC.

    var command: String { program.id }

    /// Neither part contains a line break.
    var id: String { "\(pc.accountKey)\n\(command.lowercased())" }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(program.title)", subtitle: "\(pc.account)",
                              image: program.icon.map { DisplayRepresentation.Image(data: $0) } ?? .init(systemName: program.symbol))
    }

    private static func recent(in defaults: UserDefaults) -> [Program] {
        Program.recent(defaults.string(forKey: "recentPrograms") ?? "")
    }

    /// The programs that every PC has or that were opened here, and what the PC listed.
    private static func apps(for pc: SavedPC, recent: [Program], defaults: UserDefaults, includePairs: Bool = true) -> [ShortcutApp] {
        let listed = InstalledApps.saved(for: pc, defaults: defaults)
        let installed = listed.map {
            ShortcutApp(pc: pc, program: Program(id: $0.program, title: $0.name, symbol: "macwindow", icon: $0.icon))
        }
        // The PC can have another ID for one of these.
        let withIcon = Program.addingIcons(from: listed)
        let known = { (program: Program) in ShortcutApp(pc: pc, program: withIcon(program)) }
        var seen = Set<String>()
        // The PC has better names than those made from what the user typed.
        let pairs = includePairs ? AppPair.all(on: pc, defaults: defaults).map { ShortcutApp(pc: pc, program: $0.program) } : []
        return (pairs + Program.builtIn.map(known) + installed + recent.map(known)).filter { seen.insert($0.program.key).inserted }
    }

    static func all(in defaults: UserDefaults = .standard) -> [ShortcutApp] {
        let recent = recent(in: defaults)
        return SavedPC.all(in: defaults).flatMap { apps(for: $0, recent: recent, defaults: defaults) }
    }

    static func resolve(
        _ identifiers: [String], in defaults: UserDefaults, idOf: (ShortcutApp) -> String = { $0.id }
    ) -> [ShortcutApp] {
        let pcs = Dictionary(SavedPC.all(in: defaults).map { ($0.accountKey, $0) }, uniquingKeysWith: { first, _ in first })
        let recent = recent(in: defaults)
        var requested: [SavedPC: Set<String>] = [:]
        let requests = identifiers.compactMap { identifier -> (id: String, pc: SavedPC, command: String)? in
            let parts = identifier.split(separator: "\n", maxSplits: 1).map(String.init)
            guard parts.count == 2, let pc = pcs[parts[0]] else { return nil }
            requested[pc, default: []].insert(identifier)
            return (identifier, pc, parts[1])
        }
        var matches: [String: ShortcutApp] = [:]
        for (pc, var remaining) in requested {
            // Keep the first match for each full ID and stop when this PC's requests are satisfied.
            let needsPairs = remaining.contains { $0.hasPrefix(pc.accountKey + "\nkafes-pair:") }
            for app in apps(for: pc, recent: recent, defaults: defaults, includePairs: needsPairs) {
                guard let id = remaining.remove(idOf(app)) else { continue }
                matches[id] = app
                if remaining.isEmpty { break }
            }
        }
        // A shortcut keeps working when its program is no longer a recent one.
        return requests.compactMap {
            if let match = matches[$0.id] { return match }
            return AppPair.isPair($0.command) ? nil : ShortcutApp(pc: $0.pc, program: .named($0.command))
        }
    }

    struct AppQuery: EntityStringQuery {
        func entities(for identifiers: [String]) async -> [ShortcutApp] {
            ShortcutApp.resolve(identifiers, in: .standard)
        }

        func entities(matching string: String) async -> [ShortcutApp] {
            let query = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return ShortcutApp.all().filter { $0.matches(query, title: $0.program.title) }
        }

        func suggestedEntities() async -> [ShortcutApp] { ShortcutApp.all() }
    }
}

extension ConnectionSettings {
    /// What the connection form was last used with, for a PC it was used for. Throws if the user
    /// has to enter something first.
    @MainActor static func saved(for pc: SavedPC, program: String?, defaults: UserDefaults = .standard) throws -> ConnectionSettings {
        guard !WorkAccount.isUsed(for: pc, defaults: defaults) else {
            throw SessionError(message: "Connect to \(pc.host) in Kafes first, as its work account has to sign in there.")
        }
        guard !Keychain.isPendingAccount(pc.account, defaults: defaults),
              let password = Keychain.password(account: pc.account), !password.isEmpty else {
            throw SessionError(message: "Kafes has no password for \(pc.host). Connect once in the app, and save it.")
        }
        let tailcat = TailcatRoute.isUsed(host: pc.host, defaults: defaults)
        var settings = ConnectionSettings(host: pc.host, username: pc.username, password: password, domain: pc.domain)
        settings.choices = .saved(host: pc.host, tailcat: tailcat, defaults: defaults)
        // A shortcut that opens an app supplies its own program.
        if program == nil {
            settings.mode = defaults.string(forKey: "mode").flatMap(Mode.init) ?? .apps
            settings.startup = .saved(defaults.string(forKey: "startProgram"))
        }
        if tailcat {
            settings.tunnel = try Tailcat().tunnel(host: pc.host, address: "", isUnpaired: TailcatRoute.isUnpaired(host: pc.host, defaults: defaults))
        }
        return settings
    }
}

extension Connection {
    /// For a shortcut, which never ends one connection to make another. Returns once connected
    /// and once Windows was asked for the program, so that the next action of the shortcut can go
    /// on from there.
    func run(on pc: SavedPC, program: String?) async throws {
        // The app may just have been started for this.
        for _ in 0..<50 where appWindows.isEmpty { try await Task.sleep(nanoseconds: 100_000_000) }
        guard let window = focused ?? appWindows.first else { throw SessionError(message: "Kafes did not open.") }
        let isNew = phase == .disconnected
        if let settings, phase != .disconnected {
            try settings.checkShortcut(to: pc, opensApp: program != nil)
        } else if WorkAccount.isUsed(for: pc) {
            try await connectFromStartScreen(to: pc, opensApp: program != nil, in: window)
        } else {
            var settings = try ConnectionSettings.saved(for: pc, program: program)
            settings.choices.extras = extras(host: pc.host, tailcat: settings.tunnel != nil)
            // The user can have turned them on since the last connection.
            if let refused = await settings.choices.capture.request() {
                throw SessionError(message: "Kafes cannot use the \(refused). Allow it in Settings → Apps → Kafes, or do not share it with \(pc.host).")
            }
            guard phase == .disconnected else { throw SessionError(message: "Kafes connected to a PC meanwhile. Try again.") }
            connect(settings, from: window)
        }
        try await untilConnected(to: pc)
        guard let program else { return }
        if isNew {
            if !isDesktop { expect(program, in: window) }
            // Windows may still be listing what is open from before.
            try await Task.sleep(nanoseconds: 1_000_000_000)
            // The user can have gone on to another PC meanwhile.
            try await untilConnected(to: pc)
        }
        // The user can also change to the desktop while a shortcut waits.
        try settings?.checkShortcut(to: pc, opensApp: true)
        // The user can have closed it meanwhile.
        guard let target = appWindows.contains(where: { $0 === window }) ? window : focused ?? appWindows.first else {
            throw SessionError(message: "Kafes has no window for \(Program.named(program).title).")
        }
        // The user can have gone to the list of apps meanwhile.
        guard isNew && window.opening != nil ? openExpected(program, in: target) : open(program, in: target) else {
            throw SessionError(message: "Kafes could not ask \(pc.host) for \(self.program(program).title). Try again.")
        }
    }

    private func untilConnected(to pc: SavedPC) async throws {
        // Somebody may have to allow the device on the PC first.
        let deadline = Date(timeIntervalSinceNow: 180)
        // The user can connect to another PC meanwhile.
        while phase != .connected || settings?.pc != pc {
            guard phase != .disconnected, settings?.pc == pc else {
                throw SessionError(message: problem?.message ?? "Kafes did not connect to \(pc.host).")
            }
            guard Date() < deadline else { throw SessionError(message: "Kafes is still connecting to \(pc.host).") }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
    }
}
