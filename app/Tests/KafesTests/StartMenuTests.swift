import AppKit
import XCTest

@testable import Kafes

@MainActor
final class StartMenuTests: XCTestCase {
    func testReuseEndsWhenShortcutsBundlesOrSessionChange() throws {
        _ = NSApplication.shared
        let start = StartMenu()
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bundle) }
        let saved = ["writer.exe": bundle]
        func open() throws -> NSMenuItem {
            start.update(.apps("WorkPC", programs: saved))
            return try XCTUnwrap(start.menu.item(withTitle: "Writer"))
        }

        let writer = try open()
        XCTAssertTrue(try open() === writer)
        let icon = bundle.appendingPathComponent("Icon\r")
        try Data([1]).write(to: icon)
        let refreshed = try open()
        XCTAssertFalse(refreshed === writer)
        try Data([2]).write(to: icon)
        let overwritten = try open()
        XCTAssertFalse(overwritten === refreshed)
        start.invalidate()
        XCTAssertFalse(try open() === overwritten)
        start.update(.apps("WorkPC", programs: saved, preferences: [.init(program: "writer.exe", hidden: true)]))
        XCTAssertNil(start.menu.item(withTitle: "Writer"))
        _ = try open()
        start.update(.apps("WorkPC"))
        XCTAssertNil(start.menu.item(withTitle: "Writer"))
    }

    func testOnlyConnectedSessionsOfferPrograms() throws {
        _ = NSApplication.shared
        let start = StartMenu()
        var selected: [StartMenu.Command] = []
        start.onSelect = { selected.append($0) }
        func choose(_ title: String) throws {
            let item = try XCTUnwrap(start.menu.item(withTitle: title))
            XCTAssertTrue(item.isEnabled)
            start.menu.performActionForItem(at: start.menu.index(of: item))
        }

        start.update(.apps("WorkPC"))
        XCTAssertEqual(start.menu.items.first?.title, "Connected to WorkPC")
        for item in start.menu.items where item.action != nil {
            XCTAssertNotNil(item.image, item.title)
        }
        try choose("File Explorer")
        try choose("All Apps…")
        try choose("Run Program…")
        try choose("Customize Start Menu…")
        XCTAssertNil(start.menu.item(withTitle: "Use Single Window"))
        try choose("Switch to Windows Desktop")
        try choose("Disconnect")
        XCTAssertEqual(selected, [
            .launch("explorer.exe"), .launch("explorer.exe", arguments: "shell:AppsFolder"),
            .runProgram, .customize, .toggleDesktop, .disconnect,
        ])

        let previous = try XCTUnwrap(start.menu.item(withTitle: "Paint"))
        start.invalidate()
        selected.removeAll()
        for state in [StartMenu.State.reconnecting("WorkPC"), .connecting("WorkPC"), .disconnected()] {
            start.update(state)
            XCTAssertNil(start.menu.item(withTitle: "All Apps…"))
            XCTAssertNil(start.menu.item(withTitle: "Run Program…"))
            XCTAssertNil(start.menu.item(withTitle: "Customize Start Menu…"))
            XCTAssertNil(start.menu.item(withTitle: "Use Single Window"))
            XCTAssertNil(start.menu.item(withTitle: "Use Separate Windows"))
            XCTAssertNil(start.menu.item(withTitle: "Paint"))
            XCTAssertNil(start.menu.item(withTitle: "Switch to Windows Desktop"))
        }
        try choose("Connect to Windows…")
        start.update(.apps("HomePC"))
        NSApp.sendAction(try XCTUnwrap(previous.action), to: previous.target, from: previous)
        XCTAssertEqual(selected, [.connect(nil)])
    }

    func testConnectedHeaderFollowsTheLatencyWithoutANewMenu() throws {
        _ = NSApplication.shared
        let start = StartMenu()
        func labels(in view: NSView?) -> [String] {
            (view as? NSTextField).map { [$0.stringValue] } ?? view?.subviews.flatMap(labels) ?? []
        }
        func shown() -> [String] { labels(in: start.menu.items.first?.view) }

        start.update(.apps("WorkPC"))
        XCTAssertEqual(shown(), ["WorkPC", "Connected"])
        let paint = try XCTUnwrap(start.menu.item(withTitle: "Paint"))
        start.latency = 45
        XCTAssertEqual(shown(), ["WorkPC", "45 ms"])
        XCTAssertEqual(start.menu.items.first?.toolTip, "Connected to WorkPC. Windows answers in 45 ms.")
        start.latency = 0
        XCTAssertEqual(shown(), ["WorkPC", "<1 ms"])
        XCTAssertTrue(start.menu.item(withTitle: "Paint") === paint)

        start.invalidate()
        start.update(.reconnecting("WorkPC"))
        XCTAssertEqual(shown(), ["WorkPC", "Reconnecting…"])
        start.latency = nil
        start.update(.desktop("WorkPC"))
        XCTAssertEqual(shown(), ["WorkPC", "Connected"])
    }

    func testLatencyIsTheTimeUntilWindowsAnswers() {
        var meter = LatencyMeter()
        XCTAssertTrue(meter.ask(about: 7, at: 1))
        // A late answer still counts from the first question.
        XCTAssertFalse(meter.ask(about: 7, at: 2))
        meter.handle(.applicationID(window: 8, id: "other"), at: 2.1)
        XCTAssertNil(meter.milliseconds)
        meter.handle(.applicationID(window: 7, id: "notepad"), at: 2.25)
        XCTAssertEqual(meter.milliseconds, 1250)
        // Without a question, the answer was for somebody else.
        meter.handle(.applicationID(window: 7, id: "notepad"), at: 9)
        XCTAssertEqual(meter.milliseconds, 1250)

        // Windows answers for no window that is gone, so ask about another one.
        XCTAssertTrue(meter.ask(about: 7, at: 10))
        meter.handle(.windowDeleted(7), at: 10.1)
        XCTAssertTrue(meter.ask(about: 8, at: 11))
        meter.handle(.interrupted(true), at: 11.1)
        XCTAssertNil(meter.milliseconds)
        XCTAssertTrue(meter.ask(about: 9, at: 12))
    }

    func testSavedPCsConnectFromStartAndTheDock() throws {
        _ = NSApplication.shared
        let start = StartMenu()
        var selected: [StartMenu.Command] = []
        start.onSelect = { selected.append($0) }
        let pcs = [SavedPC(host: "home", username: "me", domain: ""), SavedPC(host: "work", username: "me", domain: ""),
                   SavedPC(host: "work", username: "admin", domain: "")]
        start.update(.disconnected(pcs))
        start.menu.performActionForItem(at: start.menu.indexOfItem(withTitle: "Connect to home"))
        let dock = start.makeDockMenu(.disconnected(pcs))
        XCTAssertEqual(dock.items.map(\.title), ["Connect to home", "Connect to work as me", "Connect to work as admin", "", "Connect to Windows…"])
        dock.performActionForItem(at: 2)
        XCTAssertEqual(selected, [.connect(pcs[0]), .connect(pcs[2])])
        let domains = ["", "CORP"].map { SavedPC(host: "work", username: "me", domain: $0) }
        XCTAssertEqual(start.makeDockMenu(.disconnected(domains)).items.map(\.title),
                       ["Connect to work as me", #"Connect to work as CORP\me"#, "", "Connect to Windows…"])

        let apps = start.makeDockMenu(.apps("work"))
        XCTAssertGreaterThan(apps.indexOfItem(withTitle: "All Apps…"), 0)
        XCTAssertEqual(start.makeDockMenu(.reconnecting("work")).items.map(\.title), ["Disconnect"])
        // The Dock could still show this menu when the session ends.
        start.invalidate()
        apps.performActionForItem(at: 0)
        XCTAssertEqual(selected.count, 2)
    }

    func testSavedPCTitlesDisambiguateAccountsPerHostInInputOrder() {
        _ = NSApplication.shared
        let start = StartMenu()
        let duplicate = SavedPC(host: "Work", username: "Admin", domain: "East")
        let pcs = [
            SavedPC(host: "BÜRO", username: "Zoë", domain: "Team"),
            duplicate,
            SavedPC(host: "Home", username: "Zoë", domain: "Team"),
            SavedPC(host: "büro", username: "ZOE\u{308}", domain: ""),
            SavedPC(host: "work", username: "Zoë", domain: "West"),
            duplicate,
        ]
        let dock = start.makeDockMenu(.disconnected(pcs))
        XCTAssertEqual(dock.items.prefix(pcs.count).map(\.title), [
            #"Connect to BÜRO as Team\Zoë"#,
            #"Connect to Work as East\Admin"#,
            "Connect to Home",
            "Connect to büro as ZOE\u{308}",
            "Connect to work as Zoë",
            #"Connect to Work as East\Admin"#,
        ])
        XCTAssertEqual(dock.items.compactMap { $0.representedObject as? StartMenu.Command },
                       pcs.map { .connect($0) } + [.connect(nil)])
    }

    func testDockCommandsFollowTheSessionMode() throws {
        let start = StartMenu()
        var selected: [StartMenu.Command] = []
        start.onSelect = { selected.append($0) }
        let connect = start.makeDockMenu(.disconnected())
        connect.performActionForItem(at: 0)
        let apps = start.makeDockMenu(.apps("work"))
        apps.performActionForItem(at: try XCTUnwrap(apps.items.firstIndex { $0.title == "Customize Start Menu…" }))
        apps.performActionForItem(at: try XCTUnwrap(apps.items.firstIndex { $0.title.contains("Desktop") }))
        let desktop = start.makeDockMenu(.desktop("work"))
        XCTAssertNil(desktop.item(withTitle: "Customize Start Menu…"))
        desktop.performActionForItem(at: 0)
        XCTAssertEqual(selected, [.connect(nil), .customize, .toggleDesktop, .toggleDesktop])
    }

    func testDesktopOffersOnlySessionCommandsAndSwitchingBack() throws {
        _ = NSApplication.shared
        let start = StartMenu()
        var selected: [StartMenu.Command] = []
        start.onSelect = { selected.append($0) }
        start.update(.apps("WorkPC"))
        let enter = try XCTUnwrap(start.menu.item(withTitle: "Switch to Windows Desktop"))
        start.menu.performActionForItem(at: start.menu.index(of: enter))
        start.update(.desktop("WorkPC"))
        XCTAssertEqual(start.menu.items.filter { $0.isEnabled }.map(\.title),
                       ["Switch to Windows Apps", "Disconnect", "Quit Kafes"])
        let exit = try XCTUnwrap(start.menu.item(withTitle: "Switch to Windows Apps"))
        start.menu.performActionForItem(at: start.menu.index(of: exit))
        XCTAssertEqual(selected, [.toggleDesktop, .toggleDesktop])
        start.update(.reconnecting("WorkPC"))
        XCTAssertNil(start.menu.item(withTitle: "Switch to Windows Apps"))
        XCTAssertNil(start.menu.item(withTitle: "Use Separate Windows"))
    }

    func testStartGroupsAppsBeforeCommandsAndKeepsStatusVisible() throws {
        _ = NSApplication.shared
        let start = StartMenu()
        let host = String(repeating: "long-pc-name.", count: 8)
        start.update(.apps(host))
        let header = try XCTUnwrap(start.menu.items.first)
        XCTAssertFalse(header.isEnabled)
        XCTAssertEqual(header.toolTip, "Connected to \(host)")
        let view = try XCTUnwrap(header.view)
        view.layoutSubtreeIfNeeded()
        let row = try XCTUnwrap(view.subviews.first as? NSStackView)
        let status = try XCTUnwrap(row.arrangedSubviews.last as? NSTextField)
        XCTAssertEqual(status.stringValue, "Connected")
        XCTAssertGreaterThanOrEqual(status.frame.width, status.intrinsicContentSize.width - 1)
        XCTAssertTrue(view.bounds.contains(row.convert(status.frame, to: view)))

        let menu = start.menu
        XCTAssertLessThan(menu.indexOfItem(withTitle: "Paint"), menu.indexOfItem(withTitle: "All Apps…"))
        let hidden = StartMenuShortcuts.builtIns.map { StartMenuShortcuts.Entry(program: $0.program, hidden: true) }
        start.update(.apps(host, preferences: hidden))
        XCTAssertEqual(start.makeDockMenu(.apps(host, preferences: hidden)).items.first?.title, "All Apps…")
        XCTAssertEqual(menu.items.compactMap { $0.action == nil ? nil : $0.title }, [
            "All Apps…", "Run Program…", "Customize Start Menu…",
            "Switch to Windows Desktop", "Disconnect", "Quit Kafes",
        ])
        XCTAssertFalse(zip(menu.items, menu.items.dropFirst()).contains { $0.isSeparatorItem && $1.isSeparatorItem })
    }

    func testCustomOrderAndVisibilitySurviveRestartForOnlyTheSameAccount() throws {
        _ = NSApplication.shared
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = ConnectionSettings(
            host: "PC:3391", username: "me", password: "", domain: "Work",
            commandAsControl: true, insecure: false
        )
        let path = #"C:\Program Files\Writer.exe"#
        var shortcuts = StartMenuShortcuts(saved: [:])
        let index = try XCTUnwrap(shortcuts.add("  \"\(path)\"  "))
        shortcuts.entries.swapAt(index, 0)
        shortcuts.entries[1].hidden = true
        shortcuts.save(for: session, defaults: defaults)
        let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
        var same = session
        same.host = "pc:3391"
        same.username = "ME"
        same.domain = "work"
        let saved = StartMenuShortcuts.load(for: same.persistentPC, defaults: reopened)
        XCTAssertEqual(saved, shortcuts.entries)
        let changes: [(WritableKeyPath<ConnectionSettings, String>, String)] = [
            (\.host, "PC"), (\.username, "another"), (\.domain, ""),
        ]
        for (field, value) in changes {
            var other = session
            other[keyPath: field] = value
            XCTAssertTrue(StartMenuShortcuts.load(for: other.persistentPC, defaults: reopened).isEmpty)
        }
        var mock = session
        mock.insecure = true
        XCTAssertTrue(StartMenuShortcuts.load(for: mock.persistentPC, defaults: reopened).isEmpty)
        let start = StartMenu()
        start.update(.apps(session.host, preferences: saved))
        let programs = start.menu.items.compactMap { item -> String? in
            guard case .launch(let program, "") = item.representedObject as? StartMenu.Command else { return nil }
            return program
        }
        XCTAssertEqual(programs, [path, "notepad.exe", "mspaint.exe", "explorer.exe"])
        shortcuts.entries = shortcuts.standard
        shortcuts.save(for: session, defaults: defaults)
        XCTAssertTrue(StartMenuShortcuts.load(for: session.persistentPC, defaults: defaults).isEmpty)
    }

    func testHiddenAndAddedAppsMergeWithCurrentLaunchers() throws {
        let bundle = Bundle.main.bundleURL
        var shortcuts = StartMenuShortcuts(saved: ["old.exe": bundle, "editor.exe": bundle])
        let writer = #"D:\Tools\Editor.exe"#
        let index = try XCTUnwrap(shortcuts.add(writer))
        shortcuts.entries[index].hidden = true
        XCTAssertEqual(shortcuts.add(writer.lowercased()), index)
        XCTAssertFalse(shortcuts.entries[index].hidden)
        XCTAssertNil(shortcuts.add("  "))
        XCTAssertNil(shortcuts.add("bad\0program"))
        let editor = try XCTUnwrap(shortcuts.entries.firstIndex { $0.program == "editor.exe" })
        shortcuts.entries[editor].hidden = true
        let updated = StartMenuShortcuts(
            saved: ["EDITOR.EXE": bundle, writer: bundle, "new.exe": bundle], preferences: shortcuts.preferences
        )
        XCTAssertEqual(updated.visible.map(\.program), [
            "explorer.exe", "calc.exe", "notepad.exe", "mspaint.exe", writer, "new.exe",
        ])
        XCTAssertTrue(updated.entries.contains { $0.program == "EDITOR.EXE" && $0.hidden })
    }

    func testSavedProgramsKeepExactPathsAndCanBeDistinguished() throws {
        _ = NSApplication.shared
        let start = StartMenu()
        let bundle = Bundle.main.bundleURL
        let paths = [#"D:\notepad.exe"#, #"C:\Tools\work.exe"#, #"D:\Other\Work.exe"#]
        var saved = Dictionary(uniqueKeysWithValues: paths.map { ($0, bundle) })
        saved["NOTEPAD.EXE"] = bundle
        saved[#"C:\Program Files\Writer.exe"#] = bundle
        start.update(.apps("WorkPC", programs: saved))
        var selected: [StartMenu.Command] = []
        start.onSelect = { selected.append($0) }
        for title in paths + ["Writer", "Notepad"] {
            let item = try XCTUnwrap(start.menu.item(withTitle: title))
            start.menu.performActionForItem(at: start.menu.index(of: item))
        }
        XCTAssertEqual(start.menu.items.filter { $0.title == "Notepad" }.count, 1)
        XCTAssertEqual(selected, (paths + [#"C:\Program Files\Writer.exe"#, "notepad.exe"]).map { .launch($0) })
        // The Dock names them the same way.
        let dock = start.makeDockMenu(.apps("WorkPC", programs: saved))
        let titles = { (menu: NSMenu) in
            menu.items.compactMap { item -> String? in
                guard case .launch(_, "") = item.representedObject as? StartMenu.Command else { return nil }
                return item.title
            }
        }
        XCTAssertEqual(titles(dock), titles(start.menu))
        for path in paths { XCTAssertNotNil(dock.item(withTitle: path), path) }
    }

    func testInstalledAppsOpenFromASubmenuUntilTheSessionEnds() throws {
        _ = NSApplication.shared
        let start = StartMenu()
        var selected: [StartMenu.Command] = []
        start.onSelect = { selected.append($0) }
        let installed = [InstalledApp(name: "Notepad", id: "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"),
                         InstalledApp(name: "Teams", id: "MSTeams_8wekyb3d8bbwe!MSTeams")]
        start.update(.apps("WorkPC", installed: .init(installed)))
        XCTAssertNil(start.menu.item(withTitle: "All Apps…"))
        let all = try XCTUnwrap(start.menu.item(withTitle: "All Apps")?.submenu)
        XCTAssertEqual(all.items.map(\.title), ["Notepad", "Teams", "", "Open in File Explorer…"])
        for title in ["Notepad", "Teams", "Open in File Explorer…"] {
            all.performActionForItem(at: all.indexOfItem(withTitle: title))
        }
        let expected: [StartMenu.Command] = [
            .launch("notepad.exe"), .launch(#"shell:AppsFolder\MSTeams_8wekyb3d8bbwe!MSTeams"#),
            .launch("explorer.exe", arguments: "shell:AppsFolder"),
        ]
        XCTAssertEqual(selected, expected)
        // The submenu could still be open when the session ends.
        start.invalidate()
        all.performActionForItem(at: 0)
        XCTAssertEqual(selected, expected)
    }

    func testRemovedAppsStayAwayAndCanBeAddedAgain() throws {
        let bundle = Bundle.main.bundleURL
        let saved = ["writer.exe": bundle]
        let path = #"D:\Tools\Editor.exe"#
        var shortcuts = StartMenuShortcuts(saved: saved)
        shortcuts.add(path)
        shortcuts.remove(path.uppercased())
        XCTAssertFalse(shortcuts.entries.contains { $0.program == path }, "nothing would bring it back")
        shortcuts.remove("writer.exe")
        shortcuts.remove("calc.exe")

        var reopened = StartMenuShortcuts(saved: saved, preferences: shortcuts.preferences)
        XCTAssertEqual(reopened.visible.map(\.name), ["File Explorer", "Notepad", "Paint"])
        XCTAssertEqual(reopened.choices(open: [], installed: []).map(\.title), ["Removed"])
        reopened.add("CALC.EXE")
        XCTAssertEqual(reopened.visible.map(\.name), ["File Explorer", "Notepad", "Paint", "Calculator"])
    }

    func testSavingTheEditorKeepsWhatChangedInTheDockMeanwhile() {
        let old = StartMenuShortcuts(saved: [:])
        var dock = old, edited = old
        dock.add("teams", title: "Teams")
        dock.remove("calc.exe")
        edited.remove("mspaint.exe")
        edited.applyChanges(from: old, to: dock)
        XCTAssertEqual(edited.visible.map(\.name), ["File Explorer", "Notepad", "Teams"])
    }

    func testDockVisibilityChangesPreserveEditorOrderAndCaseInsensitiveRemovals() {
        let bundle = Bundle.main.bundleURL
        var old = StartMenuShortcuts(saved: ["writer.exe": bundle, "reader.exe": bundle])
        old.remove("calc.exe")
        old.add("manual.exe")
        var edited = old
        edited.move(fromOffsets: [1], toOffset: 0)
        edited.remove("writer.exe")
        edited.add("local.exe")

        var dock = StartMenuShortcuts(saved: ["WRITER.EXE": bundle, "reader.exe": bundle], preferences: old.preferences)
        dock.remove("manual.exe")
        dock.remove("reader.exe")
        dock.add("teams", title: "Teams")
        dock.add("calc.exe", title: "Restored")

        edited.applyChanges(from: old, to: dock)
        XCTAssertEqual(edited.visible.map(\.program), [
            "notepad.exe", "explorer.exe", "mspaint.exe", "local.exe", "teams", "calc.exe",
        ])
        XCTAssertEqual(edited.visible.last?.title, "Restored")
        XCTAssertEqual(edited.entries.filter(\.hidden).map(\.program), ["reader.exe", "writer.exe"])
    }

    func testSavingTheEditorKeepsANewLauncherRemovedInTheDockMeanwhile() {
        let saved = ["writer.exe": Bundle.main.bundleURL, "editor.exe": Bundle.main.bundleURL]
        let old = StartMenuShortcuts(saved: [:])
        var dock = StartMenuShortcuts(saved: saved), edited = old
        dock.remove("writer.exe")
        edited.remove("calc.exe")
        edited.applyChanges(from: old, to: dock)
        let reopened = StartMenuShortcuts(saved: saved, preferences: edited.preferences)
        XCTAssertEqual(reopened.visible.map(\.name), ["File Explorer", "Notepad", "Paint", "Editor"])
        XCTAssertFalse(reopened.entries.contains(where: \.addedManually), "a launcher goes when its file does")
    }

    func testRemovedAppsStayAwayWhenTheyGetALauncherMeanwhile() {
        let saved = ["writer.exe": Bundle.main.bundleURL]
        var old = StartMenuShortcuts(saved: [:])
        old.add("writer.exe")
        old.add("editor.exe")
        let live = StartMenuShortcuts(saved: saved, preferences: old.preferences)
        var inEditor = old
        inEditor.remove("writer.exe")
        inEditor.remove("editor.exe")
        inEditor.applyChanges(from: old, to: live)
        var dock = live, inDock = old
        dock.remove("writer.exe")
        inDock.applyChanges(from: old, to: dock)
        XCTAssertFalse(StartMenuShortcuts(saved: saved, preferences: inEditor.preferences).shows("writer.exe"))
        XCTAssertFalse(StartMenuShortcuts(saved: saved, preferences: inDock.preferences).shows("writer.exe"))
        XCTAssertFalse(inEditor.entries.contains { $0.program == "editor.exe" }, "nothing would bring it back")
        XCTAssertTrue(inDock.shows("editor.exe"))
    }

    func testALauncherAddedByNameKeepsIt() throws {
        let program = #"C:\Tools\Editor.exe"#
        let saved = [program: Bundle.main.bundleURL]
        var shortcuts = StartMenuShortcuts(saved: saved)
        XCTAssertEqual(shortcuts.visible.last?.name, "Editor")
        shortcuts.remove(program)
        shortcuts.add(program, title: "Contoso Editor")
        let data = try PropertyListEncoder().encode(shortcuts.preferences)
        let entries = try PropertyListDecoder().decode([StartMenuShortcuts.Entry].self, from: data)
        XCTAssertEqual(StartMenuShortcuts(saved: saved, preferences: entries).visible.last?.name, "Contoso Editor")
        XCTAssertFalse(StartMenuShortcuts(saved: [:], preferences: entries).shows(program), "the launcher is gone")
    }

    func testMovingAppsSkipsTheRemovedOnes() {
        var shortcuts = StartMenuShortcuts(saved: [:])
        shortcuts.remove("calc.exe")
        shortcuts.move(fromOffsets: [2], toOffset: 1)
        XCTAssertEqual(shortcuts.visible.map(\.name), ["File Explorer", "Paint", "Notepad"])
        shortcuts.move(fromOffsets: [0], toOffset: 3)
        XCTAssertEqual(shortcuts.visible.map(\.name), ["Paint", "Notepad", "File Explorer"])
        XCTAssertFalse(shortcuts.shows("calc.exe"))
    }

    func testAppsAddedByNameKeepItAndDoNotShowTheirID() throws {
        let teams = InstalledApp(name: "Microsoft Teams", id: "MSTeams_8wekyb3d8bbwe!MSTeams")
        var shortcuts = StartMenuShortcuts(saved: [:])
        shortcuts.add(teams.program, title: teams.name)
        let saved = try PropertyListEncoder().encode(shortcuts.preferences)
        let reopened = StartMenuShortcuts(saved: [:], preferences: try PropertyListDecoder().decode([StartMenuShortcuts.Entry].self, from: saved))
        let entry = try XCTUnwrap(reopened.visible.last)
        XCTAssertEqual(entry.name, "Microsoft Teams")
        XCTAssertNil(entry.path)
        XCTAssertTrue(reopened.shows(teams.program.lowercased()))
    }

    func testListsSavedByEarlierVersionsStillLoad() throws {
        struct Old: Encodable { var program: String, hidden: Bool, addedManually: Bool }
        let old = [Old(program: "calc.exe", hidden: true, addedManually: false),
                   Old(program: #"D:\Editor.exe"#, hidden: false, addedManually: true)]
        let entries = try PropertyListDecoder().decode([StartMenuShortcuts.Entry].self, from: PropertyListEncoder().encode(old))
        XCTAssertEqual(StartMenuShortcuts(saved: [:], preferences: entries).visible.map(\.name),
                       ["Editor", "File Explorer", "Notepad", "Paint"])
    }

    func testPickerFindsAppsByNameAndListsEachOnce() {
        let teams = StartMenuShortcuts.Choice(program: "teams", name: "Microsoft Teams")
        let edge = StartMenuShortcuts.Choice(program: "edge", name: "Microsoft Edge")
        let calculator = StartMenuShortcuts.Choice(program: "calc.exe", name: "Calculator")
        var shortcuts = StartMenuShortcuts(saved: [:])
        shortcuts.remove("calc.exe")
        shortcuts.remove("mspaint.exe")
        func names(_ search: String = "") -> [String] {
            shortcuts.choices(open: [teams], installed: [calculator, edge, teams], search: search)
                .flatMap { [$0.title] + $0.choices.map(\.name) }
        }
        XCTAssertEqual(names(), ["Open Now", "Microsoft Teams", "Installed", "Calculator", "Microsoft Edge", "Removed", "Paint"])
        XCTAssertEqual(names(" edge "), ["Installed", "Microsoft Edge"])
        XCTAssertEqual(names("teams"), ["Open Now", "Microsoft Teams"])
        XCTAssertEqual(names("nothing"), [])
        // A running app can go by another name than the installed one.
        let writer = StartMenuShortcuts.Choice(program: "W.EXE", name: "Writer")
        let office = StartMenuShortcuts.Choice(program: "w.exe", name: "Acme Office")
        XCTAssertEqual(shortcuts.choices(open: [writer], installed: [office], search: "acme").map(\.choices), [[office]])
    }

    func testBuiltInIDsReuseTheExecutableEvenBeforeTheCatalogArrives() throws {
        for (id, program) in InstalledApp.builtInPrograms {
            let app = InstalledApp(name: "Localized name", id: id)
            var shortcuts = StartMenuShortcuts(saved: [:])
            for input in [id.uppercased(), #"shell:AppsFolder\"# + id] {
                let existing = try XCTUnwrap(StartMenuShortcuts.Choice.exactProgram(input, in: []))
                XCTAssertTrue(shortcuts.shows(existing.program))
                shortcuts.remove(program)
                let matches = shortcuts.choices(open: [], installed: [app.choice], search: input).flatMap(\.choices)
                XCTAssertEqual(matches, [app.choice])
                let choice = try XCTUnwrap(StartMenuShortcuts.Choice.exactProgram(input, in: matches))
                let index = try XCTUnwrap(shortcuts.add(choice.program, title: choice.name))
                XCTAssertEqual(WindowsLaunch(shortcuts.entries[index].program), .executable(program))
                XCTAssertEqual(shortcuts.visible.count, shortcuts.standard.count)
            }
        }
    }

    func testExactAppIDKeepsTheWindowsLaunchCommand() throws {
        let teams = InstalledApp(name: "Teams", id: "MSTeams_8wekyb3d8bbwe!MSTeams")
        let other = InstalledApp(name: "Teams", id: teams.id + "Preview")
        var shortcuts = StartMenuShortcuts(saved: [:])
        for input in [teams.id.lowercased(), teams.program] {
            let matches = shortcuts.choices(open: [], installed: [other.choice, teams.choice], search: input).flatMap(\.choices)
            let choice = try XCTUnwrap(StartMenuShortcuts.Choice.exactProgram(input, in: matches))
            let index = try XCTUnwrap(shortcuts.add(choice.program, title: choice.name))
            XCTAssertEqual(WindowsLaunch(shortcuts.entries[index].program), .appID(teams.id))
            XCTAssertEqual(shortcuts.entries[index].name, teams.name)
        }
        XCTAssertEqual(shortcuts.visible.filter(\.addedManually).count, 1)
        XCTAssertNil(StartMenuShortcuts.Choice.exactProgram("MSTeams", in: [teams.choice]))
    }

    func testPastedPathsDistinguishAppsWithTheSameName() throws {
        let apps = [#"C:\Program Files\Writer.exe"#, #"D:\Work\Writer.exe"#].map { InstalledApp(name: "Editor", id: $0) }
        let start = StartMenu()
        start.update(.apps("work", installed: .init(apps)))
        let menu = try XCTUnwrap(start.menu.item(withTitle: "All Apps")?.submenu)
        for (index, app) in apps.enumerated() {
            let item = try XCTUnwrap(menu.item(at: index))
            XCTAssertTrue(item.title.contains(app.id))
            XCTAssertEqual(item.representedObject as? StartMenu.Command, .launch(app.id))
        }
        let pasted = " \"\(apps[0].id)\"\r\n"
        XCTAssertEqual(WindowsLaunch.typedProgram(pasted), apps[0].id)
        XCTAssertNil(WindowsLaunch.typedProgram(apps.map(\.id).joined(separator: "\r\n")))
        let matches = StartMenuShortcuts(saved: [:]).choices(open: [], installed: apps.map(\.choice), search: pasted)
        XCTAssertEqual(matches.flatMap(\.choices), [apps[0].choice])
    }
}
