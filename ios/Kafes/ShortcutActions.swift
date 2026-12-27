import AppIntents
import SwiftUI

/// A PC that the user connected to before. A shortcut can name no other.
struct ShortcutPC: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Windows PC"
    static let defaultQuery = PCQuery()

    let pc: SavedPC

    var id: String { pc.account.lowercased() }

    var displayRepresentation: DisplayRepresentation {
        let user = pc.domain.isEmpty ? pc.username : "\(pc.domain)\\\(pc.username)"
        return DisplayRepresentation(title: "\(pc.host)", subtitle: "\(user)", image: .init(systemName: "desktopcomputer"))
    }

    static func all() -> [ShortcutPC] { SavedPC.all(in: .standard).map(ShortcutPC.init) }

    struct PCQuery: EntityStringQuery {
        func entities(for identifiers: [String]) async throws -> [ShortcutPC] {
            ShortcutPC.all().filter { identifiers.contains($0.id) }
        }

        func entities(matching string: String) async throws -> [ShortcutPC] {
            ShortcutPC.all().filter { $0.pc.account.localizedStandardContains(string) }
        }

        func suggestedEntities() async throws -> [ShortcutPC] { ShortcutPC.all() }
    }
}

/// A program that Kafes offers on one of these PCs.
struct ShortcutApp: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Windows App"
    static let defaultQuery = AppQuery()

    let pc: SavedPC
    let program: Program
    /// A PNG from the PC.
    var icon: Data?

    /// Neither part contains a line break.
    var id: String { "\(pc.account.lowercased())\n\(program.id.lowercased())" }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(program.title)", subtitle: "\(pc.account)",
                              image: icon.map { DisplayRepresentation.Image(data: $0) } ?? .init(systemName: program.symbol))
    }

    /// The programs that every PC has or that were opened here, and what the PC listed.
    static func all(in defaults: UserDefaults = .standard) -> [ShortcutApp] {
        let recent = Program.recent(defaults.string(forKey: "recentPrograms") ?? "")
        return SavedPC.all(in: defaults).flatMap { pc in
            let account = ConnectionSettings(host: pc.host, username: pc.username, password: "", domain: pc.domain)
            let listed = InstalledApps(for: account, defaults: defaults).apps
            let installed = listed.map {
                ShortcutApp(pc: pc, program: Program(id: $0.program, title: $0.name, symbol: "macwindow"), icon: $0.icon)
            }
            // The PC can have another ID for one of these.
            let known = { (program: Program) in
                ShortcutApp(pc: pc, program: program, icon: listed.first { Program.isSame(program.id, as: $0.id) }?.icon)
            }
            var seen = Set<String>()
            // The PC has better names than those made from what the user typed.
            return (Program.builtIn.map(known) + installed + recent.map(known)).filter { seen.insert($0.program.key).inserted }
        }
    }

    struct AppQuery: EntityStringQuery {
        // A shortcut keeps working when its program is no longer a recent one.
        func entities(for identifiers: [String]) async throws -> [ShortcutApp] {
            let all = ShortcutApp.all()
            return identifiers.compactMap { identifier in
                if let app = all.first(where: { $0.id == identifier }) { return app }
                let parts = identifier.split(separator: "\n", maxSplits: 1).map(String.init)
                guard parts.count == 2, let pc = ShortcutPC.all().first(where: { $0.id == parts[0] })?.pc else { return nil }
                return ShortcutApp(pc: pc, program: .named(parts[1]))
            }
        }

        func entities(matching string: String) async throws -> [ShortcutApp] {
            ShortcutApp.all().filter { $0.program.title.localizedStandardContains(string) }
        }

        func suggestedEntities() async throws -> [ShortcutApp] { ShortcutApp.all() }
    }
}

struct ConnectToPC: AppIntent {
    static let title: LocalizedStringResource = "Connect to PC"
    static let description = IntentDescription("Connects Kafes to a Windows PC you connected to before.")
    static let openAppWhenRun = true

    @Parameter(title: "PC") var pc: ShortcutPC

    static var parameterSummary: some ParameterSummary { Summary("Connect to \(\.$pc)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await Connection.shared.run(on: pc.pc, program: nil)
        return .result()
    }
}

struct OpenWindowsApp: AppIntent {
    static let title: LocalizedStringResource = "Open Windows App"
    static let description = IntentDescription("Opens an app on a Windows PC, and connects to it first if needed.")
    static let openAppWhenRun = true

    @Parameter(title: "App") var app: ShortcutApp

    static var parameterSummary: some ParameterSummary { Summary("Open \(\.$app)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await Connection.shared.run(on: app.pc, program: app.program.id)
        return .result()
    }
}

/// Offers both actions without the user having to make a shortcut.
struct KafesShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenWindowsApp(),
            phrases: ["Open \(\.$app) in \(.applicationName)", "Open a Windows app in \(.applicationName)"],
            shortTitle: "Open Windows App", systemImageName: "macwindow"
        )
        AppShortcut(
            intent: ConnectToPC(),
            phrases: ["Connect to \(\.$pc) with \(.applicationName)", "Connect to a PC with \(.applicationName)"],
            shortTitle: "Connect to PC", systemImageName: "desktopcomputer"
        )
    }
}

/// What a shortcut shows when it cannot go on.
extension SessionError: CustomLocalizedStringResourceConvertible {
    var localizedStringResource: LocalizedStringResource { "\(message)" }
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
        settings.mode = program == nil ? defaults.string(forKey: "mode").flatMap(Mode.init) ?? .apps : .apps
        settings.choices = .saved(host: pc.host, tailcat: tailcat, defaults: defaults)
        // The shortcut opens its own one, also if something else is open.
        settings.startProgram = program == nil ? defaults.string(forKey: "startProgram") ?? "" : ""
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
            guard !settings.insecure, settings.pc == pc else {
                throw SessionError(message: "Kafes is connected to \(settings.host) as \(settings.username). Disconnect from it first.")
            }
            try checkMode(for: program)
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
        try checkMode(for: program)
        // The user can have closed it meanwhile.
        guard let target = appWindows.contains(where: { $0 === window }) ? window : focused ?? appWindows.first else {
            throw SessionError(message: "Kafes has no window for \(Program.named(program).title).")
        }
        // The user can have gone to the list of apps meanwhile.
        guard isNew && window.opening != nil ? openExpected(program, in: target) : open(program, in: target) else {
            throw SessionError(message: "Kafes could not ask \(pc.host) for \(self.program(program).title). Try again.")
        }
    }

    /// The user can also change to the desktop while a shortcut waits.
    private func checkMode(for program: String?) throws {
        guard program == nil || !isDesktop else {
            throw SessionError(message: "Kafes shows the desktop of \(settings?.host ?? "the PC"). Switch to Windows apps first.")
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
