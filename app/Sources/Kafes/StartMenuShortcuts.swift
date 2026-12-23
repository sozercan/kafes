import AppKit
import SwiftUI

/// Start menu preferences contain only local program choices. Launcher icons
/// and the list of programs available on this account are refreshed on open.
struct StartMenuShortcuts {
    struct Entry: Codable, Equatable {
        let program: String
        var hidden = false
        var addedManually = false
        /// What Windows calls the app. A path or an ID may not tell.
        var title: String?
        var shown: Bool {
            get { !hidden }
            set { hidden = !newValue }
        }
        var builtIn: (program: String, title: String, symbol: String, color: NSColor)? { builtIns.first { $0.program == program } }
        var name: String { builtIn?.title ?? title ?? DockAppBundle.displayName(title: "", appID: program) }
        /// Tells programs of the same name apart. An app's ID means nothing to the user.
        var path: String? {
            let isPath = InstalledApp.id(ofProgram: program) == nil && program.contains { $0 == "\\" || $0 == "/" }
            return isPath ? program : nil
        }
        var icon: NSImage? {
            guard let builtIn else { return NSImage(systemSymbolName: "app", accessibilityDescription: nil) }
            return NSImage(systemSymbolName: builtIn.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(paletteColors: [builtIn.color]))
        }
    }

    static let builtIns = [
        (program: "explorer.exe", title: "File Explorer", symbol: "folder.fill", color: NSColor.systemBlue),
        (program: "calc.exe", title: "Calculator", symbol: "plus.forwardslash.minus", color: NSColor.systemOrange),
        (program: "notepad.exe", title: "Notepad", symbol: "note.text", color: NSColor.systemTeal),
        (program: "mspaint.exe", title: "Paint", symbol: "paintpalette.fill", color: NSColor.systemPurple),
    ]

    private let bundles: [String: URL]
    let standard: [Entry]
    var entries: [Entry]

    init(saved: [String: URL], preferences: [Entry] = []) {
        bundles = saved
        let builtIns = Self.builtIns.map(\.program)
        let savedPrograms = saved.keys.map { (Entry(program: $0).name.lowercased(), $0) }.sorted(by: <).map(\.1)
        var seen = Set<String>()
        standard = (builtIns + savedPrograms).compactMap {
            seen.insert($0.lowercased()).inserted ? Entry(program: $0) : nil
        }
        guard !preferences.isEmpty else {
            entries = standard
            return
        }

        // Keep explicitly added paths, drop deleted launchers and append new
        // ones. Match whole commands, never just the executable's basename.
        let available = Dictionary(uniqueKeysWithValues: standard.map { ($0.program.lowercased(), $0.program) })
        seen.removeAll()
        entries = (preferences + standard).compactMap { entry in
            let key = entry.program.lowercased()
            guard seen.insert(key).inserted else { return nil }
            if entry.addedManually { return entry }
            guard let program = available[key] else { return nil }
            return Entry(program: program, hidden: entry.hidden, title: entry.title)
        }
    }

    /// What the Start menu has while this PC is connected.
    init(for pc: SavedPC, defaults: UserDefaults = .standard) {
        let session = ConnectionSettings(
            host: pc.host, username: pc.username, password: "", domain: pc.domain, commandAsControl: false, insecure: false
        )
        self.init(saved: ProgramLaunchers.savedPrograms(for: session, defaults: defaults),
                  preferences: Self.load(for: session, defaults: defaults))
    }

    var preferences: [Entry] { entries == standard ? [] : entries }

    var visible: [Entry] { entries.filter { !$0.hidden } }

    /// `icons` are those Windows has, by program.
    func image(for entry: Entry, icons: [String: NSImage]) -> NSImage {
        if let icon = icons[entry.program.lowercased()] { return icon }
        if entry.builtIn == nil, let bundle = bundles[entry.program] {
            let image = NSWorkspace.shared.icon(forFile: bundle.path)
            image.size = NSSize(width: 16, height: 16)
            return image
        }
        return entry.icon ?? NSImage()
    }

    func shows(_ program: String) -> Bool {
        entries.contains { $0.shown && $0.program.lowercased() == program.lowercased() }
    }

    /// `offsets` and `destination` count only the visible programs.
    mutating func move(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        var shown = visible
        shown.move(fromOffsets: offsets, toOffset: destination)
        entries = shown + entries.filter(\.hidden)
    }

    /// Built-in programs and launchers would come back by themselves, so those stay as hidden.
    /// What the user added goes for good.
    mutating func remove(_ program: String) {
        guard let index = entries.firstIndex(where: { $0.program.lowercased() == program.lowercased() }) else { return }
        if standard.contains(where: { $0.program.lowercased() == program.lowercased() }) {
            entries[index].hidden = true
        } else {
            entries.remove(at: index)
        }
    }

    /// Repeats what changed from `old` to `new`, for apps kept or removed in the Dock meanwhile.
    mutating func applyChanges(from old: Self, to new: Self) {
        for entry in old.visible where !new.shows(entry.program) { remove(entry.program) }
        let keys = { (entries: [Entry]) in Set(entries.map { $0.program.lowercased() }) }
        let (mine, before, launchers) = (keys(entries), keys(old.entries), keys(new.standard))
        for var entry in new.entries where !mine.contains(entry.program.lowercased()) {
            if before.contains(entry.program.lowercased()) {
                // It was removed here for good, but has a launcher by now that would bring it back.
                guard launchers.contains(entry.program.lowercased()) else { continue }
                entry.hidden = true
            }
            entries.append(entry)
        }
        for entry in new.visible where !old.shows(entry.program) { add(entry.program, title: entry.title) }
    }

    /// A program the user can add.
    struct Choice: Equatable {
        let program: String
        let name: String
    }

    /// The programs that match `search`: those open now, the rest of the installed ones, and
    /// those the user removed that are in neither list.
    func choices(open: [Choice], installed: [Choice], search: String = "") -> [(title: String, choices: [Choice])] {
        let search = search.trimmingCharacters(in: .whitespaces)
        let removed = entries.filter(\.hidden).map { Choice(program: $0.program, name: $0.name) }
        var seen = Set<String>()
        return [("Open Now", open), ("Installed", installed), ("Removed", removed)].compactMap { title, choices in
            let new = choices.filter {
                (search.isEmpty || $0.name.localizedStandardContains(search)) && seen.insert($0.program.lowercased()).inserted
            }
            return new.isEmpty ? nil : (title, new)
        }
    }

    /// Pasting a path copied from Explorer often includes surrounding quotes.
    @discardableResult
    mutating func add(_ input: String, title: String? = nil) -> Int? {
        var program = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if program.count >= 2, program.first == "\"", program.last == "\"" {
            program = program.dropFirst().dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !program.isEmpty, !program.contains("\0"), !program.contains(where: \.isNewline) else { return nil }
        if let index = entries.firstIndex(where: { $0.program.lowercased() == program.lowercased() }) {
            if entries[index].hidden {
                // It comes back at the end, like any other addition.
                var entry = entries.remove(at: index)
                entry.hidden = false
                entry.title = title ?? entry.title
                entries.append(entry)
                return entries.count - 1
            }
            return index
        }
        entries.append(Entry(program: program, addedManually: true, title: title))
        return entries.count - 1
    }

    /// Names what Kafes keeps for one account on one PC.
    static func key(_ name: String = "startMenu", for session: ConnectionSettings) -> String {
        // Separate encoded fields so punctuation in a user name or host:port
        // cannot create a key belonging to another account.
        let account = [session.host, session.domain, session.username]
            .map { Data($0.lowercased().utf8).base64EncodedString() }
        return name + "." + account.joined(separator: ".")
    }

    static func load(for session: ConnectionSettings, defaults: UserDefaults = .standard) -> [Entry] {
        guard !session.insecure, let data = defaults.data(forKey: key(for: session)) else { return [] }
        return (try? PropertyListDecoder().decode([Entry].self, from: data)) ?? []
    }

    func save(for session: ConnectionSettings, defaults: UserDefaults = .standard) {
        guard !session.insecure else { return }
        let key = Self.key(for: session)
        if preferences.isEmpty {
            defaults.removeObject(forKey: key)
        } else if let data = try? PropertyListEncoder().encode(preferences) {
            defaults.set(data, forKey: key)
        }
    }
}
