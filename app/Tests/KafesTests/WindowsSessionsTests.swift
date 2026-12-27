import XCTest

@testable import Kafes

final class WindowsSessionsTests: XCTestCase {
    private var folder: URL!
    private var arguments: [String] = []
    private var results: [String] = []
    @MainActor private lazy var powerShell = PowerShell { [unowned self] _, argument in
        arguments.append(argument)
        return true
    }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func note(_ result: Result<WindowsSessions, Error>) {
        switch result {
        case let .success(sessions): results.append("\(sessions.others.sorted()) \(sessions.getsNotifications)")
        case let .failure(error): results.append(error.localizedDescription)
        }
    }

    /// Answers the last command as Windows does, in the file that it names.
    private func answer(_ text: String) throws {
        let command = try XCTUnwrap(arguments.last)
        let start = try XCTUnwrap(command.range(of: #"'\\tsclient\Kafes\"#)).upperBound
        let name = String(command[start...].prefix { $0 != "'" })
        try Data(text.utf8).write(to: folder.appendingPathComponent(name))
        RunLoop.main.run(until: Date() + 0.3)
    }

    @MainActor func testReadsWhatWindowsAnswers() throws {
        for text in ["OK", "OK 5 12", "OK quiet", "OK quiet 5", "Access denied", "OK 5 x", "OK 5 quiet"] {
            XCTAssertTrue(WindowsSessions.run(.list, folder: folder, with: powerShell, completion: note))
            try answer(text)
        }
        XCTAssertEqual(results, ["[] true", "[5, 12] true", "[] false", "[5] false", "Access denied", "OK 5 x", "OK 5 quiet"])
        XCTAssertFalse(try XCTUnwrap(arguments.first).contains("logoff"), "looking changes nothing")
    }

    @MainActor func testSignsOutOnlyOfTheGivenSessions() throws {
        XCTAssertTrue(WindowsSessions.run(.signOut([12, 5]), folder: folder, with: powerShell, completion: note))
        let command = try XCTUnwrap(arguments.last)
        XCTAssertTrue(command.contains("if ($id -in 5,12) { logoff $id "))
        XCTAssertEqual(command.filter { $0 == "\"" }.count, 2, "Windows would end the command early")
        try answer("OK quiet")
        XCTAssertEqual(results, ["[] false"])

        XCTAssertTrue(WindowsSessions.run(.signOutHere, folder: folder, with: powerShell, completion: note))
        XCTAssertTrue(try XCTUnwrap(arguments.last).contains("logoff $session 2>&1 | Out-Null; if ($LASTEXITCODE) { throw "))
    }
}
