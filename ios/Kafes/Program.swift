import Foundation

/// A program that the launcher offers.
struct Program: Identifiable {
    /// A program name, a path, or a packaged app in the Windows folder of all apps.
    let id: String
    let title: String
    let symbol: String

    static let builtIn = [
        Program(id: "explorer.exe", title: "File Explorer", symbol: "folder.fill"),
        Program(id: #"shell:AppsFolder\MSTeams_8wekyb3d8bbwe!MSTeams"#, title: "Teams", symbol: "person.2.fill"),
        Program(id: "calc.exe", title: "Calculator", symbol: "plus.forwardslash.minus"),
        Program(id: "notepad.exe", title: "Notepad", symbol: "note.text"),
        Program(id: "mspaint.exe", title: "Paint", symbol: "paintpalette.fill"),
    ]

    /// The one with this ID, or what can be told about a program that the user entered.
    static func named(_ id: String) -> Program {
        let (name, isAppID) = target(of: id)
        if let known = builtIn.first(where: { target(of: $0.id).name.caseInsensitiveCompare(name) == .orderedSame }) { return known }
        // The ID of a packaged app is Publisher.Name_hash!Entry, and that of Word Microsoft.Office.WINWORD.EXE.15.
        let known = ["WINWORD": "Word", "EXCEL": "Excel", "POWERPNT": "PowerPoint", "OUTLOOK": "Outlook", "MSEdge": "Edge"]
        var title = isAppID
            ? name.split(separator: "_").first?.split(separator: ".").last { Int($0) == nil && $0.uppercased() != "EXE" }.map(String.init) ?? name
            : name.split(whereSeparator: { "\\/".contains($0) }).last.map(String.init) ?? name
        title = known[title] ?? title
        return Program(id: id, title: title.lowercased().hasSuffix(".exe") ? String(title.dropLast(4)) : title,
                       symbol: "macwindow")
    }

    /// What Windows starts, and whether that is an app user model ID instead of a file.
    static func target(of id: String) -> (name: String, isAppID: Bool) {
        let folder = #"shell:AppsFolder\"#
        if id.count > folder.count, id.lowercased().hasPrefix(folder.lowercased()) { return (String(id.dropFirst(folder.count)), true) }
        return (id, id.contains("_") && id.contains("!") && !id.contains(where: { "\\/ ".contains($0) }))
    }

    /// The same however the user or the PC wrote it.
    var key: String { Self.key(of: id) }
    static func key(of id: String) -> String { target(of: id).name.lowercased() }

    /// How RemoteApp starts it. Only packaged apps start by their ID. With another one, such as
    /// that of Word, Windows gives up after ten seconds. File Explorer can start those.
    static func launch(of id: String) -> (program: String, arguments: String, isAppID: Bool) {
        let (name, isAppID) = target(of: id)
        guard isAppID, !InstalledApp.isPackaged(name) else { return (name, "", isAppID) }
        // Its command line needs quotes around commas and spaces. No ID can end them early.
        return ("explorer.exe", "\"" + id.replacingOccurrences(of: "\"", with: "") + "\"", false)
    }

    /// Whether a window of the app with this ID can come from starting `program`. Windows has an
    /// ID or a path for each, and other IDs for some of its own programs.
    static func isSame(_ program: String, as appID: String) -> Bool {
        func name(_ path: String) -> String {
            let file = path.split(whereSeparator: { "\\/".contains($0) }).last.map(String.init) ?? path
            return file.hasSuffix(".exe") ? String(file.dropLast(4)) : file
        }
        let (program, id) = (target(of: program).name.lowercased(), appID.lowercased())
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
