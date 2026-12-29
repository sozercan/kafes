import XCTest
@testable import Kafes

final class ProgramTests: XCTestCase {
    func testFavoritesUseExactTitlesAndTheFirstMatchingIcon() {
        let apps = [
            InstalledApp(name: "Other editor", id: #"D:\Tools\Editor.exe"#, icon: Data([1])),
            InstalledApp(name: "Office editor", id: #"C:\Tools\Editor.exe"#, icon: Data([2])),
            InstalledApp(name: "Editor by ID", id: "Editor.exe", icon: Data([3])),
            InstalledApp(name: "Notes", id: #"D:\Tools\Notepad.exe"#),
            InstalledApp(name: "Windows Notepad", id: "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App", icon: Data([4])),
        ]
        let favorites = Program.favorites(in: apps, recents: "EDITOR.EXE\nc:\\tools\\editor.EXE\nC:\\Tools\\Notepad.exe")
        XCTAssertEqual(favorites.suffix(3).map(\.title), ["Editor by ID", "Office editor", "Notepad"])
        XCTAssertEqual(favorites.suffix(3).map(\.icon), [Data([1]), Data([2]), nil])
        XCTAssertNil(favorites.first { $0.id == "notepad.exe" }?.icon)
        XCTAssertEqual(Program.favorites(in: Array(apps.reversed()), recents: "").first { $0.id == "notepad.exe" }?.icon, Data([4]))
    }

    func testFavoritesFollowTheCurrentAccountAndKeepUnlistedCommands() {
        let app = InstalledApp(name: "Work notes", id: "Contoso.Notes_1abc!Main", icon: Data([1]))
        let recents = app.id.lowercased() + "\n" + app.program + "\neditor.exe"
        func recent(_ apps: [InstalledApp]) -> [Program] {
            Array(Program.favorites(in: apps, recents: recents).dropFirst(Program.builtIn.count))
        }
        XCTAssertEqual(recent([app]).map(\.title), ["Work notes", "editor"])
        XCTAssertEqual(recent([app]).first?.id, app.id.lowercased())
        XCTAssertEqual(recent([InstalledApp(name: "Other", id: "Other")]).map(\.title), ["editor"])
        XCTAssertEqual(recent([]).map(\.title), ["notes", "editor"])
        XCTAssertNil(recent([]).first?.icon)
    }

    func testSearchKeepsTheFirstMatchingTitleAndBuiltInSymbols() {
        let apps = [
            InstalledApp(name: "Notes", id: "Contoso.Notes_1abc!Main"),
            InstalledApp(name: "Microsoft Teams", id: "MSTEAMS_8wekyb3d8bbwe!MSTeams"),
            InstalledApp(name: "Microsoft Calculator", id: "Microsoft.WindowsCalculator_8wekyb3d8bbwe!App"),
        ]
        let favorites = Program.favorites(in: apps, recents: apps[0].id)
        let notes = Program.search("NOTE", favorites: favorites, installed: apps)
        XCTAssertEqual(notes.map(\.id), ["notepad.exe", apps[0].id])
        XCTAssertEqual(notes.map(\.symbol), ["note.text", "macwindow"])
        let microsoft = Program.search("Microsoft", favorites: favorites, installed: apps)
        XCTAssertEqual(microsoft.map(\.title), ["Microsoft Teams", "Microsoft Calculator"])
        XCTAssertEqual(microsoft.map(\.symbol), ["person.2.fill", "plus.forwardslash.minus"])
        XCTAssertEqual(Program.search("Teams", favorites: favorites, installed: apps).map(\.title), ["Teams"])
    }

    func testRecentAppsUseTheCurrentPCsNamesAndIcons() throws {
        let app = InstalledApp(name: "Work notes", id: "Contoso.Notes_1abc!Main", icon: Data([1, 2]))
        let program = Program.named(app.id)
        let listed = try XCTUnwrap(program.listed(in: [app]))
        XCTAssertEqual(listed.id, program.id)
        XCTAssertEqual(listed.title, app.name)
        let withIcon = Program.addingIcons(from: [app])
        XCTAssertEqual(withIcon(listed).icon, app.icon)
        XCTAssertNil(Program.named("Other.App_1abc!Main").listed(in: [app]))
        XCTAssertEqual(program.listed(in: [])?.id, program.id)
        XCTAssertEqual(Program.named("editor.exe").listed(in: [app])?.title, "editor")
    }

    func testPackagedAppsStartByTheirID() {
        let programs: [(String, String, Bool)] = [
            (#"shell:AppsFolder\MSTeams_8wekyb3d8bbwe!MSTeams"#, "MSTeams_8wekyb3d8bbwe!MSTeams", true),
            (#"SHELL:appsfolder\Microsoft.Windows.Explorer"#, "Microsoft.Windows.Explorer", true),
            ("MSTeams_8wekyb3d8bbwe!MSTeams", "MSTeams_8wekyb3d8bbwe!MSTeams", true),
            ("Contoso.Notes_1abc!Main", "Contoso.Notes_1abc!Main", true),
            ("notepad.exe", "notepad.exe", false),
            (#"C:\My Apps\go_now!.exe"#, #"C:\My Apps\go_now!.exe"#, false),
        ]
        for (id, name, isAppID) in programs {
            XCTAssertEqual(InstalledApp.id(ofProgram: id), isAppID ? name : nil, id)
            XCTAssertEqual(Program.key(of: id), name.lowercased())
        }
    }

    func testOtherListedAppsStartWithFileExplorer() {
        XCTAssertEqual(WindowsLaunch(#"shell:AppsFolder\Microsoft.Office.WINWORD.EXE.15"#),
                       .executable("explorer.exe", arguments: #""shell:AppsFolder\Microsoft.Office.WINWORD.EXE.15""#))
        XCTAssertEqual(WindowsLaunch(#"shell:AppsFolder\MSTeams_8wekyb3d8bbwe!MSTeams"#), .appID("MSTeams_8wekyb3d8bbwe!MSTeams"))
        XCTAssertEqual(WindowsLaunch("MSTeams_8wekyb3d8bbwe!MSTeams"), .appID("MSTeams_8wekyb3d8bbwe!MSTeams"))
        XCTAssertEqual(WindowsLaunch("mspaint.exe"), .executable("mspaint.exe"))
    }

    func testWindowsAreToldByTheirApp() {
        XCTAssertTrue(Program.isSame("notepad.exe", as: "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"))
        XCTAssertTrue(Program.isSame("notepad", as: #"C:\Windows\System32\Notepad.exe"#))
        XCTAssertTrue(Program.isSame(#"shell:AppsFolder\MSTeams_8wekyb3d8bbwe!MSTeams"#, as: "msteams_8wekyb3d8bbwe!MSTeams"))
        XCTAssertFalse(Program.isSame("notepad.exe", as: "Microsoft.Windows.Explorer"))
        XCTAssertTrue(Program.isSame(#"C:\Tools\Editor.exe"#, as: #"c:\tools\editor.exe"#))
        XCTAssertFalse(Program.isSame(#"C:\Tools\Editor.exe"#, as: #"D:\Tools\Editor.exe"#))
        XCTAssertFalse(Program.isSame("explorer.exe", as: "Microsoft.Office.WINWORD.EXE.15"))
        XCTAssertFalse(Program.isSame(#"C:\Tools\Notepad.exe"#, as: "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"))
    }

    func testNames() {
        XCTAssertEqual(Program.named(#"shell:AppsFolder\MSTeams_8wekyb3d8bbwe!MSTeams"#).title, "Teams")
        XCTAssertEqual(Program.named(#"C:\Tools\Editor.exe"#).title, "Editor")
        XCTAssertEqual(Program.named("winword").title, "winword")
        XCTAssertEqual(Program.named("MSTeams_8wekyb3d8bbwe!MSTeams").title, "Teams")
        XCTAssertEqual(Program.named("Contoso.Notes_1abc!Main").title, "Notes")
        XCTAssertEqual(Program.recent("a.exe\nb.exe").map(\.title), ["a", "b"])
    }

    func testRecentProgramsAreListedOnce() {
        XCTAssertEqual(Program.recents("a.exe\nb.exe", adding: "B.EXE"), "B.EXE\na.exe")
        XCTAssertEqual(Program.recents("a.exe", adding: "EXPLORER.EXE"), "a.exe")
        XCTAssertEqual(Program.recents("a.exe", adding: "MSTeams_8wekyb3d8bbwe!MSTeams"), "a.exe")
        XCTAssertEqual(Program.recent("Contoso.Notes_1abc!Main\n" + #"shell:AppsFolder\Contoso.Notes_1abc!Main"#).count, 1)
    }
}
