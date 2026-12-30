import AppIntents
import Foundation

/// The PCs and programs Kafes offers in Shortcuts, Spotlight and Siri. Both come from what
/// the user connected to and chose here before. A shortcut can name nothing else.
struct ShortcutPC: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Windows PC"
    static let defaultQuery = PCQuery()

    let pc: SavedPC

    var id: String { pc.accountKey }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(pc.host)", subtitle: "\(pc.loginName)", image: .init(systemName: "desktopcomputer"))
    }

    static func all(in defaults: UserDefaults = .standard) -> [ShortcutPC] {
        SavedPC.all(in: defaults).map(ShortcutPC.init)
    }

    @MainActor static func connect(to pc: SavedPC, launching program: String? = nil) async throws {
        #if os(macOS)
        try await AppDelegate.launched().connect(to: pc, launching: program)
        #else
        try await Connection.shared.run(on: pc, program: program)
        #endif
    }

    struct PCQuery: EntityStringQuery {
        func entities(for identifiers: [String]) async -> [ShortcutPC] {
            ShortcutPC.all().filter { identifiers.contains($0.id) }
        }

        func entities(matching string: String) async -> [ShortcutPC] {
            let query = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return ShortcutPC.all().filter { query.isEmpty || $0.pc.account.localizedStandardContains(query) }
        }

        func suggestedEntities() async -> [ShortcutPC] { ShortcutPC.all() }
    }
}

extension ShortcutApp {
    func matches(_ query: String, title: String) -> Bool {
        query.isEmpty || title.localizedStandardContains(query) || pc.account.localizedStandardContains(query)
            || command.localizedStandardContains(query)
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
        try await ShortcutPC.connect(to: pc.pc)
        return .result()
    }
}

struct OpenWindowsApp: AppIntent {
    static let title: LocalizedStringResource = "Open Windows App"
    #if os(macOS)
    static let description = IntentDescription("Opens an app from the Kafes Start menu, and connects to its PC first if needed.")
    #else
    static let description = IntentDescription("Opens an app on a Windows PC, and connects to it first if needed.")
    #endif
    static let openAppWhenRun = true

    @Parameter(title: "App") var app: ShortcutApp

    static var parameterSummary: some ParameterSummary { Summary("Open \(\.$app)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await ShortcutPC.connect(to: app.pc, launching: app.command)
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
        guard persistentPC == pc else {
            throw SessionError(message: "Kafes is connected to \(host) as \(username). Disconnect from it first.")
        }
        if opensApp, mode == .desktop {
            throw SessionError(message: "Kafes shows the desktop of \(host). Switch to Windows Apps first.")
        }
    }
}

/// What a shortcut shows when it cannot go on.
extension SessionError: CustomLocalizedStringResourceConvertible {
    var localizedStringResource: LocalizedStringResource { "\(message)" }
}
