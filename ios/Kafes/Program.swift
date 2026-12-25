import SwiftUI

/// A program that the launcher offers.
struct Program: Identifiable {
    /// A program name, a path, or a packaged app in the Windows folder of all apps.
    let id: String
    let title: String
    let symbol: String
    let color: Color

    static let builtIn = [
        Program(id: "explorer.exe", title: "File Explorer", symbol: "folder.fill", color: .blue),
        Program(id: #"shell:AppsFolder\MSTeams_8wekyb3d8bbwe!MSTeams"#, title: "Teams", symbol: "person.2.fill", color: .indigo),
        Program(id: "calc.exe", title: "Calculator", symbol: "plus.forwardslash.minus", color: .orange),
        Program(id: "notepad.exe", title: "Notepad", symbol: "note.text", color: .teal),
        Program(id: "mspaint.exe", title: "Paint", symbol: "paintpalette.fill", color: .purple),
    ]

    /// The one with this ID, or what can be told about a program that the user entered.
    static func named(_ id: String) -> Program {
        let (name, isAppID) = target(of: id)
        if let known = builtIn.first(where: { target(of: $0.id).name.caseInsensitiveCompare(name) == .orderedSame }) { return known }
        // The ID of a packaged app is Publisher.Name_hash!Entry.
        let title = isAppID
            ? name.split(separator: "_").first?.split(separator: ".").last.map(String.init) ?? name
            : name.split(whereSeparator: { "\\/".contains($0) }).last.map(String.init) ?? name
        return Program(id: id, title: title.lowercased().hasSuffix(".exe") ? String(title.dropLast(4)) : title,
                       symbol: "app.fill", color: .gray)
    }

    /// What Windows starts, and whether that is an app user model ID instead of a file.
    static func target(of id: String) -> (name: String, isAppID: Bool) {
        let folder = #"shell:AppsFolder\"#
        if id.count > folder.count, id.lowercased().hasPrefix(folder.lowercased()) { return (String(id.dropFirst(folder.count)), true) }
        return (id, id.contains("_") && id.contains("!") && !id.contains(where: { "\\/ ".contains($0) }))
    }

    /// Without those that are offered anyway, and each once however it was entered.
    static func recent(_ stored: String) -> [Program] {
        var seen = Set(builtIn.map { $0.id.lowercased() })
        return stored.split(separator: "\n").map { named(String($0)) }.filter { seen.insert($0.id.lowercased()).inserted }
    }

    static func recents(_ stored: String, adding id: String) -> String {
        recent(id + "\n" + stored).prefix(8).map(\.id).joined(separator: "\n")
    }
}
