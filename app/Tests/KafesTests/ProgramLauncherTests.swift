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
