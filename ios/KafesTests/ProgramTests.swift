import XCTest
@testable import Kafes

final class ProgramTests: XCTestCase {
    func testRecentAppsUseTheCurrentPCsNamesAndIcons() throws {
        let app = InstalledApp(name: "Work notes", id: "Contoso.Notes_1abc!Main", icon: Data([1, 2]))
        let program = Program.named(app.id)
        let listed = try XCTUnwrap(program.listed(in: [app]))
        XCTAssertEqual(listed.id, program.id)
        XCTAssertEqual(listed.title, app.name)
        XCTAssertEqual(listed.withIcon(from: [app]).icon, app.icon)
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
