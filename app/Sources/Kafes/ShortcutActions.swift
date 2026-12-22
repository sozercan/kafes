import AppIntents
import AppKit

/// The PCs and programs Kafes offers in Shortcuts, Spotlight and Siri. Both come from what
/// the user connected to and chose here before. A shortcut can name nothing else.
struct ShortcutPC: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Windows PC"
    static let defaultQuery = PCQuery()

    let pc: SavedPC

    var id: String { pc.account.lowercased() }

    var displayRepresentation: DisplayRepresentation {
        let user = pc.domain.isEmpty ? pc.username : "\(pc.domain)\\\(pc.username)"
        return DisplayRepresentation(title: "\(pc.host)", subtitle: "\(user)", image: .init(systemName: "desktopcomputer"))
    }

    static func all(in defaults: UserDefaults = .standard) -> [ShortcutPC] {
        SavedPC.all(in: defaults).map(ShortcutPC.init)
    }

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

/// A program in the Start menu of one PC.
struct ShortcutApp: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Windows App"
    static let defaultQuery = AppQuery()

    let pc: SavedPC
    let entry: StartMenuShortcuts.Entry

    /// Neither part contains a line break.
    var id: String { "\(pc.account.lowercased())\n\(entry.program.lowercased())" }

    /// Programs in different folders can have the same name.
    var detail: String { entry.builtIn == nil ? "\(pc.account) · \(entry.program)" : pc.account }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(entry.name)", subtitle: "\(detail)", image: .init(systemName: entry.builtIn?.symbol ?? "app")
        )
    }

    static func all(in defaults: UserDefaults = .standard) -> [ShortcutApp] {
        SavedPC.all(in: defaults).flatMap { pc in
            StartMenuShortcuts(for: pc, defaults: defaults).entries.map { ShortcutApp(pc: pc, entry: $0) }
        }
    }

    struct AppQuery: EntityStringQuery {
        // A shortcut keeps working when its program is hidden from the Start menu.
        func entities(for identifiers: [String]) async throws -> [ShortcutApp] {
            ShortcutApp.all().filter { identifiers.contains($0.id) }
        }

        func entities(matching string: String) async throws -> [ShortcutApp] {
            ShortcutApp.all().filter { $0.entry.shown && $0.entry.name.localizedStandardContains(string) }
        }

        func suggestedEntities() async throws -> [ShortcutApp] { ShortcutApp.all().filter(\.entry.shown) }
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
        try await AppDelegate.launched().connect(to: pc.pc, launching: nil)
        return .result()
    }
}

struct OpenWindowsApp: AppIntent {
    static let title: LocalizedStringResource = "Open Windows App"
    static let description = IntentDescription("Opens an app from the Kafes Start menu, and connects to its PC first if needed.")
    static let openAppWhenRun = true

    @Parameter(title: "App") var app: ShortcutApp

    static var parameterSummary: some ParameterSummary { Summary("Open \(\.$app)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await AppDelegate.launched().connect(to: app.pc, launching: app.entry.program)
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

extension ConnectionSettings {
    /// Whether a shortcut can use this connection. It never ends one to make another.
    func checkShortcut(to pc: SavedPC, opensApp: Bool) throws {
        guard !insecure, SavedPC(host: host, username: username, domain: domain) == pc else {
            throw SessionError(message: "Kafes is connected to \(host) as \(username). Disconnect from it first.")
        }
        if opensApp, fullDesktop {
            throw SessionError(message: "Kafes shows the desktop of \(host). Switch to Windows Apps first.")
        }
    }
}

/// What a shortcut shows when it cannot go on.
extension SessionError: CustomLocalizedStringResourceConvertible {
    var localizedStringResource: LocalizedStringResource { "\(message)" }
}
