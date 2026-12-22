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
        session.fullDesktop = true
        XCTAssertNoThrow(try session.checkShortcut(to: pc, opensApp: false))
        XCTAssertThrowsError(try session.checkShortcut(to: pc, opensApp: true))
        session.fullDesktop = false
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
