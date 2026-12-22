import XCTest

@testable import Kafes

final class InstalledAppsTests: XCTestCase {
    private var folder: URL!
    private var defaults: UserDefaults!
    private var settings: ConnectionSettings!
    private let suite = "KafesTest-\(UUID().uuidString)"

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        settings = ConnectionSettings(host: "pc", username: "me", password: "", domain: "", commandAsControl: true, insecure: false)
        settings.openedFiles = folder
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        defaults.removePersistentDomain(forName: suite)
    }

    func testProgramsNameAppsTheWayWindowsStartsThem() {
        for (id, program) in [
            ("MSTeams_8wekyb3d8bbwe!MSTeams", #"shell:AppsFolder\MSTeams_8wekyb3d8bbwe!MSTeams"#),
            (#"{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\charmap.exe"#, #"shell:AppsFolder\{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\charmap.exe"#),
            ("Microsoft.Windows.Explorer", "explorer.exe"),
            (#"C:\Tools\Editor.exe"#, #"C:\Tools\Editor.exe"#),
            (#"\\server\Tools\Editor.exe"#, #"\\server\Tools\Editor.exe"#),
        ] {
            XCTAssertEqual(InstalledApp.program(forAppID: id), program)
        }
        XCTAssertEqual(InstalledApp.id(ofProgram: #"Shell:appsfolder\MSEdge"#), "MSEdge")
        for program in ["notepad.exe", #"shell:AppsFolder\"#, #"C:\shell:AppsFolder\x"#] {
            XCTAssertNil(InstalledApp.id(ofProgram: program))
        }
    }

    func testListTakesOnlyWhatAMenuCanShow() throws {
        let json = #"""
        [{"Name":"Word","AppID":"Word"},{"Name":"Édition 10","AppID":"e10"},{"Name":"Édition 9","AppID":"e9"},
         {"Name":"word again","AppID":"WORD"},{"Name":" ","AppID":"blank"},{"Name":"No ID","AppID":""},
         {"Name":"Two\nlines","AppID":"lines"},{"Name":"Website","AppID":"https://example.com"}]
        """#
        // Windows PowerShell starts the file with a byte order mark.
        let apps = try InstalledApp.list(from: Data([0xEF, 0xBB, 0xBF]) + Data(json.utf8))
        XCTAssertEqual(apps.map(\.name), ["Édition 9", "Édition 10", "Word"])
        XCTAssertThrowsError(try InstalledApp.list(from: Data("[{".utf8)))
    }

    func testReadsTheListOnceItIsWrittenAndKeepsItForTheAccount() throws {
        let installed = InstalledApps(for: settings, defaults: defaults)
        XCTAssertTrue(installed.apps.isEmpty)
        let leftover = folder.appendingPathComponent("installed-apps-\(UUID().uuidString).json")
        let document = folder.appendingPathComponent("installed-apps-report.json")
        for file in [leftover, document] { try Data().write(to: file) }
        var arguments: [String] = []
        installed.refresh { _, _ in false }
        installed.refresh { program, argument in
            XCTAssertEqual(program, "powershell.exe")
            arguments.append(argument)
            return true
        }
        installed.refresh { _, _ in XCTFail("once per connection"); return true }
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: document.path))
        XCTAssertTrue(installed.isConsole(appID: "Microsoft.WindowsTerminal_8wekyb3d8bbwe!App"))
        XCTAssertFalse(installed.isConsole(appID: "MSTeams_8wekyb3d8bbwe!MSTeams"))

        // Only the first result belongs to Kafes. The user can start PowerShell as well.
        XCTAssertFalse(installed.completed("notepad.exe", failure: nil))
        XCTAssertTrue(installed.completed("powershell.exe", failure: nil))
        XCTAssertFalse(installed.completed("powershell.exe", failure: nil))

        let argument = try XCTUnwrap(arguments.first)
        let start = try XCTUnwrap(argument.range(of: #"\\tsclient\Kafes\"#)).upperBound
        let file = folder.appendingPathComponent(String(argument[start...].prefix { $0 != "'" }))
        try Data(#"[{"Name":"Teams","AppID":"MSTeams!App"}]"#.utf8).write(to: file)
        setxattr(file.path, OpenedFiles.writingMark, "", 0, 0, 0)
        RunLoop.main.run(until: Date() + 0.8)
        XCTAssertTrue(installed.apps.isEmpty, "Windows is still writing")

        let changed = expectation(description: "read")
        installed.onChange = changed.fulfill
        removexattr(file.path, OpenedFiles.writingMark, 0)
        wait(for: [changed], timeout: 5)
        XCTAssertEqual(installed.apps, [InstalledApp(name: "Teams", id: "MSTeams!App")])
        RunLoop.main.run(until: Date() + 0.1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(installed.isConsole(appID: "Microsoft.WindowsTerminal_8wekyb3d8bbwe!App"))

        XCTAssertEqual(InstalledApps(for: settings, defaults: defaults).apps, installed.apps)
        var other = settings!
        other.username = "another"
        XCTAssertTrue(InstalledApps(for: other, defaults: defaults).apps.isEmpty)
    }

    func testNeedsTheSharedFolder() {
        settings.openedFiles = nil
        InstalledApps(for: settings, defaults: defaults).refresh { _, _ in XCTFail("nowhere to write"); return true }
        settings.openedFiles = folder
        settings.insecure = true
        InstalledApps(for: settings, defaults: defaults).refresh { _, _ in XCTFail("a mock host"); return true }
    }
}
