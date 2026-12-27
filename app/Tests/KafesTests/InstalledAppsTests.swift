import CKafes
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

    @MainActor func testRunningChoiceUsesFirstInstalledNameAndKeepsRunningProgram() {
        let installed = InstalledApps.Snapshot([
            InstalledApp(name: "First", id: "Contoso.Editor"),
            InstalledApp(name: "Alias", id: "CONTOSO.EDITOR"),
            InstalledApp(name: "Files", id: "Microsoft.Windows.Explorer"),
        ])
        XCTAssertEqual(installed.choice(appID: "contoso.editor", name: "Window"),
                       .init(program: #"shell:AppsFolder\contoso.editor"#, name: "First"))
        XCTAssertEqual(installed.choice(appID: "MICROSOFT.WINDOWS.EXPLORER", name: "Window"),
                       .init(program: "explorer.exe", name: "Files"))
    }

    @MainActor func testRunningChoiceForUnlistedApps() {
        let installed = InstalledApps.Snapshot([InstalledApp(name: "Word", id: "Word")])
        XCTAssertNil(installed.choice(appID: "Unknown", name: "Window"))
        XCTAssertEqual(installed.choice(appID: "New!App", name: "New"),
                       .init(program: #"shell:AppsFolder\New!App"#, name: "New"))
        let path = #"C:\Tools\Editor.exe"#
        XCTAssertEqual(installed.choice(appID: path, name: "Editor"), .init(program: path, name: "Editor"))
        XCTAssertEqual(InstalledApps.Snapshot([]).choice(appID: "Unknown", name: "Window"),
                       .init(program: #"shell:AppsFolder\Unknown"#, name: "Window"))
    }

    func testOnlyPackagedAppsLaunchByID() {
        let executable = #"C:\Tools\go_now!.exe"#
        XCTAssertEqual(WindowsLaunch(executable, arguments: "file"), .executable(executable, arguments: "file"))
        XCTAssertEqual(WindowsLaunch("go_now!.exe"), .executable("go_now!.exe"))
        XCTAssertEqual(WindowsLaunch(#"shell:AppsFolder\Contoso_1!Main"#), .appID("Contoso_1!Main"))
        XCTAssertEqual(WindowsLaunch(#"shell:AppsFolder\A, "B""#),
                       .executable("explorer.exe", arguments: #""shell:AppsFolder\A, B""#))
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

    private func png(_ size: Int) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    func testTakesOnlySmallPNGIcons() throws {
        let icon = try png(48)
        let json = try JSONSerialization.data(withJSONObject: [
            ["Name": "Calculator", "AppID": "Microsoft.WindowsCalculator_8wekyb3d8bbwe!App", "Icon": icon.base64EncodedString()],
            ["Name": "Huge", "AppID": "huge", "Icon": try png(257).base64EncodedString()],
            ["Name": "Not a PNG", "AppID": "tiff", "Icon": Data(repeating: 0x4D, count: 100).base64EncodedString()],
            ["Name": "Plain", "AppID": "plain", "Icon": NSNull()],
        ])
        let apps = try InstalledApp.list(from: json)
        XCTAssertEqual(apps.map(\.icon), [icon, nil, nil, nil])
        let icons = InstalledApp.icons(of: apps)
        XCTAssertEqual(Array(icons.keys), ["calc.exe"])
        let shortcuts = StartMenuShortcuts(saved: [:])
        XCTAssertTrue(shortcuts.image(for: shortcuts.entries[1], icons: icons) === icons["calc.exe"])
        XCTAssertFalse(shortcuts.image(for: shortcuts.entries[2], icons: icons) === icons["calc.exe"])
        XCTAssertEqual(icons["calc.exe"]?.size, NSSize(width: 16, height: 16))
    }

    @MainActor func testStartAndEditorShareIconsUntilWindowsChangesTheList() throws {
        _ = NSApplication.shared
        let start = StartMenu()
        var app = InstalledApp(name: "Explorer", id: "Microsoft.Windows.Explorer", icon: try png(32))
        defaults.set(try PropertyListEncoder().encode([app]), forKey: settings.pc.preferenceKey("installedApps"))
        let installed = InstalledApps(for: settings, defaults: defaults)
        func open() throws -> NSImage {
            start.update(.apps("pc", installed: installed.snapshot))
            let icon = try XCTUnwrap(start.menu.item(withTitle: "File Explorer")?.image)
            XCTAssertTrue(start.menu.item(withTitle: "All Apps")?.submenu?.items.first?.image === icon)
            return icon
        }
        let saved = try XCTUnwrap(installed.icons["explorer.exe"])
        XCTAssertTrue(try open() === saved)
        start.invalidate()
        XCTAssertTrue(try open() === saved)

        // Only the PNG changes. The previously displayed menu must still be replaced.
        app.icon = try png(48)
        let changed = expectation(description: "updated icon")
        installed.onChange = changed.fulfill
        var argument = ""
        let shell = PowerShell { argument = $1; return true }
        installed.refresh(with: shell)
        let path = try XCTUnwrap(argument.range(of: #"\\tsclient\Kafes\"#)).upperBound
        let file = folder.appendingPathComponent(String(argument[path...].prefix { $0 != "'" }))
        try JSONEncoder().encode([app]).write(to: file)
        wait(for: [changed], timeout: 5)
        let refreshed = try open()
        XCTAssertFalse(refreshed === saved)
        XCTAssertTrue(installed.icons["explorer.exe"] === refreshed)
        XCTAssertEqual(refreshed.representations.first?.pixelsWide, 48)
        start.update(.disconnected())
        XCTAssertNil(start.menu.item(withTitle: "All Apps"))
    }

    @MainActor func testReadsTheListOnceItIsWrittenAndKeepsItForTheAccount() throws {
        let installed = InstalledApps(for: settings, defaults: defaults)
        XCTAssertTrue(installed.apps.isEmpty)
        XCTAssertTrue(installed.icons.isEmpty)
        let original = installed.snapshot
        XCTAssertEqual(original.choice(appID: "MSTeams!App", name: "Window")?.name, "Window")
        let leftover = folder.appendingPathComponent("installed-apps-\(UUID().uuidString).json")
        let document = folder.appendingPathComponent("installed-apps-report.json")
        for file in [leftover, document] { try Data().write(to: file) }
        var arguments: [String] = []
        installed.refresh(with: PowerShell { _, _ in false })
        let powerShell = PowerShell { program, argument in
            XCTAssertEqual(program, "powershell.exe")
            arguments.append(argument)
            return true
        }
        installed.refresh(with: powerShell)
        installed.refresh(with: powerShell)
        XCTAssertEqual(arguments.count, 1, "once per connection")
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: document.path))
        XCTAssertTrue(powerShell.isConsole(appID: "Microsoft.WindowsTerminal_8wekyb3d8bbwe!App"))
        XCTAssertFalse(powerShell.isConsole(appID: "MSTeams_8wekyb3d8bbwe!MSTeams"))

        // Only the first result belongs to Kafes. The user can start PowerShell as well.
        XCTAssertFalse(powerShell.completed("notepad.exe", failure: nil))
        XCTAssertTrue(powerShell.completed("powershell.exe", failure: nil))
        XCTAssertFalse(powerShell.completed("powershell.exe", failure: nil))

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
        XCTAssertEqual(installed.snapshot.choice(appID: "MSTeams!App", name: "Window")?.name, "Teams")
        XCTAssertEqual(original.choice(appID: "MSTeams!App", name: "Window")?.name, "Window")
        RunLoop.main.run(until: Date() + 0.1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(powerShell.isConsole(appID: "Microsoft.WindowsTerminal_8wekyb3d8bbwe!App"))

        XCTAssertEqual(InstalledApps(for: settings, defaults: defaults).apps, installed.apps)
        var other = settings!
        other.username = "another"
        XCTAssertTrue(InstalledApps(for: other, defaults: defaults).apps.isEmpty)
    }

    @MainActor func testRefusesAListThatIsTooLargeOrALink() throws {
        let list = Data(#"[{"Name":"Teams","AppID":"MSTeams!App"}]"#.utf8)
        let elsewhere = folder.appendingPathComponent("elsewhere.json")
        try list.write(to: elsewhere)
        for link in [false, true] {
            let installed = InstalledApps(for: settings, defaults: defaults)
            var argument = ""
            let powerShell = PowerShell { argument = $1; return true }
            installed.refresh(with: powerShell)
            let start = try XCTUnwrap(argument.range(of: #"\\tsclient\Kafes\"#)).upperBound
            let file = folder.appendingPathComponent(String(argument[start...].prefix { $0 != "'" }))
            if link {
                try FileManager.default.createSymbolicLink(at: file, withDestinationURL: elsewhere)
            } else {
                try (list + Data(repeating: 0x20, count: 1 << 22)).write(to: file)
            }
            RunLoop.main.run(until: Date() + 1.2)
            XCTAssertTrue(installed.apps.isEmpty)
            XCTAssertNil(try? FileManager.default.attributesOfItem(atPath: file.path), "it is no use any more")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: elsewhere.path))
    }

    @MainActor func testReconnectRetriesOnlyUntilAListDecodes() throws {
        let installed = InstalledApps(for: settings, defaults: defaults)
        var requests: [String] = []
        let shell = PowerShell { _, arguments in requests.append(arguments); return true }
        func answer(_ text: String) throws {
            let argument = try XCTUnwrap(requests.last)
            let start = try XCTUnwrap(argument.range(of: #"\\tsclient\Kafes\"#)).upperBound
            let file = folder.appendingPathComponent(String(argument[start...].prefix { $0 != "'" }))
            try Data(text.utf8).write(to: file)
            let deadline = Date() + 5
            while FileManager.default.fileExists(atPath: file.path), Date() < deadline {
                RunLoop.main.run(until: Date() + 0.05)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
        installed.refresh(with: shell)
        try answer("[{")
        installed.connectionLost()
        installed.refresh(with: shell)
        XCTAssertEqual(requests.count, 2, "an incomplete list should be retried")
        installed.connectionLost()
        try answer(#"[{"Name":"Word","AppID":"Word"}]"#)
        installed.refresh(with: shell)
        XCTAssertEqual(installed.apps.map(\.name), ["Word"])
        XCTAssertEqual(requests.count, 2, "a valid late answer still counts")
    }

    @MainActor func testNeedsTheSharedFolder() {
        settings.openedFiles = nil
        let powerShell = PowerShell { _, _ in XCTFail("nowhere to write, or a mock host"); return true }
        InstalledApps(for: settings, defaults: defaults).refresh(with: powerShell)
        settings.openedFiles = folder
        settings.insecure = true
        InstalledApps(for: settings, defaults: defaults).refresh(with: powerShell)
    }

    func testKnowsTheOpenApps() {
        var running = RunningApps()
        var requested: [UInt32] = []
        let handle = { (event: WindowEvent) in running.handle(event) { requested.append($0) } }
        let frame = KafesRect(x: 0, y: 0, width: 100, height: 100)
        let window = { (id: UInt32, owner: UInt32, title: String, visible: KafesRect?) in
            WindowEvent.windowUpserted(RemoteWindowInfo(
                id: id, ownerID: owner, style: 0x10CF_0000, extendedStyle: 0, showState: 1,
                title: title, frame: frame, visible: visible
            ))
        }
        let tool = #"D:\Tools\tool.exe"#
        handle(window(1, 0, "", nil))
        handle(window(1, 0, "Portable Tool", frame))
        handle(window(1, 0, "Portable Tool", frame))
        handle(window(2, 1, "Options", frame))
        handle(window(3, 0, "Portable Tool", frame))
        XCTAssertEqual(requested, [1, 2, 3])
        XCTAssertTrue(running.apps.isEmpty)
        handle(.applicationID(window: 1, id: tool))
        handle(.applicationID(window: 3, id: tool.uppercased()))
        XCTAssertEqual(running.apps.map(\.appID), [tool])
        XCTAssertEqual(running.apps.map(\.name), ["Tool"])
        handle(.windowDeleted(3))
        handle(window(1, 0, "Portable Tool", nil))
        XCTAssertTrue(running.apps.isEmpty, "it is hidden")
        handle(window(1, 0, "Portable Tool", frame))
        XCTAssertEqual(running.apps.count, 1)

        handle(.interrupted(true))
        XCTAssertTrue(running.apps.isEmpty)
        handle(window(1, 0, "Portable Tool", frame))
        handle(.applicationID(window: 1, id: tool))
        XCTAssertEqual(running.apps.count, 1)
        handle(window(1, 0, "Portable Tool", nil))
        handle(window(2, 1, "Options", frame))
        handle(.applicationID(window: 2, id: tool))
        XCTAssertEqual(running.apps.count, 1, "its dialog is still open")
        handle(.windowDeleted(2))
        handle(.windowDeleted(1))
        XCTAssertTrue(running.apps.isEmpty)
    }
}
