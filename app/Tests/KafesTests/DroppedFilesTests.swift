import XCTest

@testable import Kafes

final class DroppedFilesTests: XCTestCase {
    private var folder: URL!
    private var arguments: [String] = []
    @MainActor private lazy var helper = PCHelper { [unowned self] program, argument in
        XCTAssertEqual(program, PCHelper.program)
        arguments.append(argument)
        return true
    }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private var files: [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    }

    func testTakesFilesButNoFolders() {
        let file = URL(fileURLWithPath: "/tmp/a.txt", isDirectory: false)
        XCTAssertTrue(DroppedFiles.accepted([file]))
        XCTAssertFalse(DroppedFiles.accepted([]))
        XCTAssertFalse(DroppedFiles.accepted([file, URL(fileURLWithPath: "/tmp/b", isDirectory: true)]))
        XCTAssertFalse(DroppedFiles.accepted([file, URL(string: "https://example.com/c.txt")!]))
    }

    @MainActor func testWindowsGetsThePathsInAFileAndAnswersThere() throws {
        let paths = [#"\\tsclient\Kafes\1\Müller’s $(calc) `n.txt"#, #"\\tsclient\Kafes\2\b.txt"#]
        var results: [String?] = []
        let copy = { [unowned self] in
            XCTAssertTrue(DroppedFiles.copy(paths, folder: folder, with: helper) { result in
                if case let .failure(error) = result { results.append(error.localizedDescription) } else { results.append(nil) }
            })
        }
        copy()
        let request = try XCTUnwrap(files.first)
        XCTAssertEqual(try String(contentsOf: request, encoding: .utf8), paths.map { $0 + "\r\n" }.joined())
        XCTAssertEqual(arguments, [#"clipboard \\tsclient\Kafes\\#(request.lastPathComponent)"#])

        setxattr(request.path, OpenedFiles.writingMark, "", 0, 0, 0)
        try Data().write(to: request)
        RunLoop.main.run(until: Date() + 0.3)
        try Data("OK".utf8).write(to: request)
        setxattr(request.path, OpenedFiles.writingMark, "", 0, 0, 0)
        RunLoop.main.run(until: Date() + 0.3)
        XCTAssertTrue(results.isEmpty, "Windows is still writing")
        removexattr(request.path, OpenedFiles.writingMark, 0)
        RunLoop.main.run(until: Date() + 0.3)
        XCTAssertEqual(results, [nil])
        XCTAssertTrue(files.isEmpty)

        copy()
        try Data("The clipboard is in use.".utf8).write(to: try XCTUnwrap(files.first))
        RunLoop.main.run(until: Date() + 0.3)
        XCTAssertEqual(results, [nil, "The clipboard is in use."])
    }

    @MainActor func testARequestCanBeLongerThanAnyAnswer() throws {
        var results: [Data?] = []
        let request = Data(repeating: 0x61, count: 100)
        XCTAssertTrue(helper.run("", file: folder.appendingPathComponent("1"), request: request, limit: 9, timeout: 5) {
            results.append(try? $0.get())
        })
        RunLoop.main.run(until: Date() + 0.3)
        XCTAssertTrue(results.isEmpty)
        try Data("OK".utf8).write(to: try XCTUnwrap(files.first))
        RunLoop.main.run(until: Date() + 0.3)
        XCTAssertEqual(results, [Data("OK".utf8)])
    }

    @MainActor func testPastingWaitsForTheUser() {
        var input = UserInput()
        let note = { (inputs: [RemoteInput]) in inputs.forEach { input.note($0) } }
        note([.key(code: 0x24, pressed: true), .text("a"), .mouseButton(x: 1, y: 1, button: .left, pressed: true)])
        XCTAssertEqual(input.actions, 3)
        note([.key(code: 0x24, pressed: false), .text(""), .mouseButton(x: 1, y: 1, button: .left, pressed: false),
              .mouseMove(x: 1, y: 1), .activateWindow(id: 1, active: true)])
        XCTAssertTrue(input.modifiers.isEmpty)

        note([.key(code: 0x38, pressed: true), .key(code: 0x37, pressed: true), .key(code: 0x38, pressed: false)])
        XCTAssertEqual(input.modifiers, [0x37])
        note([.releaseAll])
        XCTAssertTrue(input.modifiers.isEmpty)
        XCTAssertEqual(input.actions, 3)
    }

    @MainActor func testAnUnansweredCommandFails() {
        var failed = 0
        let run = { [unowned self] (name: String) in
            _ = helper.run("", file: folder.appendingPathComponent(name), request: Data("?".utf8), limit: 9, timeout: 0.2) {
                if case .failure = $0 { failed += 1 }
            }
        }
        run("1")
        RunLoop.main.run(until: Date() + 0.5)
        XCTAssertEqual(failed, 1)
        XCTAssertTrue(files.isEmpty)

        XCTAssertFalse(PCHelper { _, _ in false }.run("", file: folder.appendingPathComponent("2"), request: Data("?".utf8),
                                                        limit: 9, timeout: 1) { _ in XCTFail("it never ran") })
        XCTAssertTrue(files.isEmpty)
    }

    @MainActor func testAHelperThatDoesNotStartEndsItsCommand() {
        var failures: [String] = []
        let run = { [unowned self] (name: String) in
            _ = helper.run("", file: folder.appendingPathComponent(name), limit: 9, timeout: 60) {
                if case let .failure(error) = $0 { failures.append("\(name): \(error.localizedDescription)") }
            }
        }
        run("1")
        run("2")
        XCTAssertFalse(helper.completed("notepad.exe", failure: "no"))
        XCTAssertTrue(helper.completed(PCHelper.program, failure: nil))
        XCTAssertTrue(helper.completed(PCHelper.program, failure: "It is not there."))
        XCTAssertFalse(helper.completed(PCHelper.program, failure: "It is not there."))
        XCTAssertEqual(failures, ["2: Kafes Helper did not start on the PC. It is not there."])

        run("3")
        helper.connectionLost()
        XCTAssertFalse(helper.completed(PCHelper.program, failure: nil), "it was for the last connection")
    }
}
