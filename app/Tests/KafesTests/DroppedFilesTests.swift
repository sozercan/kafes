import XCTest

@testable import Kafes

final class DroppedFilesTests: XCTestCase {
    private var folder: URL!
    private var arguments: [String] = []
    @MainActor private lazy var powerShell = PowerShell { [unowned self] program, argument in
        XCTAssertEqual(program, "powershell.exe")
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
        // PowerShell also ends a string at a typographic quote.
        let paths = [#"\\tsclient\Kafes\1\Müller’s $(calc) `n.txt"#, #"\\tsclient\Kafes\2\b.txt"#]
        var results: [String?] = []
        let copy = { [unowned self] in
            XCTAssertTrue(DroppedFiles.copy(paths, folder: folder, with: powerShell) { result in
                if case let .failure(error) = result { results.append(error.localizedDescription) } else { results.append(nil) }
            })
        }
        copy()
        let request = try XCTUnwrap(files.first)
        XCTAssertEqual(try String(contentsOf: request, encoding: .utf8), paths.map { $0 + "\r\n" }.joined())
        XCTAssertTrue(arguments[0].contains(#"'\\tsclient\Kafes\\#(request.lastPathComponent)'"#))
        XCTAssertFalse(arguments[0].contains("calc"))
        XCTAssertEqual(arguments[0].filter { $0 == "\"" }.count, 2, "Windows would end the command early")
        XCTAssertTrue(powerShell.isConsole(appID: "Microsoft.WindowsTerminal_8wekyb3d8bbwe!App"))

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
        XCTAssertFalse(powerShell.isConsole(appID: "Microsoft.WindowsTerminal_8wekyb3d8bbwe!App"))

        copy()
        try Data("The clipboard is in use.".utf8).write(to: try XCTUnwrap(files.first))
        RunLoop.main.run(until: Date() + 0.3)
        XCTAssertEqual(results, [nil, "The clipboard is in use."])
    }

    @MainActor func testARequestCanBeLongerThanAnyAnswer() throws {
        var results: [Data?] = []
        let request = Data(repeating: 0x61, count: 100)
        XCTAssertTrue(powerShell.run("", file: folder.appendingPathComponent("1"), request: request, limit: 9, timeout: 5) {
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
            _ = powerShell.run("", file: folder.appendingPathComponent(name), request: Data("?".utf8), limit: 9, timeout: 0.2) {
                if case .failure = $0 { failed += 1 }
            }
        }
        run("1")
        RunLoop.main.run(until: Date() + 0.5)
        XCTAssertEqual(failed, 1)
        XCTAssertTrue(files.isEmpty)

        XCTAssertFalse(PowerShell { _, _ in false }.run("", file: folder.appendingPathComponent("2"), request: Data("?".utf8),
                                                        limit: 9, timeout: 1) { _ in XCTFail("it never ran") })
        XCTAssertTrue(files.isEmpty)
    }

    @MainActor func testTellsItsPowerShellFromTheUsers() {
        var failures: [String] = []
        let run = { [unowned self] (name: String) in
            _ = powerShell.run("", file: folder.appendingPathComponent(name), limit: 9, timeout: 60) {
                if case let .failure(error) = $0 { failures.append("\(name): \(error.localizedDescription)") }
            }
        }
        powerShell.userLaunched("powershell.exe")
        powerShell.userLaunched("notepad.exe")
        run("1")
        powerShell.userLaunched("powershell.exe")
        run("2")
        XCTAssertFalse(powerShell.completed("notepad.exe", failure: nil))
        XCTAssertEqual((1...4).map { powerShell.completed("powershell.exe", failure: "no \($0)") }, [false, true, false, true])
        XCTAssertEqual(failures, ["1: no 2", "2: no 4"])

        run("3")
        powerShell.connectionLost()
        powerShell.userLaunched("powershell.exe")
        XCTAssertFalse(powerShell.completed("powershell.exe", failure: nil))
    }
}
