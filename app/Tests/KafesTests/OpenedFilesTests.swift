import Foundation
import XCTest

@testable import Kafes

final class OpenedFilesTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var root: URL { folder.appendingPathComponent("Shared") }
    private var original: URL { folder.appendingPathComponent("Report.txt") }
    private var files: OpenedFiles!
    private var problems: [OpenedFiles.Problem] = []

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try write("first", to: original)
        restart()
    }

    override func tearDownWithError() throws {
        files = nil
        try FileManager.default.removeItem(at: folder)
    }

    private func restart(now: Date = Date()) {
        files = OpenedFiles(root: root, now: now)
        files.onProblem = { [unowned self] in problems.append($0) }
    }

    private func write(_ text: String, to url: URL) throws { try Data(text.utf8).write(to: url) }
    private func read(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }
}

@MainActor
extension OpenedFilesTests {
    /// The copy Windows works on.
    private func open(_ url: URL, account: String = "pc me") throws -> URL {
        var result: Result<String, Error>?
        let done = expectation(description: "copied")
        files.open([url], account: account) { result = $0.first; done.fulfill() }
        wait(for: [done], timeout: 5)
        let path = try XCTUnwrap(result).get()
        let prefix = #"\\tsclient\Kafes\"#
        XCTAssertTrue(path.hasPrefix(prefix))
        return try files.folder(for: account)
            .appendingPathComponent(path.dropFirst(prefix.count).replacingOccurrences(of: "\\", with: "/"))
    }

    private func saveBack() {
        files.checkNow()
        files.checkNow()
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }

    func testPCsWithTheSameNameDoNotShareCopies() throws {
        func settings(serverKey: String?, address: String = "tcfirst") -> ConnectionSettings {
            let helper = URL(fileURLWithPath: "/unused")
            let tunnel = serverKey.map { Tailcat.Tunnel(helper: helper, input: address + "\n{}\n", serverKey: $0) }
            return ConnectionSettings(host: "PC", username: "me", password: "", domain: "", commandAsControl: true,
                                      insecure: false, tunnel: tunnel)
        }
        let keys = [nil, "nodekey:1", "nodekey:2"].map { settings(serverKey: $0).filesKey }
        XCTAssertEqual(Set(try keys.map { try open(original, account: $0) }).count, 3)
        for key in keys {
            let copies = try FileManager.default.contentsOfDirectory(atPath: files.folder(for: key).path)
            XCTAssertEqual(copies.count, 1, "only its own")
        }
        let moved = settings(serverKey: "nodekey:1", address: "tcsecond")
        XCTAssertNotEqual(moved.tunnel?.input, settings(serverKey: "nodekey:1").tunnel?.input)
        XCTAssertEqual(moved.filesKey, keys[1], "a new address of the same server")
        XCTAssertEqual(keys[0], settings(serverKey: nil).accountKey, "copies from before stay in use")
    }

    func testChangesFromWindowsReachTheOriginalInPlace() throws {
        let tag = Data("keep".utf8)
        XCTAssertEqual(tag.withUnsafeBytes { setxattr(original.path, "dev.kafes.test", $0.baseAddress, $0.count, 0, 0) }, 0)
        let inode = try XCTUnwrap(OpenedFiles.Version(original)).inode
        let copy = try open(original)
        XCTAssertEqual(try read(copy), "first")

        try write("second", to: copy)
        files.checkNow()
        XCTAssertEqual(try read(original), "first", "Windows may still be writing")
        files.checkNow()
        XCTAssertEqual(try read(original), "second")
        XCTAssertEqual(OpenedFiles.Version(original)?.inode, inode)
        XCTAssertGreaterThan(getxattr(original.path, "dev.kafes.test", nil, 0, 0, 0), 0)

        // Office writes a new file and puts it in place of the old one.
        try FileManager.default.removeItem(at: copy)
        saveBack()
        try write("third", to: copy)
        saveBack()
        XCTAssertEqual(try read(original), "third")
        XCTAssertTrue(problems.isEmpty)
        XCTAssertEqual(try open(original), copy, "The copy stays in use")
    }

    func testSpecialCharactersInCopyNamesSurviveRestartAndSaveBack() throws {
        let document = folder.appendingPathComponent("Re\u{301}sume\u{301} #1 %2F.txt")
        try write("first", to: document)
        let copy = try open(document)
        restart()
        try write("second", to: copy)
        saveBack()
        XCTAssertEqual(try read(document), "second")
        XCTAssertEqual(try open(document), copy)
    }

    func testASaveCutShortNeverReachesTheOriginal() throws {
        let copy = try open(original)
        try write("sec", to: copy)
        XCTAssertEqual(setxattr(copy.path, OpenedFiles.writingMark, nil, 0, 0, 0), 0)
        files.watch(true)
        saveBack()
        files.finish()
        XCTAssertEqual(try read(original), "first")
        XCTAssertTrue(problems.isEmpty, "Windows can still finish")
        XCTAssertNotEqual(try open(original), copy, "It may be damaged")

        // Kafes reconnects by itself, so it goes on watching.
        files.connectionLost()
        saveBack()
        XCTAssertEqual(problems.count, 1)
        files.watch(false)
        saveBack()
        saveBack()
        XCTAssertEqual(try read(original), "first")
        XCTAssertEqual(problems.count, 1)
        guard case .unfinished = problems[0] else { return XCTFail("\(problems)") }
        restart()
        saveBack()
        XCTAssertEqual(problems.count, 1, "Tell only once")
        let fresh = try open(original)
        XCTAssertNotEqual(fresh, copy)
        XCTAssertEqual(try read(fresh), "first")

        // The program saves again after the next connection.
        try write("second", to: copy)
        XCTAssertEqual(removexattr(copy.path, OpenedFiles.writingMark, 0), 0)
        saveBack()
        XCTAssertEqual(try read(original), "second")

        // Kafes quits during a save.
        let last = try open(original)
        try write("thi", to: last)
        XCTAssertEqual(setxattr(last.path, OpenedFiles.writingMark, nil, 0, 0, 0), 0)
        files.finish()
        restart()
        XCTAssertNotEqual(try open(original), last)
        XCTAssertEqual(problems.count, 2)
    }

    func testAnUnfinishedCopyCanBeOpenedAsAFileOfItsOwn() throws {
        // What "Show in Finder" leads to after a save that was cut short.
        XCTAssertEqual(setxattr(original.path, OpenedFiles.writingMark, nil, 0, 0, 0), 0)
        for access: mode_t in [0o600, 0o400] {
            try write("first", to: original)
            chmod(original.path, access)
            defer { chmod(original.path, 0o600) }
            let copy = try open(original)
            XCTAssertFalse(OpenedFiles.isBeingWritten(copy))
            XCTAssertEqual(try read(copy), "first")
            XCTAssertEqual(try XCTUnwrap(FileManager.default.attributesOfItem(atPath: copy.path)[.posixPermissions] as? Int), Int(access))
            guard access == 0o600 else { continue }
            try write("second", to: copy)
            saveBack()
            XCTAssertEqual(try read(original), "second")
        }
        XCTAssertTrue(problems.isEmpty)
    }

    func testCopiesExpireWithoutTakingOtherDocumentsAlong() throws {
        let copy = try open(original)
        let beside = copy.deletingLastPathComponent().appendingPathComponent("New.txt")
        try write("saved as", to: beside)
        restart(now: Date().addingTimeInterval(OpenedFiles.lifetime * 2))
        files.checkNow()
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertEqual(try read(beside), "saved as")
    }

    func testAMovedOriginalStillGetsItsChanges() throws {
        let copy = try open(original)
        let moved = folder.appendingPathComponent("Renamed.txt")
        try FileManager.default.moveItem(at: original, to: moved)
        try write("second", to: copy)
        saveBack()
        XCTAssertEqual(try read(moved), "second")
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
    }

    func testAnOriginalThatMovesWhileKafesWaitsForItIsFollowed() throws {
        /// Another app moves the file while `body` waits for it.
        func move(_ from: URL, to: URL, during body: @escaping () -> Void) {
            let waiting = expectation(description: "let through")
            let coordinator = NSFileCoordinator()
            var refused: NSError?
            coordinator.coordinate(writingItemAt: from, options: .forMoving, writingItemAt: to, options: .forReplacing, error: &refused) { old, new in
                DispatchQueue.global().async { body(); waiting.fulfill() }
                Thread.sleep(forTimeInterval: 0.3)
                do { try FileManager.default.moveItem(at: old, to: new) } catch { XCTFail("\(error)") }
                coordinator.item(at: old, didMoveTo: new)
            }
            XCTAssertNil(refused)
            wait(for: [waiting], timeout: 5)
        }
        let (second, third) = (folder.appendingPathComponent("Second.txt"), folder.appendingPathComponent("Third.txt"))
        let opened = expectation(description: "copied after move")
        var path = ""
        move(original, to: second) { [files, original] in
            files!.open([original], account: "pc me") {
                path = (try? $0.first?.get()) ?? ""
                opened.fulfill()
            }
            files!.checkNow()
        }
        wait(for: [opened], timeout: 5)
        let copy = try files.folder(for: "pc me")
            .appendingPathComponent(path.dropFirst(#"\\tsclient\Kafes\"#.count).replacingOccurrences(of: "\\", with: "/"))
        try write("from Windows", to: copy)
        files.checkNow()
        move(second, to: third) { [files] in files!.checkNow() }
        XCTAssertEqual(try read(third), "from Windows")
        // A later save goes to the same place.
        try write("and again", to: copy)
        saveBack()
        XCTAssertEqual(try read(third), "and again")
        for gone in [original, second] { XCTAssertFalse(FileManager.default.fileExists(atPath: gone.path)) }
        XCTAssertTrue(problems.isEmpty, "\(problems)")
    }

    func testALinkInPlaceOfTheOriginalIsNotFollowed() throws {
        let copy = try open(original)
        let other = folder.appendingPathComponent("Other.txt")
        try write("other", to: other)
        try FileManager.default.removeItem(at: original)
        try FileManager.default.createSymbolicLink(at: original, withDestinationURL: other)
        let nowhere = folder.appendingPathComponent("Nowhere.txt")
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("Report (Windows).txt"), withDestinationURL: nowhere
        )
        try write("2", to: copy)
        saveBack()
        XCTAssertEqual(try read(other), "other")
        XCTAssertFalse(FileManager.default.fileExists(atPath: nowhere.path))
        XCTAssertEqual(try read(folder.appendingPathComponent("Report (Windows 2).txt")), "2")
    }

    func testTheLongestNamesLeaveRoomForAWindowsVersion() throws {
        // 255 bytes each. The last ones are mostly extension, and accents.
        for name in [String(repeating: "a", count: 251) + ".txt", "b." + String(repeating: "c", count: 253),
                     String(repeating: "e\u{301}", count: 85)] {
            let original = folder.appendingPathComponent(name)
            try write("first", to: original)
            let copy = try open(original)
            var conflict: URL?
            for round in ["1", "2"] {
                problems = []
                let target = round == "1" ? original : try XCTUnwrap(conflict)
                try write("from the Mac \(round)", to: target)
                try write("from Windows \(round)", to: copy)
                saveBack()
                guard case let .conflict(_, shown) = try XCTUnwrap(problems.first) else { return XCTFail("\(problems)") }
                XCTAssertEqual(try read(shown), "from Windows \(round)")
                XCTAssertEqual(shown.deletingLastPathComponent().lastPathComponent, folder.lastPathComponent)
                XCTAssertTrue(shown.lastPathComponent.contains(" (Windows"))
                conflict = shown
            }
        }
    }

    func testChangesOnBothSidesKeepBothVersions() throws {
        let copy = try open(original)
        try write("from the Mac", to: original)
        XCTAssertNotEqual(try open(original), copy, "Windows may have the older version open")
        try write("from Windows", to: copy)
        saveBack()
        let beside = folder.appendingPathComponent("Report (Windows).txt")
        XCTAssertEqual(try read(original), "from the Mac")
        XCTAssertEqual(try read(beside), "from Windows")
        guard case let .conflict(name, shown) = try XCTUnwrap(problems.first) else { return XCTFail("\(problems)") }
        XCTAssertEqual(name, "Report.txt")
        XCTAssertEqual(shown.lastPathComponent, beside.lastPathComponent)

        try write("again from Windows", to: copy)
        saveBack()
        XCTAssertEqual(try read(beside), "again from Windows")
        XCTAssertEqual(problems.count, 1)
    }

    func testUnsavedChangesSurviveUntilTheyReachTheMac() throws {
        let copy = try open(original)
        chmod(original.path, 0o400)
        try write("second", to: copy)
        saveBack()
        saveBack()
        XCTAssertEqual(problems.count, 1)
        guard case .notSaved = problems[0] else { return XCTFail("\(problems)") }

        chmod(original.path, 0o600)
        files.finish()
        XCTAssertEqual(try read(original), "second", "The same version gets another try")
        try write("third", to: copy)
        restart(now: Date().addingTimeInterval(OpenedFiles.lifetime * 2))
        files.finish()
        XCTAssertEqual(try read(original), "third")
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        restart(now: Date().addingTimeInterval(OpenedFiles.lifetime * 2))
        files.checkNow()
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.deletingLastPathComponent().path))
        XCTAssertEqual(try read(original), "third")
    }

    func testProblemsAreReportedBeforeKafesQuits() throws {
        let copy = try open(original)
        try write("from Windows", to: copy)
        try write("from the Mac", to: original)
        files.finish()
        // Nothing runs on the main queue after this.
        XCTAssertEqual(problems.count, 1)
        guard case .conflict = problems.first else { return XCTFail("\(problems)") }

        let other = folder.appendingPathComponent("Locked.txt")
        try write("first", to: other)
        try write("second", to: try open(other))
        chmod(other.path, 0o400)
        files.checkNow()
        files.checkNow()
        XCTAssertEqual(problems.count, 1)
        files.finish()
        XCTAssertEqual(problems.count, 2, "It was found before, but not reported yet")
        guard case .notSaved = problems.last else { return XCTFail("\(problems)") }
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        XCTAssertEqual(problems.count, 2, "Tell only once")
    }

    func testAccountsShareNothingAndFoldersStayOnTheMac() throws {
        let copy = try open(original)
        let other = try open(original, account: "pc someone-else")
        XCTAssertNotEqual(copy.deletingLastPathComponent().deletingLastPathComponent(),
                          other.deletingLastPathComponent().deletingLastPathComponent())
        XCTAssertThrowsError(try open(folder))
        chmod(original.path, 0o400)
        XCTAssertNotEqual(access(try open(original, account: "third").path, W_OK), 0)
        XCTAssertNotEqual(access(try open(original).path, W_OK), 0, "The copy it already had")
        chmod(original.path, 0o600)
        XCTAssertEqual(access(try open(original).path, W_OK), 0)
        // Windows never reaches the list of originals.
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: files.folder(for: "pc me").path).contains("index.json"))
    }

    func testWindowsFindsTheCopyByTheNameItWasGiven() throws {
        let accented = folder.appendingPathComponent("Résumé.txt")
        try write("first", to: accented)
        let copy = try open(accented)
        let folder = copy.deletingLastPathComponent().path
        // Strings that differ only in how they hold an accent are equal.
        let names = { try FileManager.default.contentsOfDirectory(atPath: folder).map { Array($0.utf8) } }
        let name = Array("R\u{E9}sum\u{E9}.txt".utf8)
        XCTAssertEqual(try names(), [name])

        // As earlier versions left it.
        XCTAssertEqual(rename(copy.path, folder + "/copy"), 0)
        XCTAssertEqual(rename(folder + "/copy", folder + "/Re\u{301}sume\u{301}.txt"), 0)
        XCTAssertNotEqual(try names(), [name])
        XCTAssertEqual(try open(accented), copy)
        XCTAssertEqual(try names(), [name])
    }

    func testNamesFitWindows() {
        let long = String(repeating: "ä", count: 250)
        for (name, expected) in [
            ("Report.txt", "Report.txt"), ("a:b\"c.txt", "a_b_c.txt"), ("Draft. .", "Draft"), ("nul.txt", "_nul.txt"),
            ("COM1", "_COM1"), ("...", "File"), (".env", ".env"), ("u\u{308}.txt", "\u{fc}.txt"),
            (long + ".docx", String(repeating: "ä", count: 195) + ".docx"),
            ("a." + long, "a." + String(repeating: "ä", count: 198)),
            (String(repeating: "a", count: 199) + " b", String(repeating: "a", count: 199)),
        ] {
            XCTAssertEqual(OpenedFiles.windowsName(name), expected)
        }
    }
}
