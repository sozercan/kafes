import AppKit
import XCTest

@testable import Kafes

final class StartMenuTests: XCTestCase {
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
        try choose("Disconnect")
        XCTAssertEqual(selected, [
            .launch("explorer.exe"), .launch("explorer.exe", arguments: "shell:AppsFolder"),
            .runProgram, .disconnect,
        ])

        let previous = try XCTUnwrap(start.menu.item(withTitle: "Paint"))
        start.invalidate()
        selected.removeAll()
        for state in [ConnectionState.reconnecting, .connecting, .disconnected] {
            start.update(state, host: "WorkPC")
            XCTAssertNil(start.menu.item(withTitle: "All Apps…"))
            XCTAssertNil(start.menu.item(withTitle: "Run Program…"))
            XCTAssertNil(start.menu.item(withTitle: "Paint"))
        }
        try choose("Connect to Windows…")
        start.update(.connected, host: "HomePC")
        NSApp.sendAction(try XCTUnwrap(previous.action), to: previous.target, from: previous)
        XCTAssertEqual(selected, [.connect])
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
