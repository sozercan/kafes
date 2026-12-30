import UIKit

/// A program that the launcher offers.
struct Program: Identifiable {
    /// A program name, a path, or a packaged app in the Windows folder of all apps.
    let id: String
    let title: String
    let symbol: String
    var icon: Data?
    var image: UIImage? { icon.flatMap(UIImage.init(data:)) }

    /// Keep built-in names. A recent app with an ID may belong to another PC.
    func listed(in apps: [InstalledApp]) -> Program? {
        if Self.builtIn.contains(where: { $0.id == id }) { return self }
        let key = self.key
        return listed(as: apps.first { Self.key(of: $0.program) == key }?.name, isEmpty: apps.isEmpty)
    }

    private func listed(as title: String?, isEmpty: Bool) -> Program? {
        guard let title else {
            return isEmpty || InstalledApp.id(ofProgram: id) == nil ? self : nil
        }
        return Program(id: id, title: title, symbol: symbol)
    }

    static let builtIn = [
        Program(id: "explorer.exe", title: "File Explorer", symbol: "folder.fill"),
        Program(id: #"shell:AppsFolder\MSTeams_8wekyb3d8bbwe!MSTeams"#, title: "Teams", symbol: "person.2.fill"),
        Program(id: "calc.exe", title: "Calculator", symbol: "plus.forwardslash.minus"),
        Program(id: "notepad.exe", title: "Notepad", symbol: "note.text"),
        Program(id: "mspaint.exe", title: "Paint", symbol: "paintpalette.fill"),
    ]

    /// Names need an exact program key, but the first matching executable supplies the icon,
    /// even if it has no icon or a closer match comes later.
    static func favorites(in apps: [InstalledApp], recents: String) -> [Program] {
        let recent = recent(recents)
        let keys = recent.isEmpty ? [] : apps.map { key(of: $0.program) }
        let listed = recent.compactMap { program in
            let title = keys.firstIndex(of: program.key).map { apps[$0].name }
            return program.listed(as: title, isEmpty: apps.isEmpty)
        }
        return (builtIn + listed).map(addingIcons(from: apps))
    }

    /// Normalize the installed IDs once per PC, preserving the first match even if it has no icon.
    static func addingIcons(from apps: [InstalledApp]) -> (Program) -> Program {
        let matches = apps.map { Match(appID: $0.id) }
        return { program in
            let match = Match(program.key)
            var entry = program
            entry.icon = matches.firstIndex(where: match.matches).flatMap { apps[$0].icon }
            return entry
        }
    }

    private static let builtInNames = builtIn.map { (name: InstalledApp.id(ofProgram: $0.id) ?? $0.id, program: $0) }

    private static func builtIn(named name: String) -> Program? {
        builtInNames.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.program
    }

    static func installed(_ app: InstalledApp) -> Program {
        let id = app.program
        let symbol = builtIn(named: InstalledApp.id(ofProgram: id) ?? id)?.symbol ?? "macwindow"
        return Program(id: id, title: app.name, symbol: symbol, icon: app.icon)
    }

    static func search(_ text: String, favorites: [Program], installed: [InstalledApp]) -> [Program] {
        var seen = Set<String>()
        var found = favorites.filter { $0.title.localizedStandardContains(text) && seen.insert($0.key).inserted }
        for app in installed where app.name.localizedStandardContains(text) {
            let entry = Self.installed(app)
            if seen.insert(entry.key).inserted { found.append(entry) }
        }
        return found
    }

    /// The one with this ID, or what can be told about a program that the user entered.
    static func named(_ id: String) -> Program {
        let appID = InstalledApp.id(ofProgram: id)
        let name = appID ?? id
        if let known = builtIn(named: name) { return known }
        // The ID of a packaged app is Publisher.Name_hash!Entry, and that of Word Microsoft.Office.WINWORD.EXE.15.
        let known = ["WINWORD": "Word", "EXCEL": "Excel", "POWERPNT": "PowerPoint", "OUTLOOK": "Outlook", "MSEdge": "Edge"]
        var title = appID != nil
            ? name.split(separator: "_").first?.split(separator: ".").last { Int($0) == nil && $0.uppercased() != "EXE" }.map(String.init) ?? name
            : name.split(whereSeparator: { "\\/".contains($0) }).last.map(String.init) ?? name
        title = known[title] ?? title
        return Program(id: id, title: title.lowercased().hasSuffix(".exe") ? String(title.dropLast(4)) : title,
                       symbol: "macwindow")
    }

    /// The same however the user or the PC wrote it.
    var key: String { Self.key(of: id) }

    static func searchAll(favorites: [Program], installed: [InstalledApp]) -> [Program] {
        var seen = Set<String>()
        return (favorites + installed.map(Self.installed)).filter { seen.insert($0.key).inserted }
    }
    static func key(of id: String) -> String { (InstalledApp.id(ofProgram: id) ?? id).lowercased() }

    /// Whether a window of the app with this ID can come from starting `program`. Windows has an
    /// ID or a path for each, and other IDs for some of its own programs.
    static func isSame(_ program: String, as appID: String) -> Bool {
        Match(key(of: program)).matches(Match(appID: appID))
    }

    /// Compare a program with a Start menu entry by ID or executable name.
    private struct Match {
        let id: String
        let isPathOrAlias: Bool
        let name: String

        init(appID: String) {
            let id = appID.lowercased()
            self.init(id, alias: InstalledApp.builtInPrograms[id])
        }

        init(_ id: String, alias: String? = nil) {
            self.id = id
            let programKey = alias ?? id
            isPathOrAlias = alias != nil || id.hasPrefix(#"\\"#) || id.dropFirst().hasPrefix(#":\"#)
            let file = programKey.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init) ?? programKey
            name = file.hasSuffix(".exe") ? String(file.dropLast(4)) : file
        }

        func matches(_ app: Match) -> Bool {
            // Two programs in different folders can have the same name.
            id == app.id || (!(isPathOrAlias && app.isPathOrAlias) && name == app.name)
        }
    }

    /// Without those that are offered anyway, and each once however it was entered.
    static func recent(_ stored: String) -> [Program] {
        var seen = Set(builtIn.map(\.key))
        return stored.split(separator: "\n").map { named(String($0)) }.filter { seen.insert($0.key).inserted }
    }

    static func recents(_ stored: String, adding id: String) -> String {
        recent(id + "\n" + stored).prefix(8).map(\.id).joined(separator: "\n")
    }
}
