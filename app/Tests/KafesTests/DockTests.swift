import AppKit
import CKafes
import XCTest

@testable import Kafes

/// Records what the window code asks of the Windows side.
private final class RecordingControl: RemoteControl {
    var calls: [String] = []
    func mouseMove(x: UInt16, y: UInt16) { calls.append("move \(x),\(y)") }
    func mouseButton(x: UInt16, y: UInt16, button: UInt8, pressed: Bool) { calls.append("button") }
    func mouseWheel(vertical: Bool, units: Int16) { calls.append("wheel") }
    func key(macKeyCode: UInt16, pressed: Bool) { calls.append("key \(macKeyCode) \(pressed)") }
    func text(_ text: String) { calls.append("text \(text)") }
    func releaseAll() { calls.append("release") }
    func activateWindow(_ id: UInt32, active: Bool) { calls.append("activate \(id) \(active)") }
    func minimizeWindow(_ id: UInt32) { calls.append("minimize \(id)") }
    func restoreWindow(_ id: UInt32) { calls.append("restore \(id)") }
    func closeWindow(_ id: UInt32) { calls.append("close \(id)") }
    func moveWindow(_ id: UInt32, frame: KafesRect) { calls.append("move window \(id)") }
}

/// Stands in for a Dock app process.
private final class FakeLink: DockAppLink {
    let bundleID: String
    let name: String
    var received: [DockCommand] = []
    var ended = false

    init(bundleID: String, name: String) {
        self.bundleID = bundleID
        self.name = name
    }

    func send(_ command: DockCommand, payload: Data) { received.append(command) }
    func end() { ended = true }

    var windowIDs: [UInt32] {
        received.compactMap { if case let .window(info) = $0 { return info.id } else { return nil } }
    }
}

final class DockRouterTests: XCTestCase {
    private let geometry = DesktopGeometry(screenFrame: CGRect(x: 0, y: 0, width: 800, height: 600), scale: 1)
    private var control: RecordingControl!
    private var local: WindowManager!
    private var router: DockRouter!
    private var requested: [UInt32] = []
    private var links: [FakeLink] = []
    private var front = "com.example.other"
    private var yielded: [String] = []

    override func setUp() {
        control = RecordingControl()
        local = WindowManager(control: control, geometry: geometry)
        router = DockRouter(
            local: local,
            ownBundleID: "dev.kafes.Kafes",
            requestApplicationID: { [unowned self] in requested.append($0) },
            makeApp: { [unowned self] appID, name in
                let link = FakeLink(bundleID: "app.\(appID)", name: name)
                links.append(link)
                return link
            },
            frontmostBundleID: { [unowned self] in front },
            yieldActivation: { [unowned self] in yielded.append($0) }
        )
        router.resolveTimeout = 0.05
        router.emptyAppGrace = 0.05
    }

    override func tearDown() {
        router.closeAll()
    }

    private func window(_ id: UInt32, title: String = "", owner: UInt32 = 0, shown: Bool = true) -> SessionEvent {
        let frame = KafesRect(x: 10, y: 10, width: 200, height: 100)
        return .windowUpserted(RemoteWindowInfo(
            id: id, ownerID: owner, style: 0x10C0_0000, extendedStyle: 0, showState: shown ? 5 : 0,
            title: title, frame: frame, visible: shown ? frame : nil
        ))
    }

    private func pixels(_ id: UInt32) -> SessionEvent {
        .windowPixels(
            id: id, contentWidth: 1, contentHeight: 1, region: KafesRect(x: 0, y: 0, width: 1, height: 1),
            bgra: Data([1, 2, 3, 255])
        )
    }

    private func wait(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testWindowWaitsForItsApplicationThenGoesToItsDockApp() throws {
        router.handle(window(1, title: "Untitled - Notepad"))
        router.handle(pixels(1))
        XCTAssertEqual(requested, [1])
        XCTAssertTrue(links.isEmpty, "nothing is shown before the application is known")

        router.handle(.applicationID(window: 1, id: "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"))
        let notepad = try XCTUnwrap(links.first)
        XCTAssertEqual(notepad.name, "Notepad")
        XCTAssertEqual(notepad.windowIDs, [1])
        XCTAssertEqual(notepad.received.count, 2, "the held pixels follow the window")

        // A dialog the window owns joins it without asking the server.
        router.handle(window(2, title: "Save As", owner: 1))
        XCTAssertEqual(requested, [1])
        XCTAssertEqual(notepad.windowIDs, [1, 2])

        // Another window of the same application shares the Dock app.
        router.handle(window(3, title: "Other - Notepad"))
        router.handle(.applicationID(window: 3, id: "microsoft.windowsnotepad_8wekyb3d8bbwe!app"))
        XCTAssertEqual(links.count, 1)
        XCTAssertEqual(notepad.windowIDs, [1, 2, 3])

        // A different application gets a Dock app of its own.
        router.handle(window(4, title: "Calculator"))
        router.handle(.applicationID(window: 4, id: "Microsoft.WindowsCalculator_8wekyb3d8bbwe!App"))
        XCTAssertEqual(links.map(\.name), ["Notepad", "Calculator"])
        XCTAssertEqual(links[1].windowIDs, [4])
        XCTAssertFalse(local.remoteWindows.contains { $0.info.id == 4 })
    }

    func testHiddenWindowStartsNoDockAppUntilShown() throws {
        // The RemoteApp shell keeps hidden windows of its own, such as Rdptray.
        router.handle(window(5, title: "Rdptray", shown: false))
        router.handle(.applicationID(window: 5, id: "C:\\Windows\\System32\\rdpinit.exe"))
        router.handle(window(5, title: "Rdptray", shown: false))
        router.handle(pixels(5))
        router.handle(pixels(5))
        wait(0.2)
        XCTAssertTrue(links.isEmpty, "a hidden window adds nothing to the Dock")
        XCTAssertTrue(local.remoteWindows.isEmpty, "nor does the wait for its application send it to Kafes")

        // Shown, it gets a Dock app: its latest state first, then its pixels, folded into one.
        router.handle(window(5, title: "Rdptray"))
        let shell = try XCTUnwrap(links.first)
        XCTAssertEqual(shell.received, [
            .window(try XCTUnwrap(windowInfo(window(5, title: "Rdptray")))),
            .pixels(id: 5, contentWidth: 1, contentHeight: 1, region: KafesRect(x: 0, y: 0, width: 1, height: 1)),
        ])

        // A hidden window of an app that already has a Dock app goes to it.
        router.handle(window(6, title: "Tray helper", shown: false))
        router.handle(.applicationID(window: 6, id: "c:\\windows\\system32\\rdpinit.exe"))
        XCTAssertEqual(shell.windowIDs, [5, 6])
        XCTAssertEqual(links.count, 1)
    }

    func testHiddenWindowsJoinTheirAppWhenItStarts() throws {
        router.handle(window(1, title: "Helper", shown: false))
        router.handle(.applicationID(window: 1, id: "paint"))
        XCTAssertTrue(links.isEmpty)

        router.handle(window(2, title: "A - Paint"))
        router.handle(.applicationID(window: 2, id: "PAINT"))
        let paint = try XCTUnwrap(links.first)
        XCTAssertEqual(Set(paint.windowIDs), [1, 2])
    }

    func testALargeHiddenWindowsPixelsArriveInBands() throws {
        // 2048 pixels wide: 16 MiB is 2048 rows, so 3000 rows make two bands.
        router.handle(window(1, title: "Big", shown: false))
        router.handle(.applicationID(window: 1, id: "big.app"))
        let rows = Data(count: 2048 * 3000 * 4)
        router.handle(.windowPixels(
            id: 1, contentWidth: 2048, contentHeight: 3000, region: KafesRect(x: 0, y: 0, width: 2048, height: 3000),
            bgra: rows
        ))
        router.handle(window(1, title: "Big"))
        let app = try XCTUnwrap(links.first)
        let bands = app.received.compactMap { command -> KafesRect? in
            if case let .pixels(_, _, _, region) = command { return region }
            return nil
        }
        XCTAssertEqual(bands, [
            KafesRect(x: 0, y: 0, width: 2048, height: 2048),
            KafesRect(x: 0, y: 2048, width: 2048, height: 952),
        ])
    }

    private func windowInfo(_ event: SessionEvent) -> RemoteWindowInfo? {
        if case let .windowUpserted(info) = event { return info }
        return nil
    }

    func testWindowWithoutAnApplicationIsShownByKafes() {
        router.handle(window(7, title: "Mystery"))
        XCTAssertTrue(local.remoteWindows.isEmpty)
        wait(0.2)
        XCTAssertEqual(local.remoteWindows.map(\.info.id), [7])
        XCTAssertTrue(links.isEmpty)
        // An answer after the timeout changes nothing.
        router.handle(.applicationID(window: 7, id: "late.app"))
        XCTAssertTrue(links.isEmpty)
    }

    func testDockAppEndsWhenItsLastWindowStaysClosed() throws {
        router.handle(window(1, title: "A - Paint"))
        router.handle(.applicationID(window: 1, id: "paint"))
        let paint = try XCTUnwrap(links.first)

        router.handle(.windowDeleted(1))
        XCTAssertEqual(paint.received.last, .deleted(1))
        // A new window within the grace period keeps the app.
        router.handle(window(2, title: "B - Paint"))
        router.handle(.applicationID(window: 2, id: "paint"))
        wait(0.2)
        XCTAssertFalse(paint.ended)

        router.handle(.windowDeleted(2))
        wait(0.2)
        XCTAssertTrue(paint.ended)
    }

    func testActivationBringsTheDockAppForwardOnlyFromKafes() throws {
        router.handle(window(1, title: "A - Paint"))
        router.handle(.applicationID(window: 1, id: "paint"))
        let paint = try XCTUnwrap(links.first)

        // The user is in an unrelated Mac app: leave the focus alone.
        router.handle(.activeWindow(1))
        XCTAssertFalse(paint.received.contains(.activate))

        // The user is in Kafes: Kafes lets the Dock app come forward.
        front = "dev.kafes.Kafes"
        router.handle(.activeWindow(1))
        XCTAssertEqual(yielded, ["app.paint"])
        XCTAssertEqual(paint.received.last, .activate)

        // The user is in another Dock app: it lets go first, and only then does Paint come
        // forward, or macOS would ignore the request.
        router.handle(window(2, title: "Calculator"))
        router.handle(.applicationID(window: 2, id: "calc"))
        let calculator = links[1]
        front = "app.calc"
        paint.received.removeAll()
        router.handle(.activeWindow(1))
        XCTAssertEqual(calculator.received.last, .yieldActivation(bundleID: "app.paint"))
        XCTAssertFalse(paint.received.contains(.activate))
        router.yielded(to: "app.paint")
        XCTAssertEqual(paint.received.last, .activate)
    }

    func testWindowsOfALostDockAppMoveToKafes() throws {
        router.handle(window(1, title: "A - Paint"))
        router.handle(.applicationID(window: 1, id: "paint"))
        router.handle(window(2, title: "B - Paint"))
        router.handle(.applicationID(window: 2, id: "paint"))
        let paint = try XCTUnwrap(links.first)
        XCTAssertTrue(local.remoteWindows.isEmpty)

        // The app got window 1, but window 2's pixels were still waiting for it.
        router.dockAppFailed(
            bundleID: paint.bundleID,
            unsent: [(.pixels(id: 2, contentWidth: 1, contentHeight: 1, region: KafesRect(x: 0, y: 0, width: 1, height: 1)), Data([1, 2, 3, 255]))]
        )
        XCTAssertEqual(Set(local.remoteWindows.map(\.info.id)), [1, 2])
        XCTAssertEqual(local.remoteWindows.first { $0.info.id == 2 }?.hasPixels, true)
        XCTAssertEqual(local.remoteWindows.first { $0.info.id == 1 }?.hasPixels, false)

        // Later events for those windows stay in Kafes.
        router.handle(pixels(1))
        XCTAssertEqual(local.remoteWindows.first { $0.info.id == 1 }?.hasPixels, true)
        XCTAssertEqual(links.count, 1)
    }

    func testFirstBigIconBecomesTheDockIcon() throws {
        router.handle(window(1, title: "A - Paint"))
        router.handle(.applicationID(window: 1, id: "paint"))
        let paint = try XCTUnwrap(links.first)
        let icon = { (big: Bool, size: Int) in
            SessionEvent.windowIcon(id: 1, big: big, width: size, height: size, rgba: Data(count: size * size * 4))
        }
        router.handle(icon(false, 16))
        router.handle(icon(false, 16))
        router.handle(icon(true, 32))
        router.handle(icon(true, 48))
        let icons = paint.received.compactMap { command -> Int? in
            if case let .icon(width, _) = command { return width } else { return nil }
        }
        XCTAssertEqual(icons, [16, 32])
    }
}

final class DockChannelTests: XCTestCase {
    func testMessagesAndPayloadsCrossTheSocket() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let kafes = DockChannel<DockRequest>(fd: fds[0])
        let app = DockChannel<DockCommand>(fd: fds[1])

        var commands: [(DockCommand, Data)] = []
        var requests: [DockRequest] = []
        let closed = expectation(description: "the app saw Kafes go away")
        app.onMessage = { commands.append(($0, $1)) }
        app.onClose = { closed.fulfill() }
        kafes.onMessage = { request, _ in requests.append(request) }
        app.start()
        kafes.start()

        let big = Data((0..<300_000).map { UInt8($0 % 251) })
        let region = KafesRect(x: 1, y: 2, width: 3, height: 4)
        kafes.send(DockCommand.pixels(id: 9, contentWidth: 640, contentHeight: 480, region: region), payload: big)
        kafes.send(DockCommand.active(nil))
        app.send(DockRequest.text("é漢"))
        app.send(DockRequest.move(id: 9, frame: region))

        let deadline = Date().addingTimeInterval(5)
        while (commands.count < 2 || requests.count < 2), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(commands.map(\.0), [
            .pixels(id: 9, contentWidth: 640, contentHeight: 480, region: region), .active(nil),
        ])
        XCTAssertEqual(commands.first?.1, big)
        XCTAssertEqual(requests, [.text("é漢"), .move(id: 9, frame: region)])

        kafes.close()
        wait(for: [closed], timeout: 5)
    }
}

final class DockAppBundleTests: XCTestCase {
    func testNamesComeFromTheTitleOrTheProgram() {
        XCTAssertEqual(DockAppBundle.displayName(title: "Untitled - Notepad", appID: "x"), "Notepad")
        XCTAssertEqual(
            DockAppBundle.displayName(title: "New tab - Work - Microsoft\u{200B} Edge", appID: "MSEdge"),
            "Microsoft Edge"
        )
        XCTAssertEqual(DockAppBundle.displayName(title: "", appID: #"C:\Windows\System32\mspaint.exe"#), "Mspaint")
        XCTAssertEqual(DockAppBundle.displayName(title: "notepad.exe (Kafes mock host)", appID: "notepad.exe"), "Notepad")
        XCTAssertEqual(DockAppBundle.displayName(title: "Calculator", appID: "Microsoft.WindowsCalculator!App"), "Calculator")
        XCTAssertEqual(DockAppBundle.displayName(title: "", appID: ""), "Windows App")
    }

    func testBundleIsWrittenOnceAndKeepsItsName() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let kafes = root.appendingPathComponent("Kafes").path
        XCTAssertTrue(FileManager.default.createFile(
            atPath: kafes, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755]
        ))
        let prepare = { (host: String, appID: String, name: String) in
            try DockAppBundle.prepare(host: host, appID: appID, name: name, root: root, executable: kafes)
        }

        let first = try prepare("PC", "App!One", "Paint/Tools")
        XCTAssertEqual(first.name, "Paint-Tools")
        XCTAssertTrue(first.bundleID.hasPrefix("dev.kafes.app."))
        let info = try XCTUnwrap(NSDictionary(contentsOf: first.url.appendingPathComponent("Contents/Info.plist")))
        XCTAssertEqual(info["CFBundleIdentifier"] as? String, first.bundleID)
        XCTAssertEqual(info[DockAppBundle.markerKey] as? Bool, true)
        // The executable is the same file as Kafes', not a copy.
        let executable = first.url.appendingPathComponent("Contents/MacOS/Kafes").path
        let inode = { (path: String) in (try? FileManager.default.attributesOfItem(atPath: path))?[.systemFileNumber] as? Int }
        XCTAssertNotNil(inode(executable))
        XCTAssertEqual(inode(executable), inode(kafes))

        // Same app, different case and a new title: the same bundle and name.
        let again = try prepare("pc", "app!one", "Renamed")
        XCTAssertEqual(again.url.resolvingSymlinksInPath(), first.url.resolvingSymlinksInPath())
        XCTAssertEqual(again.name, "Paint-Tools")

        let other = try prepare("PC", "App!Two", "Paint")
        XCTAssertNotEqual(other.bundleID, first.bundleID)
    }
}
