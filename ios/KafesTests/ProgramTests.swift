import XCTest
@testable import Kafes

final class ProgramTests: XCTestCase {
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
            XCTAssertEqual(Program.target(of: id).name, name)
            XCTAssertEqual(Program.target(of: id).isAppID, isAppID, id)
        }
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
    }
}
