import XCTest
@testable import Kafes

final class InstalledAppsTests: XCTestCase {
    private func emptyDefaults() -> UserDefaults {
        let suite = "InstalledAppsTests"
        UserDefaults().removePersistentDomain(forName: suite)
        return UserDefaults(suiteName: suite)!
    }

    func testPairShortcutsBelongToOneAccountAndCannotOutliveThePair() throws {
        let defaults = emptyDefaults()
        let pc = SavedPC(host: "PC", username: "me", domain: "")
        let other = SavedPC(host: "PC", username: "other", domain: "")
        pc.save(in: defaults)
        other.save(in: defaults)
        let pair = AppPair(id: UUID(), title: "Writing", first: "notepad.exe", second: "explorer.exe")
        defaults.set(try JSONEncoder().encode([pair]), forKey: AppPair.key(pc))
        let offered = try XCTUnwrap(ShortcutApp.all(in: defaults).first { $0.program.title == "Writing" })
        XCTAssertEqual(offered.pc, pc)
        XCTAssertEqual(ShortcutApp.resolve([offered.id], in: defaults).first?.command, pair.program.id)
        XCTAssertTrue(ShortcutApp.resolve([other.accountKey + "\n" + pair.program.id], in: defaults).isEmpty)
        AppPair.forget(pc, defaults: defaults)
        XCTAssertTrue(ShortcutApp.resolve([offered.id], in: defaults).isEmpty)
    }

    func testTheListOfAPCStaysForShortcuts() throws {
        let defaults = emptyDefaults()
        let pc = SavedPC(host: "Office", username: "me", domain: "")
        pc.save(in: defaults)
        let json = #"[{"Name":"Word","AppID":"Microsoft.Office.WINWORD.EXE.15"},{"Name":"Microsoft Teams","AppID":"MSTeams_8wekyb3d8bbwe!MSTeams"}]"#
        let apps = try InstalledApp.list(from: Data(json.utf8))
        XCTAssertEqual(apps.map(\.name).sorted(), ["Microsoft Teams", "Word"])
        let account = ConnectionSettings(host: "office", username: "ME", password: "").accountKey
        defaults.set(try PropertyListEncoder().encode(apps), forKey: "installedApps." + account)

        let offered = ShortcutApp.all(in: defaults)
        XCTAssertEqual(Set(offered.map(\.id)).count, offered.count, "each app is there once")
        let word = try XCTUnwrap(offered.first { $0.program.title == "Word" })
        XCTAssertEqual(word.program.id, #"shell:AppsFolder\Microsoft.Office.WINWORD.EXE.15"#)
        XCTAssertEqual(InstalledApp.id(ofProgram: word.program.id), "Microsoft.Office.WINWORD.EXE.15")
        XCTAssertEqual(offered.filter { $0.program.title.contains("Teams") }.map(\.program.title), ["Teams"])
    }

    func testShortcutsLoadOnlyRequestedAccountsOncePerQuery() throws {
        final class CountingDefaults: UserDefaults {
            var reads: [String] = []
            override func data(forKey key: String) -> Data? {
                reads.append(key)
                return super.data(forKey: key)
            }
        }
        let suite = "InstalledAppsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(CountingDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = SavedPC(host: "Office", username: "me", domain: "")
        let work = SavedPC(host: "Office", username: "me", domain: "CORP")
        let other = SavedPC(host: "Home", username: "me", domain: "")
        for pc in [local, work, other] { pc.save(in: defaults) }
        let path = #"C:\Tools\Editor.exe"#
        for pc in [local, work] {
            let apps = [InstalledApp(name: pc.account, id: path), InstalledApp(name: "Duplicate", id: path.lowercased())]
            defaults.set(try PropertyListEncoder().encode(apps), forKey: pc.preferenceKey("installedApps"))
        }
        let editor = "\n" + path.lowercased()
        let ids = [work.accountKey + editor, local.accountKey + editor, work.accountKey + editor]
        let resolved = ShortcutApp.resolve(ids, in: defaults)
        XCTAssertEqual(resolved.map(\.id), ids)
        XCTAssertEqual(resolved.map(\.program.title), [work.account, local.account, work.account])
        XCTAssertEqual(resolved.map(\.command), [path, path, path])
        XCTAssertEqual(defaults.reads.sorted(), [local, work].map { $0.preferenceKey("installedApps") }.sorted())

        defaults.reads = []
        let invalid = ["", "missing", other.accountKey + "\n", "\neditor.exe", "gone@office" + editor]
        XCTAssertTrue(ShortcutApp.resolve(invalid, in: defaults).isEmpty)
        XCTAssertTrue(defaults.reads.isEmpty)
    }

    func testShortcutIconsUseTheFirstMatchOnEachPC() throws {
        let defaults = emptyDefaults()
        let home = SavedPC(host: "Home", username: "me", domain: "")
        let work = SavedPC(host: "Work", username: "me", domain: "")
        let apps = [
            InstalledApp(name: "Notes", id: #"D:\Tools\Notepad.exe"#),
            InstalledApp(name: "Windows Notepad", id: "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App", icon: Data([1])),
            InstalledApp(name: "First editor", id: #"D:\Tools\Editor.exe"#, icon: Data([2])),
            InstalledApp(name: "Second editor", id: #"C:\Tools\Editor.exe"#, icon: Data([3])),
        ]
        defaults.set("Editor.exe", forKey: "recentPrograms")
        for pc in [home, work] {
            pc.save(in: defaults)
            let catalog = pc == home ? apps : Array(apps.reversed())
            defaults.set(try PropertyListEncoder().encode(catalog), forKey: pc.preferenceKey("installedApps"))
        }
        let ids = [home, work].flatMap { [$0.accountKey + "\nnotepad.exe", $0.accountKey + "\neditor.exe"] }
        let shortcuts = ShortcutApp.resolve(ids, in: defaults)
        XCTAssertEqual(shortcuts.map(\.id), ids)
        XCTAssertEqual(shortcuts.map(\.program.icon), [nil, Data([2]), Data([1]), Data([3])])
    }

    func testShortcutsStopMatchingEachPCAsSoonAsItsIDsAreFound() {
        let defaults = emptyDefaults()
        let office = SavedPC(host: "Office", username: "me", domain: "")
        let home = SavedPC(host: "Home", username: "me", domain: "")
        for pc in [office, home] { pc.save(in: defaults) }

        // Both catalogs start with the built-ins and have entries after the requested ones.
        let first = ShortcutApp(pc: office, program: Program.builtIn[0]).id
        let second = ShortcutApp(pc: office, program: Program.builtIn[1]).id
        let other = ShortcutApp(pc: home, program: Program.builtIn[0]).id
        var checked: [SavedPC: [String]] = [:]
        let resolved = ShortcutApp.resolve([second, "malformed", other, first, second], in: defaults) { app in
            let id = app.id
            checked[app.pc, default: []].append(id)
            return id
        }
        XCTAssertEqual(checked, [office: [first, second], home: [other]])
        XCTAssertEqual(resolved.map(\.id), [second, other, first, second])
    }

    func testShortcutsMatchFullIDsRatherThanProgramKeys() throws {
        let defaults = emptyDefaults()
        let pc = SavedPC(host: "Office", username: "me", domain: "")
        pc.save(in: defaults)
        let app = InstalledApp(name: "Listed editor", id: "Example.Editor_123!App", icon: Data([1]))
        defaults.set(try PropertyListEncoder().encode([app]), forKey: pc.preferenceKey("installedApps"))

        // A bare package ID and its AppsFolder command share a program key, but not a shortcut ID.
        let bare = app.id.lowercased()
        let listed = pc.accountKey + "\n" + app.program.lowercased()
        let ids = [listed, pc.accountKey + "\n" + bare, listed]
        let resolved = ShortcutApp.resolve(ids, in: defaults)
        XCTAssertEqual(resolved.map(\.id), ids)
        XCTAssertEqual(resolved.map(\.command), [app.program, bare, app.program])
        XCTAssertEqual(resolved.map(\.program.icon), [app.icon, nil, app.icon])
    }

    func testShortcutsKeepTheFirstSavedAccountAndFallBackOnlyForMissingIDs() throws {
        let defaults = emptyDefaults()
        defaults.set([["host": "Office", "username": "Me"], ["host": "office", "username": "me"]], forKey: "savedPCs")
        let pc = SavedPC(host: "Office", username: "Me", domain: "")
        let calculator = InstalledApp(name: "Other name", id: "Microsoft.WindowsCalculator_8wekyb3d8bbwe!App", icon: Data([1]))
        defaults.set(try PropertyListEncoder().encode([calculator]), forKey: pc.preferenceKey("installedApps"))
        defaults.set("Tool.exe", forKey: "recentPrograms")
        let ids = ["calc.exe", "tool.exe", "TOOL.exe", "Old.exe"].map { pc.accountKey + "\n" + $0 }
        let resolved = ShortcutApp.resolve(ids, in: defaults)
        XCTAssertEqual(resolved.map(\.pc.account), Array(repeating: pc.account, count: ids.count))
        XCTAssertEqual(resolved.map(\.command), ["calc.exe", "Tool.exe", "TOOL.exe", "Old.exe"])
        XCTAssertEqual(resolved.map(\.program.title), ["Calculator", "Tool", "TOOL", "Old"])
        XCTAssertEqual(resolved.first?.program.icon, calculator.icon)
    }

    func testEachPCGetsWhatTheUserChoseForIt() {
        let defaults = emptyDefaults()
        XCTAssertEqual(Choices.saved(host: "Office", tailcat: false, defaults: defaults), Choices(), "a new one gets no microphone")
        DeviceSharing(microphone: true, camera: false).save(host: "Office", defaults: defaults)
        defaults.set(ClipboardMode.off.rawValue, forKey: ClipboardMode.key("Office"))
        defaults.set(true, forKey: "windowsNotifications")
        let choices = Choices.saved(host: "office", tailcat: false, defaults: defaults)
        XCTAssertEqual(choices.capture, DeviceSharing(microphone: true, camera: false))
        XCTAssertEqual(choices.clipboard, .off)
        XCTAssertFalse(Choices.saved(host: "Office", tailcat: true, defaults: defaults).capture.microphone, "it can be another PC")

        var settings = ConnectionSettings(host: "Office", username: "me", password: "")
        settings.choices = choices
        XCTAssertEqual(settings.choices, choices)
        settings.mode = .desktop
        settings.choices = choices
        XCTAssertFalse(settings.notifications, "the desktop shows its own")

        Choices.forget(host: "OFFICE", defaults: defaults)
        let next = Choices.saved(host: "Office", tailcat: false, defaults: defaults)
        XCTAssertEqual(next.capture, DeviceSharing(), "it can be another PC with this name")
        XCTAssertEqual(next.clipboard, .text)
    }

    func testAnAppThatThePCDidNotListHasAName() {
        XCTAssertEqual(Program.named(#"shell:AppsFolder\Microsoft.Office.WINWORD.EXE.15"#).title, "Word")
        XCTAssertEqual(Program.named("Microsoft.WindowsTerminal_8wekyb3d8bbwe!App").title, "WindowsTerminal")
    }

    @MainActor func testTheMenuOfTheIconHasTheAppsOpenedLast() {
        let defaults = emptyDefaults()
        defer { UIApplication.shared.shortcutItems = [] }
        let pc = SavedPC(host: "Office", username: "me", domain: "")
        pc.save(in: defaults)
        for program in ["calc.exe", "explorer.exe", "notepad.exe", "mspaint.exe", "CALC.EXE", "winword.exe"] {
            RecentApp.add(.named(program), on: pc, defaults: defaults)
        }
        XCTAssertEqual(RecentApp.all(in: defaults).map(\.title), ["winword", "Calculator", "Paint", "Notepad"])
        XCTAssertEqual(UIApplication.shared.shortcutItems?.map(\.localizedTitle), ["winword", "Calculator", "Paint", "Notepad"])
        pc.remove(from: defaults)
        RecentApp.updateMenu(defaults: defaults)
        XCTAssertEqual(UIApplication.shared.shortcutItems, [], "its PC is gone")
    }

    @MainActor func testTheListIsAskedForAgainOnlyIfItWasLost() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var settings = ConnectionSettings(host: "Office", username: "me", password: "")
        settings.openedFiles = folder
        let installed = InstalledApps(for: settings, defaults: emptyDefaults())
        var requests: [String] = []
        let powerShell = PowerShell { _, arguments in
            requests.append(arguments)
            return true
        }
        installed.refresh(with: powerShell)
        installed.refresh(with: powerShell)
        XCTAssertEqual(requests.count, 1)
        powerShell.connectionLost()
        installed.connectionLost()
        installed.refresh(with: powerShell)
        XCTAssertEqual(requests.count, 2)

        let start = try XCTUnwrap(requests[1].range(of: #"\\tsclient\Kafes\"#)).upperBound
        let file = folder.appendingPathComponent(String(requests[1][start...].prefix { $0 != "'" }))
        try Data(#"[{"Name":"Word","AppID":"Word"}]"#.utf8).write(to: file)
        let deadline = Date(timeIntervalSinceNow: 30)
        while installed.apps.isEmpty, Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
        XCTAssertEqual(installed.apps.map(\.name), ["Word"])
        installed.connectionLost()
        installed.refresh(with: powerShell)
        XCTAssertEqual(requests.count, 2, "it has the list")
    }

    func testTheHelperIsInTheApp() throws {
        let helper = try XCTUnwrap(WindowsNotifications.bundledHelper())
        XCTAssertEqual(helper.prefix(2), Data("MZ".utf8))
    }

    @MainActor func testAShortcutNeedsASavedPassword() {
        let pc = SavedPC(host: "no-such-pc.invalid", username: "nobody", domain: "")
        XCTAssertThrowsError(try ConnectionSettings.saved(for: pc, program: nil, defaults: emptyDefaults()))
    }
}
