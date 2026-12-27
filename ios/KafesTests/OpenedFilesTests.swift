import XCTest
@testable import Kafes

/// The Mac app tests the rest of `OpenedFiles`.
final class OpenedFilesTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }
}

@MainActor
extension OpenedFilesTests {
    private func open(_ file: URL, in files: OpenedFiles) throws -> URL {
        let opened = expectation(description: "opened")
        var result: Result<String, Error>?
        files.open([file], account: "me@pc") {
            result = $0.first
            opened.fulfill()
        }
        wait(for: [opened], timeout: 10)
        let path = try XCTUnwrap(result).get()
        XCTAssertTrue(path.hasPrefix(#"\\tsclient\Kafes\"#), path)
        return try path.split(separator: "\\").dropFirst(2).reduce(files.folder(for: "me@pc")) { $0.appendingPathComponent(String($1)) }
    }

    func testAFileFromAnotherAppCanBeChanged() throws {
        let inbox = folder.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        for (text, name) in [("first", "Notes.txt"), ("second", "Notes 2.txt")] {
            let file = inbox.appendingPathComponent("Notes.txt")
            try Data(text.utf8).write(to: file)
            let moved = Connection.changeable(file, documents: folder)
            XCTAssertEqual(moved.path, folder.appendingPathComponent(name).path)
            XCTAssertEqual(try Data(contentsOf: moved), Data(text.utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
        // Everything else stays where it is.
        let other = folder.appendingPathComponent("Notes.txt")
        XCTAssertEqual(Connection.changeable(other, documents: folder), other)
    }

    func testWhatWindowsSavesGoesBack() throws {
        let original = folder.appendingPathComponent("Notes.txt")
        try Data("before".utf8).write(to: original)
        let files = OpenedFiles(root: folder.appendingPathComponent("copies"))
        let copy = try open(original, in: files)
        XCTAssertEqual(try Data(contentsOf: copy), Data("before".utf8))
        try Data("from Windows".utf8).write(to: copy)
        files.checkNow(final: true)
        XCTAssertEqual(try Data(contentsOf: original), Data("from Windows".utf8))
    }

    func testTheUserCanGetToWhatWindowsDidNotFinish() throws {
        let original = folder.appendingPathComponent("\(UUID().uuidString).txt")
        try Data("before".utf8).write(to: original)
        let files = OpenedFiles(root: folder.appendingPathComponent("copies"))
        let copy = try open(original, in: files)
        try Data("half of it".utf8).write(to: copy)
        XCTAssertEqual(setxattr(copy.path, OpenedFiles.writingMark, "", 0, 0, 0), 0)
        let reported = expectation(description: "reported")
        var kept: URL?
        files.onProblem = {
            if case let .unfinished(_, copy) = $0 { kept = copy }
            reported.fulfill()
        }
        files.connectionLost()
        wait(for: [reported], timeout: 10)
        let saved = try XCTUnwrap(kept)
        defer { try? FileManager.default.removeItem(at: saved) }
        XCTAssertEqual(saved.deletingLastPathComponent().lastPathComponent, "Documents")
        XCTAssertEqual(try Data(contentsOf: saved), Data("half of it".utf8))
        XCTAssertEqual(try Data(contentsOf: original), Data("before".utf8))
    }

    func testAConflictKeepsBoth() throws {
        let original = folder.appendingPathComponent("\(UUID().uuidString).txt")
        try Data("before".utf8).write(to: original)
        let files = OpenedFiles(root: folder.appendingPathComponent("copies"))
        let copy = try open(original, in: files)
        try Data("from Windows".utf8).write(to: copy)
        try Data("from iOS, longer".utf8).write(to: original)
        let reported = expectation(description: "reported")
        var kept: URL?
        files.onProblem = {
            if case let .conflict(_, copy) = $0 { kept = copy }
            reported.fulfill()
        }
        files.checkNow(final: true)
        wait(for: [reported], timeout: 10)
        let saved = try XCTUnwrap(kept)
        defer { try? FileManager.default.removeItem(at: saved) }
        XCTAssertEqual(try Data(contentsOf: original), Data("from iOS, longer".utf8))
        XCTAssertEqual(try Data(contentsOf: saved), Data("from Windows".utf8))
        // iOS lets Kafes write only to its own folder.
        XCTAssertEqual(saved.deletingLastPathComponent().lastPathComponent, "Documents")
    }
}
