import Foundation
import XCTest

@testable import Kafes

final class ProgramLauncherTests: XCTestCase {
    private let suite = "KafesTest-\(UUID().uuidString)"
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var proxyRoot: URL { root.appendingPathComponent("Apps") }
    private var preferences: UserDefaults!
    private var launchers: ProgramLaunchers!
    private var settings = ConnectionSettings(
        host: "WorkPC:3391", username: "me", password: "not-saved-here", domain: "Work",
        commandAsControl: true, insecure: false
    )
    private let paint = #"C:\Program Files\Paint.exe"#

    override func setUpWithError() throws {
        preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let executable = root.appendingPathComponent("Kafes")
        try Data().write(to: executable)
        launchers = ProgramLaunchers(defaults: preferences, root: root, proxyRoot: proxyRoot, executable: executable.path)
    }

    override func tearDownWithError() throws {
        preferences?.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: root)
    }

    func testConfirmedLaunchIsAvailableAfterRestartAndBoundToItsSession() throws {
        launchers.requested(paint)
        try launchers.completed(paint, ok: true, settings: settings)
        let bundle = try XCTUnwrap(launchers.bundle(for: "paint.exe"))
        XCTAssertTrue(bundle.bundleID.hasPrefix(DockAppBundle.launcherPrefix))
        XCTAssertEqual(bundle.name, "Paint")
        let document = bundle.url.appendingPathComponent("Contents/Info.plist")
        XCTAssertTrue(FileManager.default.fileExists(atPath: document.path))
        let saved = try XCTUnwrap(UserDefaults(suiteName: suite))
        let target = try XCTUnwrap(ProgramLaunchers.target(for: document, defaults: saved))
        XCTAssertEqual(target.program, paint)
        settings.host = "workpc:3391"
        XCTAssertTrue(target.matches(settings.persistentPC))
        settings.host = "WorkPC"
        XCTAssertFalse(target.matches(settings.persistentPC))
        settings.host = target.host
        settings.domain = "Other"
        XCTAssertFalse(target.matches(settings.persistentPC))
        settings.domain = target.domain
        settings.username = "someone"
        XCTAssertFalse(target.matches(settings.persistentPC))

        // An identical file elsewhere has no local launch record.
        let copy = root.appendingPathComponent("Other.app")
        try FileManager.default.copyItem(at: bundle.url, to: copy)
        XCTAssertNil(ProgramLaunchers.target(for: copy.appendingPathComponent("Contents/Info.plist"), defaults: saved))
    }

    func testOnlySuccessfulLocalRequestsProduceLaunchers() throws {
        launchers.requested(paint)
        try launchers.completed("other.exe", ok: true, settings: settings)
        try launchers.completed(paint, ok: false, settings: settings)
        try launchers.completed(paint, ok: true, settings: settings)
        settings.insecure = true
        launchers.requested("mock.exe")
        try launchers.completed("mock.exe", ok: true, settings: settings)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Kafes"])
    }

    func testAllAppsCannotConfirmASeparateExplorerLauncher() throws {
        launchers.requested("explorer.exe", arguments: "shell:AppsFolder")
        launchers.requested("explorer.exe")
        try launchers.completed("explorer.exe", ok: true, settings: settings)
        XCTAssertNil(launchers.bundle(for: "explorer.exe"))
        try launchers.completed("explorer.exe", ok: true, settings: settings)
        XCTAssertNotNil(launchers.bundle(for: "explorer.exe"))
    }

    func testALostLaunchCannotTakeTheResultOfALaterOne() throws {
        launchers.requested("explorer.exe", arguments: "shell:AppsFolder")
        launchers.connectionLost()
        launchers.requested("explorer.exe")
        try launchers.completed("explorer.exe", ok: true, settings: settings)
        XCTAssertNotNil(launchers.bundle(for: "explorer.exe"))

        launchers.requested(paint)
        launchers.connectionLost()
        launchers.requested(paint, arguments: "a.png")
        try launchers.completed(paint, ok: true, settings: settings)
        XCTAssertNil(launchers.bundle(for: paint))
    }

    func testStartMenuListsOnlyExistingLaunchersForThisAccount() throws {
        launchers.requested(paint)
        try launchers.completed(paint, ok: true, settings: settings)
        let bundle = try XCTUnwrap(launchers.bundle(for: paint))
        func saved(_ session: ConnectionSettings) -> [String: URL] {
            ProgramLaunchers.savedPrograms(for: session.persistentPC, defaults: preferences)
        }
        XCTAssertEqual(saved(settings)[paint]?.path, bundle.url.resolvingSymlinksInPath().path)
        var other = settings
        other.username = "different"
        XCTAssertTrue(saved(other).isEmpty)
        other = settings
        other.host = "WorkPC"
        XCTAssertTrue(saved(other).isEmpty)
        other = settings
        other.domain = ""
        XCTAssertTrue(saved(other).isEmpty)
        other = settings
        other.insecure = true
        XCTAssertTrue(saved(other).isEmpty)
        try FileManager.default.removeItem(at: bundle.url)
        XCTAssertTrue(saved(settings).isEmpty)
    }

    func testAccountChangeCreatesAnotherLauncherAndRebuildRefreshesTheOriginal() throws {
        launchers.requested(paint)
        try launchers.completed(paint, ok: true, settings: settings)
        let original = try XCTUnwrap(launchers.bundle(for: paint))
        let updated = root.appendingPathComponent("new-kafes")
        let bytes = Data("new version".utf8)
        try bytes.write(to: updated)
        var restarted = ProgramLaunchers(defaults: preferences, root: root, proxyRoot: proxyRoot, executable: updated.path)
        restarted.requested(paint)
        try restarted.completed(paint, ok: true, settings: settings)
        let refreshed = try XCTUnwrap(restarted.bundle(for: paint))
        XCTAssertEqual(refreshed.url.resolvingSymlinksInPath(), original.url.resolvingSymlinksInPath())
        XCTAssertEqual(try Data(contentsOf: refreshed.url.appendingPathComponent("Contents/MacOS/Kafes")), bytes)

        settings.username = "someone-else"
        restarted.requested(paint)
        try restarted.completed(paint, ok: true, settings: settings)
        let other = try XCTUnwrap(restarted.bundle(for: paint))
        XCTAssertNotEqual(other.bundleID, original.bundleID)
    }

    func testLaunchersCompareEachAccountFieldAndKeepUnassignedFilesPortable() {
        let pc = SavedPC(host: "office", username: "user", domain: "team")
        let other = ProgramLaunchers.Target(host: pc.host, username: #"team\user"#, domain: "", program: "a.exe")
        XCTAssertFalse(other.matches(pc))
        XCTAssertFalse(other.matches(nil))
        XCTAssertTrue(ProgramLaunchers.Target.defaultProgram(for: []).matches(nil))
    }

    func testBatchKeepsAllMatchingLaunchersInOrderAndSeparatesOtherAccounts() throws {
        func document(_ program: String, _ session: ConnectionSettings) throws -> URL {
            launchers.requested(program)
            try launchers.completed(program, ok: true, settings: session)
            let bundle = try XCTUnwrap(launchers.bundle(for: program))
            return bundle.url.appendingPathComponent("Contents/Info.plist")
        }
        var other = settings
        other.domain = "Other"
        let documents = try [
            root.appendingPathComponent("Unknown.app/Contents/Info.plist"),
            document("one.exe", settings),
            document("two.exe", other),
            document("three.exe", settings),
        ]
        let disconnected = ProgramLaunchers.batch(for: documents, session: nil, defaults: preferences)
        XCTAssertEqual(disconnected.matching.map(\.program), ["one.exe", "three.exe"])
        XCTAssertEqual(disconnected.other.map(\.program), ["two.exe"])
        // The next event starts with another account, followed by a matching request.
        let next = ProgramLaunchers.batch(
            for: Array(documents.suffix(2)), session: nil, pending: disconnected.matching.first, defaults: preferences
        )
        XCTAssertEqual(next.matching.map(\.program), ["three.exe"])
        XCTAssertEqual(next.other.map(\.program), ["two.exe"])
        let connected = ProgramLaunchers.batch(for: documents, session: other, defaults: preferences)
        XCTAssertEqual(connected.matching.map(\.program), ["two.exe"])
        XCTAssertEqual(connected.other.map(\.program), ["one.exe", "three.exe"])
        other.insecure = true
        XCTAssertTrue(ProgramLaunchers.batch(for: documents, session: other, defaults: preferences).matching.isEmpty)
    }

    func testFilesBelongToTheLauncherTheyCameWithOrTheWindowsDefault() throws {
        launchers.requested(paint)
        try launchers.completed(paint, ok: true, settings: settings)
        let launcher = try XCTUnwrap(launchers.bundle(for: paint)).document
        let picture = root.appendingPathComponent("Photo.png")
        let dropped = ProgramLaunchers.batch(for: [launcher, picture], session: settings, defaults: preferences)
        XCTAssertEqual(dropped.matching.map(\.program), [paint])
        XCTAssertEqual(dropped.matching.first?.files, [picture])
        XCTAssertTrue(dropped.other.isEmpty)

        // Kafes' own Dock icon names no program. Any PC may open the file.
        for session in [nil, settings] {
            let opened = ProgramLaunchers.batch(for: [picture], session: session, defaults: preferences)
            XCTAssertEqual(opened.matching, [.defaultProgram(for: [picture])])
        }
        // A pending launcher still decides the account.
        let other = ProgramLaunchers.Target(host: "elsewhere", username: "me", domain: "", program: "a.exe")
        let waiting = ProgramLaunchers.batch(for: [picture], session: nil, pending: other, defaults: preferences)
        XCTAssertEqual(waiting.matching.count, 1)

        // The saved record never keeps a file, and an unknown Dock app is not a document.
        XCTAssertEqual(ProgramLaunchers.target(for: launcher, defaults: preferences)?.files, [])
        let unknown = root.appendingPathComponent("Gone.app/Contents/Info.plist")
        XCTAssertTrue(ProgramLaunchers.batch(for: [unknown], session: settings, defaults: preferences).matching.isEmpty)
        // Its account is not known either, so its files must not go to whichever PC is connected.
        for (launchers, programs) in [([unknown], []), ([unknown, launcher], [paint]), ([launcher, launcher], [paint, paint])] {
            let lost = ProgramLaunchers.batch(for: launchers + [picture], session: settings, defaults: preferences)
            XCTAssertEqual(lost.matching.map(\.program), programs)
            XCTAssertTrue(lost.matching.allSatisfy(\.files.isEmpty))
            XCTAssertEqual(lost.unclaimed, [picture])
        }
        XCTAssertTrue(dropped.unclaimed.isEmpty)
        let plist = root.appendingPathComponent("project/Contents/Info.plist")
        XCTAssertEqual(ProgramLaunchers.batch(for: [plist], session: settings, defaults: preferences).matching,
                       [.defaultProgram(for: [plist])])
    }

    func testLaunchersTakeTheFilesTheirProgramOpens() throws {
        func types(_ program: String) throws -> [String]? {
            launchers.requested(program)
            try launchers.completed(program, ok: true, settings: settings)
            let info = NSDictionary(contentsOf: try XCTUnwrap(launchers.bundle(for: program)).document)
            let documents = info?["CFBundleDocumentTypes"] as? [[String: Any]]
            XCTAssertNotEqual(documents?.first?["LSHandlerRank"] as? String, "Owner")
            return documents?.first?["LSItemContentTypes"] as? [String]
        }
        XCTAssertEqual(try types("notepad.exe"), ["public.text", "public.data"])
        XCTAssertEqual(try types(#"C:\Program Files\Microsoft Office\EXCEL.EXE"#)?.last, "public.data")
        XCTAssertEqual(try types("||editor"), ["public.data"])
        XCTAssertNil(try types("calc.exe"))
    }

    func testWindowsApplicationIDsUseOnlyConfirmedBuiltInLaunchers() throws {
        for (program, id) in [
            ("explorer.exe", "Microsoft.Windows.Explorer"),
            ("calc.exe", "Microsoft.WindowsCalculator_8wekyb3d8bbwe!App"),
            ("notepad.exe", "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"),
            ("mspaint.exe", "Microsoft.Paint_8wekyb3d8bbwe!App"),
        ] {
            let other = #"D:\Tools\"# + program
            launchers.requested(other)
            try launchers.completed(other, ok: true, settings: settings)
            XCTAssertNil(launchers.bundle(for: id))
            launchers.requested(program)
            try launchers.completed(program, ok: true, settings: settings)
            let bundle = try XCTUnwrap(launchers.bundle(for: id.uppercased()))
            let document = bundle.url.appendingPathComponent("Contents/Info.plist")
            XCTAssertEqual(ProgramLaunchers.target(for: document, defaults: preferences)?.program, program)
            XCTAssertNil(launchers.bundle(for: id + ".other"))
        }
    }

    func testPinnedProxyUpgradesInPlaceAndResolvesOnlyAnUnambiguousSavedLauncher() throws {
        let id = "Microsoft.WindowsCalculator_8wekyb3d8bbwe!App"
        let old = root.appendingPathComponent("old")
        try Data("old".utf8).write(to: old)
        let pin = try DockAppBundle.prepare(
            host: settings.host, appID: id, name: "Rechner", root: proxyRoot, executable: old.path
        )
        let document = pin.url.appendingPathComponent("Contents/Info.plist")
        let legacy = try XCTUnwrap(NSMutableDictionary(contentsOf: document))
        legacy.removeObject(forKey: DockAppBundle.launchableKey)
        XCTAssertTrue(legacy.write(to: document, atomically: true))
        func target() -> ProgramLaunchers.Target? {
            ProgramLaunchers.target(for: document, defaults: preferences, proxyRoot: proxyRoot)
        }
        XCTAssertNil(target())
        launchers.requested("calc.exe")
        try launchers.completed("calc.exe", ok: true, settings: settings)
        let executable = pin.url.appendingPathComponent("Contents/MacOS/Kafes")
        XCTAssertEqual(try Data(contentsOf: executable), Data())
        let updated = root.appendingPathComponent("updated")
        try Data("updated".utf8).write(to: updated)
        let restarted = ProgramLaunchers(
            defaults: preferences, root: root, proxyRoot: proxyRoot, executable: updated.path
        )
        restarted.refreshDockPins()
        let info = try XCTUnwrap(NSDictionary(contentsOf: document))
        XCTAssertEqual(info[DockAppBundle.launchableKey] as? Bool, true)
        XCTAssertEqual(info["CFBundleIdentifier"] as? String, pin.bundleID)
        XCTAssertEqual(try Data(contentsOf: executable), Data("updated".utf8))
        XCTAssertEqual(launchers.bundle(for: id)?.bundleID, pin.bundleID)
        XCTAssertEqual(target()?.program, "calc.exe")
        XCTAssertEqual(target()?.matches(settings.persistentPC), true)

        var other = settings
        other.username = "another"
        launchers.requested("calc.exe")
        try launchers.completed("calc.exe", ok: true, settings: other)
        XCTAssertNil(target())
        let second = try XCTUnwrap(launchers.bundle(for: "calc.exe"))
        XCTAssertEqual(launchers.bundle(for: id)?.bundleID, second.bundleID)
        try FileManager.default.removeItem(at: second.url)
        XCTAssertEqual(target()?.matches(settings.persistentPC), true)
    }

    func testBareProgramCannotOverrideAnAmbiguousFilename() throws {
        for program in ["paint.exe", paint] {
            launchers.requested(program)
            try launchers.completed(program, ok: true, settings: settings)
        }
        XCTAssertNil(launchers.bundle(for: "Paint.exe"))
        let exact = try XCTUnwrap(launchers.bundle(for: paint))
        let document = exact.url.appendingPathComponent("Contents/Info.plist")
        XCTAssertEqual(ProgramLaunchers.target(for: document, defaults: preferences)?.program, paint)
    }

    func testDoNotConfuseProgramsWithSameFilename() throws {
        let other = #"D:\Paint.exe"#
        launchers.requested(paint)
        launchers.requested(other)
        try launchers.completed(other, ok: true, settings: settings)
        XCTAssertNil(launchers.bundle(for: paint))
        try launchers.completed(paint, ok: true, settings: settings)
        XCTAssertNil(launchers.bundle(for: "Paint.exe"))
        let first = try XCTUnwrap(launchers.bundle(for: paint))
        let second = try XCTUnwrap(launchers.bundle(for: other))
        XCTAssertNotEqual(first.bundleID, second.bundleID)
    }
}
