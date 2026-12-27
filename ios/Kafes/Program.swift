import UIKit

/// A program that the launcher offers.
struct Program: Identifiable {
    /// A program name, a path, or a packaged app in the Windows folder of all apps.
    let id: String
    let title: String
    let symbol: String
    var icon: Data?
    var image: UIImage? { icon.flatMap(UIImage.init(data:)) }

    func withIcon(from apps: [InstalledApp]) -> Program {
        let icon = apps.first { Self.isSame(id, as: $0.id) }?.icon
        return Program(id: id, title: title, symbol: symbol, icon: icon)
    }

    /// Keep built-in names. A recent app with an ID may belong to another PC.
    func listed(in apps: [InstalledApp]) -> Program? {
        if Self.builtIn.contains(where: { $0.id == id }) { return self }
        guard let app = apps.first(where: { Self.key(of: $0.program) == key }) else {
            return apps.isEmpty || InstalledApp.id(ofProgram: id) == nil ? self : nil
        }
        return Program(id: id, title: app.name, symbol: symbol)
    }

    static let builtIn = [
        Program(id: "explorer.exe", title: "File Explorer", symbol: "folder.fill"),
        Program(id: #"shell:AppsFolder\MSTeams_8wekyb3d8bbwe!MSTeams"#, title: "Teams", symbol: "person.2.fill"),
        Program(id: "calc.exe", title: "Calculator", symbol: "plus.forwardslash.minus"),
        Program(id: "notepad.exe", title: "Notepad", symbol: "note.text"),
        Program(id: "mspaint.exe", title: "Paint", symbol: "paintpalette.fill"),
    ]

    /// The one with this ID, or what can be told about a program that the user entered.
    static func named(_ id: String) -> Program {
        let appID = InstalledApp.id(ofProgram: id)
        let name = appID ?? id
        if let known = builtIn.first(where: { (InstalledApp.id(ofProgram: $0.id) ?? $0.id).caseInsensitiveCompare(name) == .orderedSame }) { return known }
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
    static func key(of id: String) -> String { (InstalledApp.id(ofProgram: id) ?? id).lowercased() }

    /// Whether a window of the app with this ID can come from starting `program`. Windows has an
    /// ID or a path for each, and other IDs for some of its own programs.
    static func isSame(_ program: String, as appID: String) -> Bool {
        func name(_ path: String) -> String {
            let file = path.split(whereSeparator: { "\\/".contains($0) }).last.map(String.init) ?? path
            return file.hasSuffix(".exe") ? String(file.dropLast(4)) : file
        }
        let (program, id) = (key(of: program), appID.lowercased())
        if program == id { return true }
        // Two programs in different folders can have the same name.
        func isFull(_ path: String) -> Bool { path.hasPrefix(#"\\"#) || path.dropFirst().hasPrefix(#":\"#) }
        let builtIn = InstalledApp.builtInPrograms[id]
        if isFull(program), isFull(id) || builtIn != nil { return false }
        return name(program) == name(builtIn ?? id)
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
