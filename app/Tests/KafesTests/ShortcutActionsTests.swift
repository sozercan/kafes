import XCTest

@testable import Kafes

final class ShortcutActionsTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "dev.kafes.tests.shortcuts.\(UUID().uuidString)"

    override func setUpWithError() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testCatalogScansLaunchersOncePerQuery() throws {
        final class CountingDefaults: UserDefaults {
            var scans = 0
            override func dictionaryRepresentation() -> [String: Any] {
                scans += 1
                return super.dictionaryRepresentation()
            }
        }
        let preferences = try XCTUnwrap(CountingDefaults(suiteName: suite))
        XCTAssertTrue(ShortcutApp.all(in: preferences).isEmpty)
        XCTAssertEqual(preferences.scans, 0)
        let pcs = (0..<500).map { ["host": "pc-\($0)", "username": "me"] }
        preferences.set(pcs, forKey: "savedPCs")
        let apps = ShortcutApp.all(in: preferences)
        XCTAssertEqual(apps.count, pcs.count * StartMenuShortcuts.builtIns.count)
        XCTAssertEqual(preferences.scans, 1)
    }

    func testResolutionReadsOnlyRequestedMenusInCatalogOrder() throws {
        final class CountingDefaults: UserDefaults {
            var menus: [String] = []
            override func data(forKey key: String) -> Data? {
                if key.hasPrefix("startMenu.") { menus.append(key) }
                return super.data(forKey: key)
            }
        }
        let preferences = try XCTUnwrap(CountingDefaults(suiteName: suite))
        let pcs = ["one", "two", "three"].map { SavedPC(host: $0, username: "me", domain: "") }
        preferences.set(pcs.map { ["host": $0.host, "username": $0.username] }, forKey: "savedPCs")
        let hidden = StartMenuShortcuts.Entry(program: "notepad.exe", hidden: true)
        preferences.set(try PropertyListEncoder().encode([hidden]), forKey: pcs[0].preferenceKey("startMenu"))

        let ids = [
            "me@three\ncalc.exe", "me@one\nexplorer.exe", "me@one\nnotepad.exe",
            "me@one\nnotepad.exe", "me@one\nCALC.EXE", "me@one\nmspaint",
        ]
        let apps = ShortcutApp.resolve(ids, in: preferences)
        XCTAssertEqual(apps.map(\.id), ["me@one\nnotepad.exe", "me@one\nexplorer.exe", "me@three\ncalc.exe"])
        XCTAssertEqual(preferences.menus, [pcs[0].preferenceKey("startMenu"), pcs[2].preferenceKey("startMenu")])
    }

    func testCatalogKeepsAccountOrderAndRefreshesLaunchers() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        func save(_ name: String, _ target: ProgramLaunchers.Target) throws {
            let bundle = folder.appendingPathComponent(name + ".app")
            let contents = bundle.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            try Data().write(to: contents.appendingPathComponent("Info.plist"))
            defaults.set(try PropertyListEncoder().encode(target), forKey: "launcher." + bundle.path)
        }
        let account = ["host": "work", "username": "me", "domain": "CORP"]
        let other = ["host": "work", "username": #"CORP\me"#, "domain": ""]
        defaults.set([account, other, account], forKey: "savedPCs")
        let editor = ProgramLaunchers.Target(host: "WORK", username: "ME", domain: "corp", program: "editor.exe")
        try save("Editor", editor)
        try save("Copy", editor)
        try save("Shared", .init(host: "", username: "", domain: "", program: "shared.exe"))
        try save("Forgotten", .init(host: "old", username: "me", domain: "CORP", program: "old.exe"))

        func commands() -> [String] { ShortcutApp.all(in: defaults).filter { $0.entry.builtIn == nil }.map(\.command) }
        XCTAssertEqual(commands(), ["editor.exe", "shared.exe", "shared.exe", "editor.exe", "shared.exe"])
        let ids = ["editor.exe", "shared.exe", "new.exe"].map { #"corp\me@work"# + "\n" + $0 }
        XCTAssertEqual(ShortcutApp.resolve(ids, in: defaults).map(\.command), commands())
        try FileManager.default.removeItem(at: folder.appendingPathComponent("Shared.app/Contents/Info.plist"))
        try save("New", .init(host: "work", username: #"corp\me"#, domain: "", program: "new.exe"))
        XCTAssertEqual(commands(), ["editor.exe", "new.exe", "editor.exe"])
        XCTAssertEqual(ShortcutApp.resolve(ids, in: defaults).map(\.command), commands())
    }

    func testActionsOfferTheProgramsOfEverySavedPC() throws {
        XCTAssertTrue(ShortcutPC.all(in: defaults).isEmpty)
        XCTAssertTrue(ShortcutApp.all(in: defaults).isEmpty)
        let home = SavedPC(host: "home", username: "me", domain: "")
        let work = SavedPC(host: "Work", username: "me", domain: "CORP")
        home.save(in: defaults)
        work.save(in: defaults)
        XCTAssertEqual(ShortcutPC.all(in: defaults).map(\.id), ["me@home", #"corp\me@work"#])

        var shortcuts = StartMenuShortcuts(for: work, defaults: defaults)
        XCTAssertNotNil(shortcuts.add(#"C:\Tools\Editor.exe"#))
        let notepad = try XCTUnwrap(shortcuts.entries.firstIndex { $0.program == "notepad.exe" })
        shortcuts.entries[notepad].hidden = true
        shortcuts.save(for: ConnectionSettings(
            host: "work", username: "me", password: "", domain: "corp", commandAsControl: true, insecure: false
        ), defaults: defaults)

        let apps = ShortcutApp.all(in: defaults)
        XCTAssertEqual(Set(apps.map(\.id)).count, apps.count)
        XCTAssertEqual(apps.filter { $0.pc == home }.map(\.entry.program), StartMenuShortcuts.builtIns.map(\.program))
        let editor = try XCTUnwrap(apps.first { $0.entry.program == #"C:\Tools\Editor.exe"# })
        XCTAssertEqual(editor.pc, work)
        XCTAssertEqual(editor.detail, #"CORP\me@Work · C:\Tools\Editor.exe"#, "Another Editor.exe has the same name")
        // A shortcut that opens it keeps working, but no new one is suggested.
        XCTAssertEqual(apps.filter { !$0.entry.shown }.map(\.id), [#"corp\me@work"# + "\nnotepad.exe"])
    }

    func testOnlyTheSameSessionCanBeUsed() {
        var session = ConnectionSettings(
            host: "PC", username: "me", password: "", domain: "corp", commandAsControl: true, insecure: false
        )
        let pc = SavedPC(host: "pc", username: "Me", domain: "CORP")
        XCTAssertNoThrow(try session.checkShortcut(to: pc, opensApp: true))
        for other in [
            SavedPC(host: "other", username: "me", domain: "corp"), SavedPC(host: "pc", username: "you", domain: "corp"),
            SavedPC(host: "pc", username: "me", domain: ""),
        ] {
            XCTAssertThrowsError(try session.checkShortcut(to: other, opensApp: false))
            XCTAssertThrowsError(try session.checkShortcut(to: other, opensApp: true))
        }
        session.mode = .desktop
        XCTAssertNoThrow(try session.checkShortcut(to: pc, opensApp: false))
        XCTAssertThrowsError(try session.checkShortcut(to: pc, opensApp: true))
        session.mode = .apps
        session.insecure = true
        XCTAssertThrowsError(try session.checkShortcut(to: pc, opensApp: true), "The mock host is no saved PC")
    }

    func testAnAppWaitsForThePasswordOfItsPC() throws {
        let pc = SavedPC(host: "pc", username: "me", domain: "")
        pc.save(in: defaults)
        let controller = ConnectWindowController(defaults: defaults, keychain: .init(
            rename: { _, _ in errSecItemNotFound }, remove: { _ in errSecSuccess }, read: { _ in nil }, save: { _, _ in true }
        ))
        defer { controller.close() }
        var attempts = 0
        controller.onConnect = { _ in attempts += 1 }
        let earlier = ProgramLaunchers.Target(host: "other", username: "you", domain: "", program: "calc.exe")
        controller.prepareLaunchers([earlier])
        let target = ProgramLaunchers.Target(host: "pc", username: "me", domain: "", program: "notepad.exe")
        controller.show(status: "Asking for the microphone…", busy: true)
        XCTAssertFalse(controller.connect(to: pc, launching: target), "The shortcut has to say that it did nothing")
        XCTAssertEqual(controller.pendingLauncher, earlier)
        controller.show(status: "")
        XCTAssertTrue(controller.connect(to: pc, launching: target))
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(controller.pendingLauncher, target)
        XCTAssertEqual(controller.takeLaunchers(for: ConnectionSettings(
            host: "pc", username: "me", password: "typed", domain: "", commandAsControl: true, insecure: false
        )), [target])
    }
}
