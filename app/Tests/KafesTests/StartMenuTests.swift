import AppKit
import XCTest

@testable import Kafes

final class StartMenuTests: XCTestCase {
    func testReuseEndsWhenShortcutsBundlesOrSessionChange() throws {
        _ = NSApplication.shared
        let start = StartMenu()
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bundle) }
        let saved = ["writer.exe": bundle]
        func open() throws -> NSMenuItem {
            start.update(.connected, host: "WorkPC", programs: saved)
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
        start.update(.connected, host: "WorkPC", programs: saved, preferences: [.init(program: "writer.exe", hidden: true)])
        XCTAssertNil(start.menu.item(withTitle: "Writer"))
        _ = try open()
        start.update(.connected, host: "WorkPC")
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

        start.update(.connected, host: "WorkPC")
        XCTAssertEqual(start.menu.items.first?.title, "Connected to WorkPC")
        for item in start.menu.items where item.action != nil {
            XCTAssertNotNil(item.image, item.title)
        }
        try choose("File Explorer")
        try choose("All Apps…")
        try choose("Run Program…")
        try choose("Customize Start Menu…")
        try choose("Use Single Window")
        try choose("Switch to Windows Desktop")
        try choose("Disconnect")
        XCTAssertEqual(selected, [
            .launch("explorer.exe"), .launch("explorer.exe", arguments: "shell:AppsFolder"),
            .runProgram, .customize, .toggleWindowMode, .toggleDesktop, .disconnect,
        ])

        let previous = try XCTUnwrap(start.menu.item(withTitle: "Paint"))
        start.invalidate()
        selected.removeAll()
        for state in [ConnectionState.reconnecting, .connecting, .disconnected] {
            start.update(state, host: "WorkPC")
            XCTAssertNil(start.menu.item(withTitle: "All Apps…"))
            XCTAssertNil(start.menu.item(withTitle: "Run Program…"))
            XCTAssertNil(start.menu.item(withTitle: "Customize Start Menu…"))
            XCTAssertNil(start.menu.item(withTitle: "Use Single Window"))
            XCTAssertNil(start.menu.item(withTitle: "Use Separate Windows"))
            XCTAssertNil(start.menu.item(withTitle: "Paint"))
            XCTAssertNil(start.menu.item(withTitle: "Switch to Windows Desktop"))
        }
        try choose("Connect to Windows…")
        start.update(.connected, host: "HomePC")
        NSApp.sendAction(try XCTUnwrap(previous.action), to: previous.target, from: previous)
        XCTAssertEqual(selected, [.connect])
    }

    func testDesktopOffersOnlySessionCommandsAndSwitchingBack() throws {
        _ = NSApplication.shared
        let start = StartMenu()
        var selected: [StartMenu.Command] = []
        start.onSelect = { selected.append($0) }
        start.update(.connected, host: "WorkPC", windowMode: .single)
        let enter = try XCTUnwrap(start.menu.item(withTitle: "Switch to Windows Desktop"))
        start.menu.performActionForItem(at: start.menu.index(of: enter))
        start.update(.connected, host: "WorkPC", windowMode: .desktop)
        XCTAssertEqual(start.menu.items.filter { $0.isEnabled }.map(\.title),
                       ["Switch to Windows Apps", "Disconnect", "Quit Kafes"])
        let exit = try XCTUnwrap(start.menu.item(withTitle: "Switch to Windows Apps"))
        start.menu.performActionForItem(at: start.menu.index(of: exit))
        XCTAssertEqual(selected, [.toggleDesktop, .toggleDesktop])
        start.update(.reconnecting, host: "WorkPC", windowMode: .desktop)
        XCTAssertNil(start.menu.item(withTitle: "Switch to Windows Apps"))
        XCTAssertNil(start.menu.item(withTitle: "Use Separate Windows"))
    }

    func testWindowModeToggleAllowsSeparatingWhileReconnecting() throws {
        _ = NSApplication.shared
        let start = StartMenu()
        var selected: [StartMenu.Command] = []
        start.onSelect = { selected.append($0) }
        start.update(.connected, host: "WorkPC")
        let enter = try XCTUnwrap(start.menu.item(withTitle: "Use Single Window"))
        for state in [ConnectionState.connected, .reconnecting] {
            start.update(state, host: "WorkPC", windowMode: .single)
            XCTAssertNil(start.menu.item(withTitle: "Use Single Window"))
            let exit = try XCTUnwrap(start.menu.item(withTitle: "Use Separate Windows"))
            XCTAssertNotNil(exit.image)
            XCTAssertTrue(exit.isEnabled)
            start.menu.performActionForItem(at: start.menu.index(of: exit))
        }
        NSApp.sendAction(try XCTUnwrap(enter.action), to: enter.target, from: enter)
        XCTAssertEqual(selected, [.toggleWindowMode, .toggleWindowMode])
        start.update(.connected, host: "WorkPC", windowMode: .transitioning)
        XCTAssertFalse(try XCTUnwrap(start.menu.item(withTitle: "Use Separate Windows")).isEnabled)
        start.update(.connected, host: "WorkPC")
        XCTAssertTrue(try XCTUnwrap(start.menu.item(withTitle: "Use Single Window")).isEnabled)
    }

    func testStartGroupsAppsBeforeCommandsAndKeepsStatusVisible() throws {
        _ = NSApplication.shared
        let start = StartMenu()
        let host = String(repeating: "long-pc-name.", count: 8)
        start.update(.connected, host: host)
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
        start.update(.connected, host: host, preferences: hidden)
        XCTAssertEqual(menu.items.compactMap { $0.action == nil ? nil : $0.title }, [
            "All Apps…", "Run Program…", "Customize Start Menu…", "Use Single Window",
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
        let saved = StartMenuShortcuts.load(for: same, defaults: reopened)
        XCTAssertEqual(saved, shortcuts.entries)
        let changes: [(WritableKeyPath<ConnectionSettings, String>, String)] = [
            (\.host, "PC"), (\.username, "another"), (\.domain, ""),
        ]
        for (field, value) in changes {
            var other = session
            other[keyPath: field] = value
            XCTAssertTrue(StartMenuShortcuts.load(for: other, defaults: reopened).isEmpty)
        }
        var mock = session
        mock.insecure = true
        XCTAssertTrue(StartMenuShortcuts.load(for: mock, defaults: reopened).isEmpty)
        let start = StartMenu()
        start.update(.connected, host: session.host, preferences: saved)
        let programs = start.menu.items.compactMap { item -> String? in
            guard case .launch(let program, "") = item.representedObject as? StartMenu.Command else { return nil }
            return program
        }
        XCTAssertEqual(programs, [path, "notepad.exe", "mspaint.exe", "explorer.exe"])
        shortcuts.entries = shortcuts.standard
        shortcuts.save(for: session, defaults: defaults)
        XCTAssertTrue(StartMenuShortcuts.load(for: session, defaults: defaults).isEmpty)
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
        start.update(.connected, host: "WorkPC", programs: saved)
        var selected: [StartMenu.Command] = []
        start.onSelect = { selected.append($0) }
        for title in paths + ["Writer", "Notepad"] {
            let item = try XCTUnwrap(start.menu.item(withTitle: title))
            start.menu.performActionForItem(at: start.menu.index(of: item))
        }
        XCTAssertEqual(start.menu.items.filter { $0.title == "Notepad" }.count, 1)
        XCTAssertEqual(selected, (paths + [#"C:\Program Files\Writer.exe"#, "notepad.exe"]).map { .launch($0) })
    }
}
