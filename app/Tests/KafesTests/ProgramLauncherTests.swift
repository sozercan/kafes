import Foundation
import XCTest

@testable import Kafes

final class ProgramLauncherTests: XCTestCase {
    private let suite = "KafesTest-\(UUID().uuidString)"
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var preferences: UserDefaults!
    private var launchers: ProgramLaunchers!
    private var settings = ConnectionSettings(
        host: "WorkPC:3391", username: "me", password: "not-saved-here", domain: "Work",
        program: #"C:\Program Files\Paint.exe"#, commandAsControl: true, insecure: false
    )

    override func setUpWithError() throws {
        preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let executable = root.appendingPathComponent("Kafes")
        try Data().write(to: executable)
        launchers = ProgramLaunchers(defaults: preferences, root: root, executable: executable.path)
    }

    override func tearDownWithError() throws {
        preferences?.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: root)
    }

    func testConfirmedLaunchIsAvailableAfterRestartAndBoundToItsSession() throws {
        launchers.requested(settings.program)
        try launchers.completed(settings.program, ok: true, settings: settings)
        let bundle = try XCTUnwrap(launchers.bundle(for: "paint.exe"))
        XCTAssertTrue(bundle.bundleID.hasPrefix(DockAppBundle.launcherPrefix))
        XCTAssertEqual(bundle.name, "Paint")
        let document = bundle.url.appendingPathComponent("Contents/Info.plist")
        XCTAssertTrue(FileManager.default.fileExists(atPath: document.path))
        let saved = try XCTUnwrap(UserDefaults(suiteName: suite))
        let target = try XCTUnwrap(ProgramLaunchers.target(for: document, defaults: saved))
        XCTAssertEqual(target.program, settings.program)
        settings.host = "workpc:3391"
        XCTAssertTrue(target.matches(settings))
        settings.host = "WorkPC"
        XCTAssertFalse(target.matches(settings))
        settings.host = target.host
        settings.domain = "Other"
        XCTAssertFalse(target.matches(settings))
        settings.domain = target.domain
        settings.username = "someone"
        XCTAssertFalse(target.matches(settings))

        // An identical file elsewhere has no local launch record.
        let copy = root.appendingPathComponent("Other.app")
        try FileManager.default.copyItem(at: bundle.url, to: copy)
        XCTAssertNil(ProgramLaunchers.target(for: copy.appendingPathComponent("Contents/Info.plist"), defaults: saved))
    }

    func testOnlySuccessfulLocalRequestsProduceLaunchers() throws {
        launchers.requested(settings.program)
        try launchers.completed("other.exe", ok: true, settings: settings)
        try launchers.completed(settings.program, ok: false, settings: settings)
        try launchers.completed(settings.program, ok: true, settings: settings)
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

    func testStartMenuListsOnlyExistingLaunchersForThisAccount() throws {
        launchers.requested(settings.program)
        try launchers.completed(settings.program, ok: true, settings: settings)
        let bundle = try XCTUnwrap(launchers.bundle(for: settings.program))
        func saved(_ session: ConnectionSettings) -> [String: URL] {
            ProgramLaunchers.savedPrograms(for: session, defaults: preferences)
        }
        XCTAssertEqual(saved(settings)[settings.program]?.path, bundle.url.resolvingSymlinksInPath().path)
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
        launchers.requested(settings.program)
        try launchers.completed(settings.program, ok: true, settings: settings)
        let original = try XCTUnwrap(launchers.bundle(for: settings.program))
        let updated = root.appendingPathComponent("new-kafes")
        let bytes = Data("new version".utf8)
        try bytes.write(to: updated)
        var restarted = ProgramLaunchers(defaults: preferences, root: root, executable: updated.path)
        restarted.requested(settings.program)
        try restarted.completed(settings.program, ok: true, settings: settings)
        let refreshed = try XCTUnwrap(restarted.bundle(for: settings.program))
        XCTAssertEqual(refreshed.url.resolvingSymlinksInPath(), original.url.resolvingSymlinksInPath())
        XCTAssertEqual(try Data(contentsOf: refreshed.url.appendingPathComponent("Contents/MacOS/Kafes")), bytes)

        settings.username = "someone-else"
        restarted.requested(settings.program)
        try restarted.completed(settings.program, ok: true, settings: settings)
        let other = try XCTUnwrap(restarted.bundle(for: settings.program))
        XCTAssertNotEqual(other.bundleID, original.bundleID)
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
            root.appendingPathComponent("unknown"),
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

    func testBareProgramCannotOverrideAnAmbiguousFilename() throws {
        for program in ["paint.exe", settings.program] {
            launchers.requested(program)
            try launchers.completed(program, ok: true, settings: settings)
        }
        XCTAssertNil(launchers.bundle(for: "Paint.exe"))
        let exact = try XCTUnwrap(launchers.bundle(for: settings.program))
        let document = exact.url.appendingPathComponent("Contents/Info.plist")
        XCTAssertEqual(ProgramLaunchers.target(for: document, defaults: preferences)?.program, settings.program)
    }

    func testDoNotConfuseProgramsWithSameFilename() throws {
        let other = #"D:\Paint.exe"#
        launchers.requested(settings.program)
        launchers.requested(other)
        try launchers.completed(other, ok: true, settings: settings)
        XCTAssertNil(launchers.bundle(for: settings.program))
        try launchers.completed(settings.program, ok: true, settings: settings)
        XCTAssertNil(launchers.bundle(for: "Paint.exe"))
        let first = try XCTUnwrap(launchers.bundle(for: settings.program))
        let second = try XCTUnwrap(launchers.bundle(for: other))
        XCTAssertNotEqual(first.bundleID, second.bundleID)
    }
}
