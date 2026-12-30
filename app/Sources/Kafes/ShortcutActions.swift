import AppIntents
import Foundation

/// A program in the Start menu of one PC.
struct ShortcutApp: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Windows App"
    static let defaultQuery = AppQuery()

    let pc: SavedPC
    let entry: StartMenuShortcuts.Entry

    var command: String { entry.program }

    /// Neither part contains a line break.
    var id: String { "\(pc.accountKey)\n\(command.lowercased())" }

    /// Programs in different folders can have the same name.
    var detail: String { entry.path.map { "\(pc.account) · \($0)" } ?? pc.account }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(entry.name)", subtitle: "\(detail)", image: .init(systemName: entry.builtIn?.symbol ?? "app")
        )
    }

    static func all(in defaults: UserDefaults = .standard) -> [ShortcutApp] {
        apps(for: SavedPC.all(in: defaults), defaults: defaults)
    }

    static func resolve(_ identifiers: [String], in defaults: UserDefaults = .standard) -> [ShortcutApp] {
        let ids = Set(identifiers)
        let accounts = Set(ids.map { String($0.prefix { $0 != "\n" }) })
        // Different saved PCs can share an account key but have separate menus.
        let pcs = SavedPC.all(in: defaults).filter { accounts.contains($0.accountKey) }
        return apps(for: pcs, defaults: defaults).filter { ids.contains($0.id) }
    }

    private static func apps(for pcs: [SavedPC], defaults: UserDefaults) -> [ShortcutApp] {
        ProgramLaunchers.savedPrograms(for: pcs, defaults: defaults).flatMap { pc, programs in
            let shortcuts = StartMenuShortcuts(for: pc, defaults: defaults, saved: programs)
            return shortcuts.entries.map { ShortcutApp(pc: pc, entry: $0) }
        }
    }

    struct AppQuery: EntityStringQuery {
        // A shortcut keeps working when its program is hidden from the Start menu.
        func entities(for identifiers: [String]) async -> [ShortcutApp] {
            ShortcutApp.resolve(identifiers)
        }

        func entities(matching string: String) async -> [ShortcutApp] {
            let query = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return ShortcutApp.all().filter { $0.entry.shown && $0.matches(query, title: $0.entry.name) }
        }

        func suggestedEntities() async -> [ShortcutApp] { ShortcutApp.all().filter(\.entry.shown) }
    }
}
