import CKafes
import XCTest

@testable import Kafes

@MainActor
final class WindowsNotificationsTests: XCTestCase {
    private final class FakeNotifications: Notifications {
        var shown: [WindowsNotification] = []
        var removed: [UInt32] = []
        override func show(_ notification: WindowsNotification) { shown.append(notification) }
        override func remove(windowsID id: UInt32) { removed.append(id) }
    }

    private var folder: URL!
    private var launches: [String] = []
    private var acceptsLaunches = true
    private var failures: [String] = []
    private var opened: [String] = []
    private let mac = FakeNotifications()
    private var notifications: WindowsNotifications!
    private lazy var powerShell = PowerShell { [unowned self] _, arguments in
        launches.append(arguments)
        return acceptsLaunches
    }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        notifications = WindowsNotifications(
            folder: folder, powerShell: powerShell, notifications: mac, helper: { Data("helper".utf8) },
            onOpen: { [unowned self] in opened.append($0) }, onFailure: { [unowned self] in failures.append($0) }
        )
    }

    override func tearDown() async throws {
        notifications.close()
        try? FileManager.default.removeItem(at: folder)
    }

    private var files: [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    }

    private func answer(_ text: String) throws {
        try Data(text.utf8).write(to: XCTUnwrap(files.first))
        RunLoop.main.run(until: Date() + 0.4)
        XCTAssertTrue(files.isEmpty)
    }

    func testTheHelperStartsOnceForEachConnection() throws {
        notifications.start()
        notifications.start()
        XCTAssertEqual(launches.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(files.first)), Data("helper".utf8))
        XCTAssertTrue(launches[0].contains(try XCTUnwrap(files.first).lastPathComponent))
        try answer("OK")
        notifications.start()
        XCTAssertEqual(launches.count, 1, "it runs")

        notifications.connectionLost()
        notifications.start()
        XCTAssertEqual(launches.count, 2)
        // A new connection does not wait for the answer to the old one, nor takes it for its own.
        let old = try XCTUnwrap(files.first)
        notifications.connectionLost()
        notifications.start()
        XCTAssertEqual(launches.count, 3)
        try? Data("too late".utf8).write(to: old)
        RunLoop.main.run(until: Date() + 0.4)
        XCTAssertEqual(failures, [])
    }

    func testARejectedLaunchIsReportedAndRetriedOnlyAfterReconnect() {
        acceptsLaunches = false
        notifications.start()
        notifications.start()
        XCTAssertEqual(launches.count, 1)
        XCTAssertEqual(failures.count, 1)
        XCTAssertTrue(files.isEmpty)
        notifications.connectionLost()
        acceptsLaunches = true
        notifications.start()
        XCTAssertEqual(launches.count, 2)
        XCTAssertEqual(files.count, 1)
    }

    func testAHelperThatCannotRunIsReportedOnce() throws {
        notifications.start()
        try answer("This program is blocked by group policy.")
        XCTAssertEqual(failures, ["This program is blocked by group policy."])
        notifications.connectionLost()
        notifications.start()
        notifications.handle(.denied)
        XCTAssertEqual(launches.count, 1)
        XCTAssertEqual(failures.count, 1)
    }

    func testNotificationTitlesOmitBlankAndRepeatedAppNames() {
        XCTAssertEqual(WindowsNotification(id: 1).content.title, "Windows")
        let app = WindowsNotification(id: 2, appName: "Mail", appID: "mail", title: "Mail", body: "Hello").content
        XCTAssertEqual(app.title, "Mail")
        XCTAssertEqual(app.subtitle, "")
        XCTAssertEqual(app.threadIdentifier, "mail")
        XCTAssertEqual(app.body, "Hello")
        let message = WindowsNotification(id: 3, appName: "Mail", title: "Inbox").content
        XCTAssertEqual(message.title, "Inbox")
        XCTAssertEqual(message.subtitle, "Mail")
    }

    func testNotificationsComeGoAndOpenTheirApp() {
        let mail = WindowsNotification(id: 7, appName: "Mail", appID: "Mail!App", title: "Ada", body: "Lunch?")
        notifications.handle(.posted(mail))
        notifications.handle(.removed(7))
        XCTAssertEqual(mac.shown, [mail])
        XCTAssertEqual(mac.removed, [7])
        mac.onOpen?("Mail!App")
        XCTAssertEqual(opened, ["Mail!App"])
        notifications.handle(.denied)
        notifications.handle(.denied)
        XCTAssertEqual(failures.count, 1)
        notifications.start()
        XCTAssertEqual(launches.count, 1, "the user may have allowed it since")
        notifications.close()
        XCTAssertNil(mac.onOpen, "its apps are gone")
    }

    func testTheNextHelperLearnsWhatIsStillShown() {
        notifications.start()
        XCTAssertFalse(launches[0].contains("-ArgumentList"))
        for id in [7, 8, 9] as [UInt32] { notifications.handle(.posted(WindowsNotification(id: id))) }
        notifications.handle(.removed(8))
        notifications.connectionLost()
        XCTAssertEqual(mac.removed, [8], "the others can still be unread")
        notifications.start()
        XCTAssertTrue(launches[1].contains("Start-Process $program -ArgumentList '7 9' -PassThru"))

        // One too many for the launch.
        let most = UInt32(WindowsNotifications.mostShown)
        for id in 10..<(9 + most) { notifications.handle(.posted(WindowsNotification(id: id))) }
        notifications.connectionLost()
        notifications.start()
        XCTAssertEqual(mac.removed, [8, 7])
        XCTAssertTrue(launches[2].contains("-ArgumentList '9 10 "))
    }

    func testTheScriptIsOneCommandForPowerShell() {
        let shown = Set(UInt32.max - UInt32(WindowsNotifications.mostShown)..<UInt32.max)
        let script = WindowsNotifications.script(file: "helper-\(UUID().uuidString).exe", shown: shown)
        // It goes in double quotes on a command line.
        XCTAssertFalse(script.contains("\""))
        XCTAssertFalse(script.contains("\n"))
        XCTAssertLessThan(script.utf16.count, 7800, "PowerShell's own options come before it")
    }

    func testAClickLeadsToTheWindowInFront() {
        var running = RunningApps()
        let handle = { (event: WindowEvent) in running.handle(event) { _ in } }
        let frame = KafesRect(x: 0, y: 0, width: 100, height: 100)
        for (id, state) in [(UInt32(1), UInt32(1)), (2, 1), (3, RemoteWindowInfo.showMinimized), (4, 1)] {
            handle(.windowUpserted(RemoteWindowInfo(
                id: id, ownerID: 0, style: 0x10CF_0000, extendedStyle: 0, showState: state,
                title: "Window", frame: frame, visible: state == 1 ? frame : nil
            )))
            handle(.applicationID(window: id, id: id == 4 ? "Other" : "Chat!App"))
        }
        XCTAssertEqual(running.window(ofAppID: "chat!app")?.isMinimized, false, "no stacking order yet")
        handle(.zOrder([4, 3, 1, 2]))
        XCTAssertEqual(running.window(ofAppID: "chat!app")?.id, 1)
        handle(.windowDeleted(1))
        handle(.windowDeleted(2))
        XCTAssertEqual(running.window(ofAppID: "Chat!App")?.isMinimized, true)
        XCTAssertNil(running.window(ofAppID: "None"))
        handle(.applicationID(window: 4, id: ""))
        XCTAssertNil(running.window(ofAppID: ""))
    }

    func testIsOffUntilTurnedOn() throws {
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(Preference.allCases.filter { !$0.isOn(in: defaults) }, [.windowsNotifications])
        defaults.set(true, forKey: "windowsNotifications")
        XCTAssertTrue(Preference.windowsNotifications.isOn(in: defaults))
    }
}
