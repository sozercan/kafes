import CKafes
import IOSurface
import XCTest
@testable import Kafes

/// Runs the whole app below its views against the mock host, as `scripts/test-ios.sh` does.
@MainActor
final class ConnectionTests: XCTestCase {
    private var connection: Connection!

    // Not async: the main queue, which delivers the updates, would wait for them to end.
    nonisolated override func setUp() {
        MainActor.assumeIsolated {
            let suite = "ConnectionTests"
            UserDefaults().removePersistentDomain(forName: suite)
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            connection = Connection(defaults: UserDefaults(suiteName: suite)!, files: OpenedFiles(root: folder))
            Connection.settling = 0
        }
    }

    nonisolated override func tearDown() {
        MainActor.assumeIsolated { closePrograms() }
    }

    /// One of the mock hosts keeps them for the next connection.
    private func closePrograms() {
        for app in connection.apps {
            let window = connection.add(AppWindow())
            connection.show(app.id, in: window)
            connection.closeApp(in: window)
        }
        if connection.phase == .connected, !connection.isDesktop {
            wait(for: "the programs to close") { self.connection.apps.isEmpty }
        }
        connection.disconnect()
    }

    /// The runner for iPhone Duo can take seconds for each picture, where others take a fraction
    /// of one.
    private func wait(for what: @autoclosure () -> String, timeout: TimeInterval = 90, _ condition: () -> Bool,
                      file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertTrue(condition(), "Timed out waiting for \(what()). \(connection.problem?.message ?? "")", file: file, line: line)
    }

    private func connect(_ mode: ConnectionSettings.Mode, graphics: Bool = false, keeping: Bool = false, opening program: String = "", _ window: AppWindow) throws {
        let variable = graphics ? "KAFES_TEST_GRAPHICS_HOST" : keeping ? "KAFES_TEST_KEEPING_HOST" : "KAFES_TEST_HOST"
        guard let host = ProcessInfo.processInfo.environment[variable] else {
            throw XCTSkip("Set \(variable) to the address of a mock host.")
        }
        connection.connect(ConnectionSettings(host: host, username: "kafes", password: "kafes", mode: mode, startup: .saved(program), insecure: true), from: window)
        wait(for: "the connection") { self.connection.phase == .connected }
    }

    private func appWindow(_ width: CGFloat, _ height: CGFloat) -> AppWindow {
        let window = connection.add(AppWindow())
        connection.resize(window, to: PixelSize(width: width, height: height))
        return window
    }

    private func click(_ x: CGFloat, _ y: CGFloat, _ button: RemoteInput.Button = .left, in window: AppWindow) {
        let point = CGPoint(x: x, y: y)
        connection.mouseMove(to: point, in: window)
        connection.mouseButton(button, pressed: true, at: point, in: window)
        connection.mouseButton(button, pressed: false, at: point, in: window)
    }

    func testFingerPhasesMatchTheCore() {
        let phases: [Connection.Finger.Phase] = [.started, .moved, .ended, .canceled]
        XCTAssertEqual(phases.map { Int($0.rawValue) },
                       [KAFES_TOUCH_STARTED, KAFES_TOUCH_MOVED, KAFES_TOUCH_ENDED, KAFES_TOUCH_CANCELED])
    }

    func testTwoAppsInTwoWindows() throws { try exerciseApps(graphics: false) }
    func testTwoAppsInTwoWindowsWithTheirOwnSurfaces() throws { try exerciseApps(graphics: true) }

    func testPairKeepsItsAppsThroughFoldingSwappingAndASecondScene() throws {
        let first = appWindow(1200, 900)
        try connect(.apps, first)
        let pair = AppPair(id: UUID(), title: "Notes", first: "explorer.exe", second: "notepad.exe")
        XCTAssertTrue(connection.openPair(pair, in: first))
        let second = try XCTUnwrap(first.companion)
        wait(for: "both apps") { first.windowID != nil && second.windowID != nil && !first.isLaunching && !second.isLaunching }
        let explorer = try XCTUnwrap(first.windowID)
        let notepad = try XCTUnwrap(second.windowID)
        XCTAssertTrue(connection.focused === first)
        XCTAssertNotEqual(explorer, notepad)
        connection.focus(second)
        connection.resize(second, to: PixelSize(width: 900, height: 1500))
        XCTAssertTrue(connection.focused === second)
        connection.swapPanes(in: second)
        XCTAssertEqual(first.windowID, notepad)
        XCTAssertEqual(second.windowID, explorer)
        XCTAssertTrue(connection.focused === first)
        XCTAssertTrue(connection.split(first) === second)
        let scene = appWindow(1000, 800)
        XCTAssertNil(first.companion)
        XCTAssertNil(connection.split(first))
        XCTAssertEqual(scene.windowID, explorer)
        XCTAssertEqual(connection.appWindows.count, 2)
    }

    func testWindowPresentationRejectsCompositedPixelsAndDropsThemOnSourceChange() throws {
        let frame = KafesRect(x: 0, y: 0, width: 4, height: 4)
        let info = RemoteWindowInfo(id: 10, ownerID: 0, style: 0, extendedStyle: 0, showState: 1, title: "A", frame: frame, visible: frame)
        connection.handle(.windowUpserted(info))
        let app = try XCTUnwrap(connection.windows[10])
        let crop = WindowEvent.desktopCrop(id: 10, width: 4, height: 4, region: frame, bgra: Data(repeating: 255, count: 64))
        connection.handle(crop)
        XCTAssertNil(app.presentationImage())
        let mixed = app.surface
        connection.handle(.windowPixels(id: 10, contentWidth: 4, contentHeight: 4, region: KafesRect(x: 0, y: 0, width: 1, height: 1),
                                        bgra: Data(repeating: 0, count: 4)))
        XCTAssertFalse(app.surface === mixed)
        XCTAssertNotNil(app.presentationImage())
        XCTAssertEqual(app.surface?.pixel(x: 3, y: 3), 0)
        connection.handle(crop)
        XCTAssertNil(app.presentationImage())
    }

    func testMetadataAfterReconnectCannotShareThePreviousPicture() throws {
        let frame = KafesRect(x: 0, y: 0, width: 4, height: 4)
        func list(_ title: String) {
            connection.handle(.windowUpserted(RemoteWindowInfo(id: 10, ownerID: 0, style: 0, extendedStyle: 0,
                showState: 1, title: title, frame: frame, visible: frame)))
        }
        list("First app")
        connection.handle(.windowPixels(id: 10, contentWidth: 4, contentHeight: 4, region: frame,
                                        bgra: Data(repeating: 255, count: 64)))
        let app = try XCTUnwrap(connection.windows[10])
        let previous = try XCTUnwrap(app.surface)
        XCTAssertNotNil(app.presentationImage())
        connection.handle(.reconnecting("", .interruption))
        list("Another app")
        XCTAssertFalse(app.isStale)
        XCTAssertTrue(app.surface === previous)
        XCTAssertNil(app.presentationImage())
        connection.handle(.windowPixels(id: 10, contentWidth: 4, contentHeight: 4,
                                        region: KafesRect(x: 0, y: 0, width: 1, height: 1), bgra: Data(repeating: 0, count: 4)))
        XCTAssertNotNil(app.presentationImage())
        XCTAssertFalse(app.surface === previous)
        XCTAssertEqual(app.surface?.pixel(x: 3, y: 3), 0, "the first update did not cover this pixel")
    }

    func testASecondSceneTakesThePendingCompanionLaunchEvenWhenThePrimaryHasFocus() throws {
        let first = appWindow(1000, 800)
        try connect(.apps, first)
        let pane = try XCTUnwrap(connection.split(first))
        XCTAssertTrue(connection.openExpected("silent1.exe", in: pane))
        connection.focus(first)
        first.expanded = true
        XCTAssertTrue(connection.canOpenWindow)
        let scene = appWindow(1100, 800)
        XCTAssertFalse(connection.canOpenWindow)
        XCTAssertTrue(connection.focused === first)
        XCTAssertTrue(scene.isLaunching)
        XCTAssertEqual(scene.opening?.id, "silent1.exe")
        arrive(9001)
        defer { connection.handle(.windowDeleted(9001)) }
        identify(9001)
        XCTAssertEqual(scene.windowID, 9001)
        XCTAssertNil(first.windowID)
        XCTAssertNil(scene.opening)
        XCTAssertFalse(scene.isLaunching)
    }

    func testCompanionFocusFollowsItIntoItsOwnScene() throws {
        let first = appWindow(1000, 800)
        try connect(.apps, first)
        let pane = try XCTUnwrap(connection.split(first))
        connection.focus(pane)
        let scene = appWindow(900, 800)
        XCTAssertTrue(connection.focused === scene)
        XCTAssertTrue(scene.primary === scene)
        XCTAssertNil(first.companion)
    }

    func testPresentingStaysWithTheSelectedWindowAndEndsWhenItCloses() throws {
        guard let host = ProcessInfo.processInfo.environment["KAFES_TEST_GRAPHICS_HOST"] else { throw XCTSkip("Needs the graphics mock host.") }
        let first = appWindow(1000, 800)
        var settings = ConnectionSettings(host: host, username: "kafes", password: "kafes", insecure: true)
        settings.choices.extras.screen = true
        connection.connect(settings, from: first)
        wait(for: "the connection") { self.connection.phase == .connected }
        connection.launch("explorer.exe", in: first)
        wait(for: "the graphics surface") { first.windowID.flatMap { self.connection.windows[$0]?.independent } == true }
        let shared = try XCTUnwrap(first.windowID.flatMap { connection.windows[$0] })
        connection.present(shared)
        XCTAssertTrue(connection.presenting === shared)
        let other = try XCTUnwrap(connection.split(first))
        connection.launch("notepad.exe", in: other)
        wait(for: "the other app") { other.windowID != nil }
        connection.swapPanes(in: other)
        XCTAssertTrue(connection.presenting === shared)
        connection.closeApp(in: other)
        wait(for: "sharing to end") { self.connection.presenting == nil }
        XCTAssertNotNil(first.windowID)
    }

    private func exerciseApps(graphics: Bool) throws {
        let (left, right) = (appWindow(1200, 1600), appWindow(1100, 1600))
        try connect(.apps, graphics: graphics, left)

        connection.launch("explorer.exe", in: left)
        wait(for: "the first app") { left.windowID != nil }
        connection.launch("notepad.exe", in: right)
        wait(for: "the second app") { right.windowID != nil }
        XCTAssertNotEqual(left.windowID, right.windowID)
        let explorer = try XCTUnwrap(left.windowID.flatMap { connection.windows[$0] })
        let notepad = try XCTUnwrap(right.windowID.flatMap { connection.windows[$0] })

        // The one that can be resized fills its column. The other is centered in its own.
        wait(for: "the apps to take their places") {
            explorer.info.frame.cgRect == self.connection.slot(of: left)
                && notepad.info.frame.cgRect.midX == self.connection.slot(of: right).midX
        }
        XCTAssertEqual(notepad.info.frame.width, 640)
        wait(for: """
            the pictures: \(explorer.surface?.width ?? 0) wide, \(String(notepad.surface?.pixel(x: 630, y: 10) ?? 0, radix: 16)) \
            in \(notepad.info.frame)
            """) {
            explorer.surface?.width == 1200
                && shows(notepad, x: 630, y: 10, color: 0xD93025)
        }

        // The full width of the first app is drawn, not cut off by the second.
        XCTAssertEqual(explorer.presentationImage() != nil, graphics)
        wait(for: "the close box of the first app") { shows(explorer, x: 1190, y: 10, color: 0xD93025) }

        // A menu belongs to the app window of its owner.
        let slot = connection.slot(of: left)
        click(slot.minX + 300, slot.minY + 300, .right, in: left)
        wait(for: "the menu") { self.connection.picture(for: left).windows.count == 2 }
        XCTAssertEqual(connection.picture(for: right).windows.count, 1)
        XCTAssertTrue(connection.focused === left)
        click(slot.minX + 100, slot.minY + 900, in: left)
        wait(for: "the menu to close") { self.connection.picture(for: left).windows.count == 1 }

        // One that reaches out of the column can still be seen.
        XCTAssertEqual(connection.picture(for: left).reach, slot)
        click(slot.maxX - 50, slot.maxY - 50, .right, in: left)
        wait(for: "the menu at the edge") { self.connection.picture(for: left).windows.count == 2 }
        XCTAssertGreaterThan(connection.picture(for: left).reach.maxY, slot.maxY)
        XCTAssertEqual(connection.picture(for: left).source, slot)
        click(slot.minX + 100, slot.minY + 900, in: left)
        wait(for: "that menu to close") { self.connection.picture(for: left).windows.count == 1 }

        // Another size, as when an iPhone Duo is closed, moves only the app shown there.
        let other = notepad.info.frame
        connection.resize(left, to: PixelSize(width: 1400, height: 900))
        wait(for: "the new size") { explorer.surface?.width == 1400 && explorer.surface?.height == 900 }
        XCTAssertEqual(notepad.info.frame, other)

        // Swapping what the two app windows show swaps their places.
        connection.show(notepad.info.id, in: left)
        XCTAssertEqual(right.windowID, explorer.info.id)
        wait(for: "the apps to swap") {
            explorer.info.frame.cgRect == self.connection.slot(of: right)
                && notepad.info.frame.cgRect.midX == self.connection.slot(of: left).midX
        }

        connection.closeApp(in: left)
        wait(for: "the app to close") { left.windowID == nil }
        XCTAssertEqual(right.windowID, explorer.info.id)
    }

    func testAnAppCanOpenByItselfAndFillTheScreen() throws {
        let window = appWindow(1000, 800)
        try connect(.apps, keeping: true, opening: "explorer.exe", window)
        XCTAssertTrue(window.isLaunching)
        wait(for: "the app") { window.windowID.flatMap { self.connection.windows[$0]?.surface }?.width == 1000 }
        XCTAssertEqual(connection.picture(for: window).source, CGRect(x: 0, y: 0, width: 1000, height: 800))
        wait(for: "the end of the launch") { !window.isLaunching }

        // What is still open the next time is shown instead of opened twice.
        let first = window.windowID
        connection.disconnect()
        try connect(.apps, keeping: true, opening: "explorer.exe", window)
        wait(for: "the same app") { window.windowID != nil && !window.isLaunching }
        XCTAssertEqual(window.windowID, first)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 2))
        XCTAssertEqual(connection.apps.count, 1)
    }

    func testTheStartProgramWaitsForAReplacementWindow() throws {
        let first = appWindow(1000, 800)
        try connect(.apps, opening: "explorer.exe", first)
        connection.remove(first)
        let replacement = appWindow(1000, 800)
        wait(for: "the program in the new window") { replacement.windowID != nil }
        XCTAssertEqual(connection.apps.count, 1)
    }

    func testANewWindowTakesAnAppThatNoneShows() throws {
        let first = appWindow(1000, 800)
        try connect(.apps, first)
        connection.launch("notepad.exe", in: first)
        wait(for: "an app") { first.windowID != nil }
        let notepad = first.windowID
        connection.showLauncher(in: first)
        XCTAssertNil(first.windowID)
        let second = appWindow(1000, 800)
        XCTAssertEqual(second.windowID, notepad)
    }

    /// Windows takes the border of such a window off its size with every move.
    func testAWindowThatKeepsItsSizeDoesNotShrink() throws {
        let window = appWindow(1600, 900)
        try connect(.apps, window)
        var first: CGSize?
        connection.launch("charmap.exe", in: window)
        let app = { window.windowID.flatMap { self.connection.windows[$0] } }
        wait(for: "the app") {
            if first == nil { first = self.connection.windows.values.first { $0.info.title.hasPrefix("charmap") }?.info.frame.cgRect.size }
            return app()?.border != nil && app()?.border != .zero
        }
        let (size, slot) = (try XCTUnwrap(first), connection.slot(of: window))
        wait(for: "its size") { app()?.info.frame.cgRect.size == size }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 2))
        let frame = try XCTUnwrap(app()?.info.frame.cgRect)
        XCTAssertEqual(frame.size, size)
        XCTAssertEqual(frame.midX, slot.midX, accuracy: 1)
        XCTAssertEqual(frame.midY, slot.midY, accuracy: 1)
    }

    /// With both columns from the start, it can be too large for H.264.
    func testTheDesktopGetsItsOtherColumnOnceItIsConnected() throws {
        let first = appWindow(1000, 1600), second = appWindow(1000, 1600)
        try connect(.apps, graphics: true, second)
        connection.launch("notepad.exe", in: second)
        wait(for: "the app in its column") {
            let slot = self.connection.slot(of: second)
            guard slot.minX > self.connection.slot(of: first).minX, slot.maxX <= CGFloat(self.connection.desktop.width),
                  let frame = second.windowID.flatMap({ self.connection.windows[$0] })?.info.frame.cgRect else { return false }
            return slot.contains(frame) && frame.midX == slot.midX
        }
    }

    /// Windows ignores another size while it signs in, and Kafes would have to connect again.
    func testTheDesktopGrowsOnlyOnceWindowsSignedIn() throws {
        Connection.settling = 3
        defer { Connection.settling = 0 }
        // Two columns of this height are too large for H.264 on any screen.
        let first = appWindow(1000, 2400), second = appWindow(1000, 2400)
        try connect(.apps, graphics: true, second)
        let (start, connected) = (connection.desktop, Date())
        XCTAssertEqual(connection.slot(of: second), connection.slot(of: first))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.5))
        XCTAssertEqual(connection.requestedDesktop, start)
        wait(for: "a wider desktop") { self.connection.desktop.width > start.width }
        XCTAssertGreaterThan(-connected.timeIntervalSinceNow, 2.5)
        XCTAssertGreaterThan(connection.slot(of: second).minX, 0)
    }

    func testAPCWithALimitIsNotAskedForMore() throws {
        let first = appWindow(1000, 1600)
        try connect(.apps, graphics: true, first)
        let start = connection.desktop
        // It gave less when it connected.
        connection.handle(.display(.desktopReset(width: 1600, height: 1200)))
        connection.handle(.connected)
        let second = try XCTUnwrap(connection.split(first))
        XCTAssertEqual(connection.requestedDesktop, start)
        for window in [first, second] { XCTAssertEqual(connection.slot(of: window), CGRect(x: 0, y: 0, width: 1000, height: 1200)) }
        // That was the answer to an earlier request, and the one to the last comes now.
        connection.handle(.display(.desktopReset(width: UInt32(start.width), height: UInt32(start.height))))
        XCTAssertGreaterThan(try XCTUnwrap(connection.requestedDesktop).width, start.width)
    }

    /// An app window that takes the place of another starts without its size.
    func testTheWholeDesktopWaitsForTheSizeOfItsWindow() throws {
        let window = appWindow(1000, 1600)
        try connect(.desktop, window)
        let asked = try XCTUnwrap(connection.requestedDesktop)
        connection.handle(.display(.desktopReset(width: 800, height: 600)))
        connection.resize(window, to: PixelSize(width: 200, height: 200))
        connection.handle(.display(.desktopReset(width: UInt32(asked.width), height: UInt32(asked.height))))
        XCTAssertEqual(connection.requestedDesktop, asked)
        connection.remove(window)
        _ = connection.add(AppWindow())
        XCTAssertEqual(connection.requestedDesktop, asked)
    }

    /// The one that a resize takes, and all after it, start with the size asked for then.
    func testAConnectionForAnotherSizeIsNoLimit() throws {
        let first = appWindow(1000, 1600)
        try connect(.apps, graphics: true, first)
        let start = connection.desktop
        _ = try XCTUnwrap(connection.split(first))
        wait(for: "a wider desktop") { self.connection.desktop.width > start.width }
        let wide = try XCTUnwrap(connection.requestedDesktop)
        func reconnect(_ reason: SessionEvent.Reconnect) {
            connection.handle(.reconnecting("", reason))
            connection.handle(.display(.desktopReset(width: UInt32(wide.width), height: UInt32(wide.height))))
            connection.handle(.connected)
        }
        reconnect(.resize)
        connection.resize(first, to: PixelSize(width: 1000, height: 3400))
        wait(for: "a request for a larger desktop") { self.connection.requestedDesktop != wide }
        Connection.settling = 60
        defer { Connection.settling = 0 }
        reconnect(.interruption)
        XCTAssertEqual(connection.requestedDesktop, wide, "the larger one is to be asked for again")
    }

    /// A pane can keep the size of the whole window.
    func testTheDesktopGetsItsOtherColumnForASplitWindow() throws {
        let first = appWindow(1000, 1600)
        try connect(.apps, graphics: true, first)
        let width = connection.desktop.width
        let second = try XCTUnwrap(connection.split(first))
        XCTAssertEqual(connection.slot(of: second).minX, 0, "until there is room")
        wait(for: "its own column") { self.connection.slot(of: second).minX > 0 && self.connection.desktop.width > width }
    }

    /// As Outlook on the outer display of an iPhone Duo.
    func testAnAppThatDoesNotGetNarrowFillsTheScreen() throws {
        let window = appWindow(1000, 1800)
        try connect(.apps, window)
        connection.launch("wide.exe", in: window)
        wait(for: "a window with the shape of the screen") {
            let source = self.connection.picture(for: window).source
            return source.width == 1300 && source.height == 2340
        }
        // Nothing of it is past the end of a desktop with less room.
        let desktop = connection.desktop
        connection.handle(.display(.desktopReset(width: UInt32(desktop.width), height: 2000)))
        wait(for: "a window that fits the desktop") {
            self.connection.picture(for: window).source == CGRect(x: 0, y: 0, width: 1300, height: 2000)
        }
        connection.handle(.display(.desktopReset(width: UInt32(desktop.width), height: UInt32(desktop.height))))
        // The other way up, it fits.
        connection.resize(window, to: PixelSize(width: 1800, height: 1000))
        wait(for: "the whole screen") {
            window.windowID.flatMap { self.connection.windows[$0]?.info.frame.cgRect } == self.connection.slot(of: window)
        }
        XCTAssertEqual(connection.picture(for: window).source, connection.slot(of: window))
    }

    /// As a tap on its icon on the start screen does.
    func testTheAppThatTheUserConnectsForOpensOverOthers() throws {
        let window = appWindow(1000, 800)
        try connect(.apps, keeping: true, opening: "explorer.exe", window)
        wait(for: "the first app") { self.connection.apps.count == 1 }
        connection.disconnect()
        let host = try XCTUnwrap(ProcessInfo.processInfo.environment["KAFES_TEST_KEEPING_HOST"])
        connection.connect(ConnectionSettings(host: host, username: "kafes", password: "kafes", startup: .requested("notepad.exe"), insecure: true), from: window)
        wait(for: "the other app") {
            self.connection.apps.first { $0.id == window.windowID }?.title.hasPrefix("notepad.exe") == true
        }
        XCTAssertEqual(connection.apps.count, 2)
    }

    /// Windows takes all of its windows off the list, and lists them again.
    func testAnAppStaysWhenWindowsListsItsWindowsAgain() throws {
        let window = appWindow(1000, 800)
        try connect(.apps, window)
        for (count, program) in ["notepad.exe", "explorer.exe", "calc.exe"].enumerated() {
            connection.launch(program, in: window)
            wait(for: program) { self.connection.apps.count == count + 1 && !window.isLaunching }
        }
        let notepad = try XCTUnwrap(connection.apps.first { $0.title.hasPrefix("notepad.exe") }?.id)
        func listAgain() {
            let before = connection.windows[notepad]?.surface
            XCTAssertNotNil(before)
            connection.launch("silent-relist.exe", in: window)
            wait(for: "the list") { self.connection.windows[notepad]?.surface.map { $0 !== before } == true && self.connection.apps.count == 3 }
        }
        connection.launch("silent.exe", in: window)
        connection.show(notepad, in: window)
        listAgain()
        XCTAssertEqual(window.windowID, notepad)
        XCTAssertTrue(window.isLaunching, "none of them is what was started")

        connection.showLauncher(in: window)
        listAgain()
        XCTAssertNil(window.windowID, "the user went to the list of apps")
    }

    /// The list of apps in between would look as if nothing had come of the tap.
    func testTheAppThatTheUserConnectsForIsAnnounced() throws {
        let window = appWindow(1000, 800)
        guard let host = ProcessInfo.processInfo.environment["KAFES_TEST_HOST"] else { throw XCTSkip("There is no mock host.") }
        func connect(_ program: String) {
            connection.connect(ConnectionSettings(host: host, username: "kafes", password: "kafes", startup: .requested(program), insecure: true), from: window)
            wait(for: "the connection") { self.connection.phase == .connected }
            XCTAssertEqual(window.opening?.id, program)
        }
        connect("notepad.exe")
        wait(for: "the app") {
            XCTAssertTrue(window.opening != nil || window.windowID != nil)
            return window.opening == nil
        }
        XCTAssertNotNil(window.windowID)
        connection.disconnect()
        XCTAssertNil(window.opening)

        connect("silent.exe")
        connection.stopWaiting(in: window)
        XCTAssertNil(window.opening)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.5))
        XCTAssertNil(window.opening)
        XCTAssertFalse(window.isLaunching)
    }

    func testAChangeInSettingsReconnectsAndKeepsTheApps() throws {
        let window = appWindow(1000, 800)
        try connect(.apps, keeping: true, opening: "explorer.exe", window)
        wait(for: "the app") { self.connection.apps.count == 1 }
        var choices = try XCTUnwrap(connection.settings?.choices)
        choices.scalePercent = 150
        connection.reconnect(with: choices, from: window)
        XCTAssertNotEqual(connection.phase, .connected)
        wait(for: "the connection") { self.connection.phase == .connected }
        XCTAssertEqual(connection.settings?.choices.scalePercent, 150)
        wait(for: "the app from before") { self.connection.apps.first?.title.hasPrefix("explorer.exe") == true }
        XCTAssertEqual(connection.apps.count, 1)
    }

    /// Starts to connect through a real Tailcat server, which knows only the key of the tests.
    private func connectThroughTailcat(as identity: String? = nil, _ window: AppWindow) throws {
        let environment = ProcessInfo.processInfo.environment
        guard let address = environment["KAFES_TEST_TAILCAT_ADDRESS"], let known = environment["KAFES_TEST_TAILCAT_IDENTITY"],
              let port = environment["KAFES_TEST_HOST"]?.split(separator: ":").last else {
            throw XCTSkip("scripts/test-ios.sh starts a Tailcat server if there is Go.")
        }
        // There is a server, so an app without Tailcat is a mistake.
        let helper = try XCTUnwrap(Tailcat.bundledHelper)
        connection.connect(ConnectionSettings(
            // No name server knows this one, so there is no way around the tunnel.
            host: "pc.invalid:\(port)", username: "kafes", password: "kafes",
            tunnel: Tailcat.Tunnel(helper: helper, input: "\(address)\n\(identity ?? known)\n"),
            startup: .automatic("explorer.exe"), insecure: true
        ), from: window)
    }

    func testAnAppArrivesThroughTailcat() throws {
        let window = appWindow(1000, 800)
        try connectThroughTailcat(window)
        wait(for: "the connection", timeout: 120) { self.connection.phase == .connected }
        wait(for: "the app") { window.windowID.flatMap { self.connection.windows[$0]?.surface }?.width == 1000 }
        let app = try XCTUnwrap(window.windowID.flatMap { connection.windows[$0] })
        wait(for: "its picture") { shows(app, x: 990, y: 10, color: 0xD93025) }
        // And back.
        RemoteCanvas(connection: connection, appWindow: window).insertText("a")
        wait(for: "a key") { self.keys(in: app) == 1 }
        // The mock host takes one connection at a time, so this one waits for the end of the tunnel.
        connection.disconnect()
        try connect(.apps, window)
    }

    /// `scripts/test-ios-windows.sh` runs this against a PC that GitHub Actions sets up.
    func testNotepadOnRealWindows() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let host = environment["KAFES_TEST_WINDOWS_HOST"], let address = environment["KAFES_TEST_WINDOWS_ADDRESS"],
              let identity = environment["KAFES_TEST_WINDOWS_IDENTITY"], let password = environment["KAFES_TEST_WINDOWS_PASSWORD"] else {
            throw XCTSkip("There is no Windows PC.")
        }
        let window = appWindow(1000, 800)
        // Windows asks whether to save the text once Notepad closes, so leave it open.
        defer { connection.disconnect() }
        connection.connect(ConnectionSettings(
            host: host, username: "kafes", password: password, choices: Choices(scalePercent: 100, audio: false),
            tunnel: Tailcat.Tunnel(helper: try XCTUnwrap(Tailcat.bundledHelper), input: "\(address)\n\(identity)\n"),
            savesPassword: false
        ), from: window)
        wait(for: "Windows", timeout: 300) { self.connection.phase != .connecting }
        XCTAssertEqual(connection.phase, .connected, connection.problem?.message ?? "")

        connection.launch("notepad.exe", in: window)
        let notepad = { self.connection.apps.first { $0.title.hasSuffix("Notepad") } }
        wait(for: "Notepad", timeout: 300) { notepad() != nil }
        let id = try XCTUnwrap(notepad()?.id)
        // Windows can have opened something by itself.
        connection.show(id, in: window)
        let app = try XCTUnwrap(connection.windows[id])
        wait(for: "Notepad to fill the screen") {
            app.surface?.width == 1000 && app.info.frame.cgRect == self.connection.slot(of: window)
        }

        // A new window starts with what was behind it. More than a caret has to change where the
        // text goes. All of the window would take so long to read that no picture could arrive.
        func text() -> [UInt32] {
            (50..<70).flatMap { y in (4..<180).map { app.surface?.pixel(x: $0, y: y) ?? 0 } }
        }
        // Windows drops what is typed before Notepad is there.
        wait(for: "the empty page") { text().filter { $0 == 0xFFFFFF }.count > 3000 }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 3))
        let before = text()
        let canvas = RemoteCanvas(connection: connection, appWindow: window)
        canvas.insertText("Kafes on real Windows")
        wait(for: "the text") { zip(before, text()).filter { $0 != $1 }.count > 200 }
        wait(for: "the change") { notepad()?.title.hasPrefix("*") == true }
        let picture = XCTAttachment(image: try XCTUnwrap(image(app)))
        picture.name = "Notepad on real Windows"
        picture.lifetime = .keepAlways
        add(picture)

        // From Windows to iOS, and back.
        func press(_ character: Character) {
            let key = KeyCode.key(for: character)!
            let control = KeyCode.Modifier.control.rawValue
            connection.key(control, pressed: true, in: window)
            connection.key(key, pressed: true, in: window)
            connection.key(key, pressed: false, in: window)
            connection.key(control, pressed: false, in: window)
        }
        press("a")
        press("c")
        wait(for: "the copy") { UIPasteboard.general.string == "Kafes on real Windows" }
        UIPasteboard.general.string = "iOS "
        // Windows hears of it apart from the keys.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 3))
        press("v")
        press("v")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 3))
        press("a")
        press("c")
        wait(for: "the paste") { UIPasteboard.general.string == "iOS iOS " }

        // A finger, which Windows takes itself, puts the caret at the start of the line.
        wait(for: "touch") { self.connection.takesTouch }
        let slot = connection.slot(of: window)
        for (phase, time) in [(Connection.Finger.Phase.started, 0.0), (.ended, 0.08)] {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: time))
            connection.touch([Connection.Finger(id: 1, phase: phase, position: CGPoint(x: slot.minX + 6, y: slot.minY + 60),
                                                time: CACurrentMediaTime())], in: window)
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 2))
        canvas.insertText("X")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 2))
        press("a")
        press("c")
        wait(for: "the text after a touch") { UIPasteboard.general.string == "XiOS iOS " }

        // With icons that are large enough for the start screen.
        let explorer = { self.connection.installed?.apps.first { $0.program == "explorer.exe" } }
        wait(for: "the list of apps", timeout: 120) { self.connection.installed?.answered == true }
        XCTAssertEqual(explorer()?.icon.flatMap(UIImage.init(data:))?.size.width, 96)

        // One that keeps its size.
        connection.launch("charmap.exe", in: window)
        let map = { self.connection.windows.values.first { $0.info.title == "Character Map" } }
        var first: CGSize?
        wait(for: "Character Map", timeout: 120) {
            if first == nil, map()?.surface != nil { first = map()?.info.frame.cgRect.size }
            return first != nil && window.windowID == map()?.info.id
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 5))
        XCTAssertEqual(map()?.info.frame.cgRect.size, first)
        print("The border of Character Map: \(map()?.border ?? .zero)")
        XCTAssertEqual(connection.phase, .connected, connection.problem?.message ?? "")
    }

    private func image(_ app: RemoteWindow) -> UIImage? {
        guard let pixels = app.surface?.storage, pixels.lock(options: .readOnly, seed: nil) == 0 else { return nil }
        let data = Data(bytes: pixels.baseAddress, count: pixels.bytesPerRow * pixels.height)
        pixels.unlock(options: .readOnly, seed: nil)
        return CGDataProvider(data: data as CFData).flatMap {
            CGImage(width: pixels.width, height: pixels.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: pixels.bytesPerRow,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                    provider: $0, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }.map { UIImage(cgImage: $0) }
    }

    func testAPCThatDoesNotKnowTheDeviceSaysSo() throws {
        let window = appWindow(1000, 800)
        let stranger = try XCTUnwrap(TailcatTunnel.isAvailable ? TailcatTunnel.run(.generate) : "")
        try connectThroughTailcat(as: stranger, window)
        wait(for: "the refusal", timeout: 120) { self.connection.phase == .disconnected }
        let message = try XCTUnwrap(connection.problem?.message)
        XCTAssertTrue(message.contains("Tailcat timed out"), message)
        XCTAssertTrue(connection.windows.isEmpty)
    }

    /// The Windows app of one app window can be behind the margin of another one.
    func testTheMarginOfASmallAppBelongsToNoOther() throws {
        let (small, other) = (appWindow(1600, 900), appWindow(1000, 800))
        try connect(.apps, small)
        connection.launch("notepad.exe", in: small)
        wait(for: "the small app") { small.windowID != nil }
        connection.launch("explorer.exe", in: other)
        wait(for: "the other app") {
            other.windowID.flatMap { self.connection.windows[$0] }?.info.frame.cgRect == self.connection.slot(of: other)
        }
        let app = try XCTUnwrap(other.windowID)
        let slot = connection.slot(of: other)
        // The close box of the other app.
        click(slot.maxX - 10, slot.minY + 10, in: small)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1))
        XCTAssertEqual(other.windowID, app)
        XCTAssertTrue(connection.focused === other)
        click(slot.maxX - 10, slot.minY + 10, in: other)
        wait(for: "the other app to close") { self.connection.windows[app] == nil }
    }

    /// A third window of Kafes shares the first column, so its app covers the other one there.
    func testAPressRaisesTheAppThatIsSeen() throws {
        let (first, third) = (appWindow(1000, 800), { _ = self.appWindow(1000, 800); return self.appWindow(1000, 800) }())
        try connect(.apps, first)
        XCTAssertEqual(connection.slot(of: third), connection.slot(of: first))
        connection.launch("explorer.exe", in: first)
        wait(for: "the app below") {
            first.windowID.flatMap { self.connection.windows[$0] }?.info.frame.cgRect == self.connection.slot(of: first)
        }
        connection.launch("notepad.exe", in: third)
        wait(for: "the app above") {
            third.windowID.flatMap { self.connection.windows[$0] }?.info.frame.cgRect.midX == self.connection.slot(of: third).midX
        }
        let (below, above) = (try XCTUnwrap(first.windowID), try XCTUnwrap(third.windowID))
        wait(for: "their order") { self.connection.apps.map(\.id) == [above, below] }
        // Where the upper one has its close box.
        let frame = try XCTUnwrap(connection.windows[above]?.info.frame.cgRect)
        click(frame.maxX - 10, frame.minY + 10, in: first)
        wait(for: "the app to come up") { self.connection.apps.map(\.id) == [below, above] }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1))
        XCTAssertNotNil(connection.windows[above], "it was not clicked")
    }

    private func document() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        try Data("text".utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testATitleTellsWhichFileIsOpen() {
        for title in ["Notes.txt - Notepad", "*notes.txt - Notepad", "Notes - Word", "● Notes.txt - Code", "Notes.txt"] {
            XCTAssertTrue(Connection.title(title, names: "Notes.txt"), title)
        }
        for title in ["Untitled - Notepad", "Notes 2.txt - Notepad", "My Notes.txt - Notepad", "Notepad", ""] {
            XCTAssertFalse(Connection.title(title, names: "Notes.txt"), title)
        }
    }

    func testAFileWaitsForAConnectionThatCanOpenIt() throws {
        let (window, file) = (appWindow(1000, 800), try document())
        connection.open([file], in: window)
        XCTAssertEqual(connection.waitingFiles, [file])

        // The desktop cannot, and says so.
        try connect(.desktop, window)
        XCTAssertNotNil(connection.problem)
        XCTAssertEqual(connection.waitingFiles, [file])
        connection.disconnect()
        connection.problem = nil

        // Instead of the program that would start otherwise.
        try connect(.apps, opening: "notepad.exe", window)
        wait(for: "the program of the file") { self.connection.apps.contains { $0.title.hasPrefix("explorer.exe") } }
        XCTAssertTrue(connection.waitingFiles.isEmpty)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.5))
        XCTAssertEqual(connection.apps.count, 1)
        XCTAssertNil(connection.problem)
    }

    func testAFileCanOpenInAReplacementWindow() throws {
        let (window, file) = (appWindow(1000, 800), try document())
        try connect(.apps, window)
        connection.open([file], in: window)
        // The copy finishes on the main queue, after both changes.
        connection.remove(window)
        let replacement = appWindow(1000, 800)
        wait(for: "the program of the file") { replacement.windowID != nil }
        XCTAssertNil(connection.problem)
    }

    func testAFileDoesNotGoToTheNextConnection() throws {
        let (window, file) = (appWindow(1000, 800), try document())
        try connect(.apps, window)
        // Kafes still copies it when the connection ends.
        connection.open([file], in: window)
        connection.disconnect()
        try connect(.apps, window)
        wait(for: "the message") { self.connection.problem != nil }
        XCTAssertTrue(connection.problem?.title.contains(file.lastPathComponent) == true)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1))
        XCTAssertTrue(connection.apps.isEmpty)
    }

    func testTheDesktopFollowsTheScreen() throws {
        let window = appWindow(1000, 700)
        try connect(.desktop, window)
        wait(for: "the desktop") { self.connection.windows[0]?.surface?.width == 1000 }
        XCTAssertEqual(connection.picture(for: window).source, CGRect(x: 0, y: 0, width: 1000, height: 700))
        connection.resize(window, to: PixelSize(width: 1400, height: 900))
        wait(for: "the new size") {
            self.connection.windows[0]?.surface?.width == 1400 && self.connection.windows[0]?.surface?.height == 900
        }
        XCTAssertEqual(connection.phase, .connected)
    }

    func testPicturesPauseWhileNobodyLooks() throws {
        let window = appWindow(1000, 800)
        // iOS asks for the microphone in front of the app, for example.
        connection.enteredBackground()
        try connect(.apps, window)
        connection.launch("explorer.exe", in: window)
        wait(for: "the app") { window.windowID != nil }
        let app = try XCTUnwrap(window.windowID.flatMap { connection.windows[$0] })
        let isShown = { self.shows(app, x: 990, y: 10, color: 0xD93025) }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1))
        XCTAssertFalse(isShown())
        connection.becameActive()
        wait(for: "the picture") { isShown() }

        connection.enteredBackground()
        connection.text("a", in: window)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1))
        XCTAssertEqual(keys(in: app), 0)
        connection.becameActive()
        wait(for: "what changed meanwhile") { self.keys(in: app) == 1 }
        XCTAssertTrue(connection.windows[app.info.id] === app, "it is the same connection")
        XCTAssertEqual(connection.phase, .connected)
    }

    func testRepeatingKeyEndsWithItsModifierOrReplacement() {
        let canvas = RemoteCanvas(connection: connection, appWindow: appWindow(1000, 800))
        XCTAssertTrue(canvas.keyDown(.keyboardC, flags: .command))
        XCTAssertFalse(canvas.keyUp(.keyboardLeftShift))
        XCTAssertTrue(canvas.keyUp(.keyboardC))
        XCTAssertTrue(canvas.keyDown(.keyboardC, flags: .control))
        XCTAssertFalse(canvas.keyUp(.keyboardLeftControl))
        XCTAssertFalse(canvas.keyUp(.keyboardC))
        XCTAssertTrue(canvas.keyDown(.keyboardLeftArrow, flags: []))
        XCTAssertTrue(canvas.keyDown(.keyboardRightArrow, flags: []))
        XCTAssertFalse(canvas.keyUp(.keyboardLeftArrow))
        XCTAssertTrue(canvas.keyUp(.keyboardRightArrow))
        XCTAssertFalse(canvas.keyDown(.keyboardRightAlt, flags: .alternate))
        XCTAssertFalse(canvas.keyDown(.keyboardC, flags: .alternate))
        XCTAssertFalse(canvas.keyUp(.keyboardRightAlt))
    }

    func testKeysReachWindows() throws {
        let window = appWindow(1000, 800)
        try connect(.apps, window)
        connection.launch("explorer.exe", in: window)
        wait(for: "the app") {
            window.windowID.flatMap { self.connection.windows[$0]?.surface }?.width == 1000
        }
        let app = try XCTUnwrap(window.windowID.flatMap { connection.windows[$0] })
        let canvas = RemoteCanvas(connection: connection, appWindow: window)
        func squares() -> Int { keys(in: app) }
        XCTAssertEqual(squares(), 0)
        canvas.insertText("é")
        wait(for: "text") { squares() == 1 }
        XCTAssertEqual(squares(), 1)
        canvas.insertText("\n")
        wait(for: "Return") { squares() == 2 }
        XCTAssertEqual(squares(), 2)
        canvas.deleteBackward()
        wait(for: "Delete") { squares() == 3 }
        XCTAssertEqual(squares(), 3)

        // Ctrl on the bar is a key of its own, for the next key only.
        canvas.perform(.modifier(.control))
        XCTAssertEqual(canvas.sticky, [.control])
        canvas.insertText("c")
        wait(for: "Ctrl and C") { squares() == 5 }
        XCTAssertEqual(squares(), 5)
        XCTAssertEqual(canvas.sticky, [])
        canvas.insertText("c")
        wait(for: "C alone") { squares() == 6 }
        XCTAssertEqual(squares(), 6)

        canvas.perform(.modifier(.control))
        connection.disconnect()
        XCTAssertTrue(canvas.sticky.isEmpty)
    }

    /// Whether a pixel has `color`, give or take what a lossy codec changes.
    private func shows(_ app: RemoteWindow, x: Int, y: Int, color: UInt32) -> Bool {
        guard let pixel = app.surface?.pixel(x: x, y: y) else { return false }
        return [0, 8, 16].allSatisfy { shift in
            abs(Int((pixel >> shift) & 0xFF) - Int((color >> shift) & 0xFF)) <= 16
        }
    }

    /// The mock host draws a square for each key a window got. Looks at the middle of each.
    private func keys(in app: RemoteWindow) -> Int {
        (0..<20).prefix { shows(app, x: 18 + 16 * $0, y: 46, color: 0x333A45) }.count
    }

    /// Opens a program in each window, and waits until they fill their columns.
    private func openTwo() throws -> (AppWindow, RemoteWindow, AppWindow, RemoteWindow) {
        let (left, right) = (appWindow(1000, 800), appWindow(1000, 800))
        try connect(.apps, left)
        // The first window to arrive belongs to the first request, not to the first app window.
        connection.launch("explorer.exe", in: right)
        connection.launch("explorer.exe", in: left)
        wait(for: "both apps") { left.windowID != nil && right.windowID != nil }
        let (first, second) = (try XCTUnwrap(right.windowID), try XCTUnwrap(left.windowID))
        XCTAssertLessThan(first, second)
        let shown = (left, try XCTUnwrap(connection.windows[second]), right, try XCTUnwrap(connection.windows[first]))
        wait(for: "their pictures") {
            shows(shown.1, x: 990, y: 10, color: 0xD93025) && shows(shown.3, x: 990, y: 10, color: 0xD93025)
        }
        return shown
    }

    func testKeysGoToTheAppThatIsShown() throws {
        let (left, leftApp, right, rightApp) = try openTwo()
        // Without a click before, Windows still has another one active.
        for (window, app) in [(left, leftApp), (right, rightApp), (left, leftApp)] {
            let before = (keys(in: leftApp), keys(in: rightApp))
            RemoteCanvas(connection: connection, appWindow: window).insertText("a")
            wait(for: "the key") { (self.keys(in: leftApp), self.keys(in: rightApp)) != before }
            XCTAssertEqual(keys(in: app), (app === leftApp ? before.0 : before.1) + 1)
        }
        // The list of programs types nowhere.
        connection.showLauncher(in: right)
        let before = (keys(in: leftApp), keys(in: rightApp))
        RemoteCanvas(connection: connection, appWindow: right).insertText("a")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.5))
        XCTAssertTrue((keys(in: leftApp), keys(in: rightApp)) == before)
    }

    func testADraggedWindowMovesOnceItIsLetGo() throws {
        let (left, _, _, dragged) = try openTwo()
        let slot = connection.slot(of: left)
        let start = CGPoint(x: slot.minX + 300, y: slot.minY + 300)
        let end = CGPoint(x: start.x + 40, y: start.y + 30)
        let moved = dragged.info.frame.offset(dx: 40, dy: 30)
        let request = WindowEvent.moveSize(id: dragged.info.id, .move(grabX: 0, grabY: 0))
        connection.mouseMove(to: start, in: left)
        connection.mouseButton(.left, pressed: true, at: start, in: left)
        connection.handle(request)
        // Another button does not let go of it.
        connection.mouseButton(.middle, pressed: true, at: start, in: left)
        connection.mouseButton(.middle, pressed: false, at: start, in: left)
        connection.mouseMove(to: end, in: left)
        connection.mouseButton(.left, pressed: false, at: end, in: left)
        wait(for: "the window to move") { dragged.info.frame == moved }
        // This one came too late, and the next click is not for that window.
        connection.handle(request)
        click(start.x, start.y, in: left)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1))
        XCTAssertEqual(dragged.info.frame, moved)
    }

    func testAWindowThatComesBackCannotShowAnAppTwice() throws {
        let (left, leftApp, right, rightApp) = try openTwo()
        connection.remove(right)
        let replacement = appWindow(1000, 800)
        XCTAssertEqual(replacement.windowID, rightApp.info.id)
        XCTAssertTrue(connection.add(right) === right)
        XCTAssertNil(right.windowID)
        XCTAssertEqual(left.windowID, leftApp.info.id)
        XCTAssertEqual(replacement.windowID, rightApp.info.id)
    }

    func testAHeldKeyStaysWithItsApp() throws {
        let (left, leftApp, right, rightApp) = try openTwo()
        let space: UInt16 = 0x39
        connection.key(space, pressed: true, in: left)
        wait(for: "the key") { self.keys(in: leftApp) == 1 }
        XCTAssertTrue(connection.repeatKey(space, for: leftApp.info.id, in: left))
        wait(for: "the key again") { self.keys(in: leftApp) == 2 }
        // The user goes on in the other one, or it takes the place of the first.
        connection.focus(right)
        XCTAssertFalse(connection.repeatKey(space, for: leftApp.info.id, in: left))
        connection.show(rightApp.info.id, in: left)
        XCTAssertFalse(connection.repeatKey(space, for: leftApp.info.id, in: left))
        connection.key(space, pressed: false, in: left)
    }

    // MARK: Windows that come in another order than their programs were started

    /// Starts a program in each of two app windows, and gives the test their windows to make.
    private func withSilentPrograms(_ body: (_ left: AppWindow, _ right: AppWindow) -> Void) throws {
        let (left, right) = (appWindow(1000, 800), appWindow(1000, 800))
        try connect(.apps, left)
        connection.launch("silent1.exe", in: left)
        connection.launch("silent2.exe", in: right)
        XCTAssertTrue(left.isLaunching && right.isLaunching)
        body(left, right)
        XCTAssertFalse(left.isLaunching || right.isLaunching)
        for id: UInt32 in [9001, 9002] { connection.handle(.windowDeleted(id)) }
    }

    /// A window and the desktop show pictures, and do not hold them in the background.
    func testPicturesReachTheirWindowAndGoInTheBackground() throws {
        defer { PictureRenderer.isInBackground = false }
        for id: UInt32 in [9001, 0] {
            if id != 0 { arrive(id) }
            let all = KafesRect(x: 0, y: 0, width: 64, height: 48)
            connection.handle(.windowPixels(id: id, contentWidth: 64, contentHeight: 48, region: all, bgra: Data(repeating: 255, count: 64 * 48 * 4)))
            let window = try XCTUnwrap(connection.windows[id]), surface = try XCTUnwrap(window.surface)
            func show(_ seed: Int, _ regions: [KafesRect], width: Int = 64) throws -> WindowPicture {
                let picture = try WindowPictureTests.picture(WindowPictureTests.buffer(width: 64, height: 48, seed: seed), mapped: (64, 48), isOpaque: true)
                connection.handle(.windowPicture(id: id, contentWidth: width, contentHeight: 48, PictureUpdate(picture, regions: regions)))
                return picture
            }

            let parts = [KafesRect(x: 0, y: 0, width: 64, height: 20), KafesRect(x: 8, y: 30, width: 20, height: 10)]
            let expected = try XCTUnwrap(WindowSurface(width: 64, height: 48))
            expected.write(region: all, bgra: surface.bgra(rows: 0..<48))
            let paints = window.paints
            XCTAssertTrue(expected.show(try show(1, parts), in: parts.map(\.cgRect)))
            XCTAssertEqual(window.paints, paints + 2, "each part is drawn")
            XCTAssertEqual(surface.bgra(rows: 0..<48), expected.bgra(rows: 0..<48))

            _ = try show(2, [all], width: 65)
            _ = try show(2, [KafesRect(x: 1, y: 0, width: 64, height: 48)])
            XCTAssertEqual(window.paints, paints + 2, "they do not fit")
            XCTAssertEqual(surface.bgra(rows: 0..<48), expected.bgra(rows: 0..<48))

            weak var held: WindowPicture?
            try autoreleasepool {
                let picture = try show(3, [all])
                held = picture
                XCTAssertTrue(expected.show(picture, in: [all.cgRect]))
                expected.settlePictures()
            }
            XCTAssertEqual(held == nil, PictureRenderer.shared == nil)
            connection.enteredBackground()
            XCTAssertNil(held)
            XCTAssertNil(PictureRenderer.current)
            XCTAssertEqual(surface.bgra(rows: 0..<48), expected.bgra(rows: 0..<48))

            // One that was on its way.
            try autoreleasepool {
                let picture = try show(4, [all])
                held = picture
                XCTAssertTrue(expected.show(picture, in: [all.cgRect]))
                expected.settlePictures()
            }
            connection.willSuspend()
            XCTAssertNil(held)
            XCTAssertEqual(surface.bgra(rows: 0..<48), expected.bgra(rows: 0..<48))
            connection.becameActive()
            XCTAssertTrue(PictureRenderer.current === PictureRenderer.shared)
        }
    }

    private func arrive(_ id: UInt32, title: String = "Silent") {
        let frame = KafesRect(x: 10, y: 10, width: 300, height: 200)
        connection.handle(.windowUpserted(RemoteWindowInfo(
            id: id, ownerID: 0, style: 0x10CF_0000, extendedStyle: 0, showState: 5, title: title, frame: frame, visible: frame
        )))
    }

    /// Windows says that a window belongs to the program with the same number.
    private func identify(_ id: UInt32) {
        connection.handle(.applicationID(window: id, id: #"C:\Programs\silent"# + "\(id - 9000).exe"))
    }

    func testAWindowGoesWhereItsProgramWasStarted() throws {
        try withSilentPrograms { left, right in
            arrive(9002)
            XCTAssertEqual(left.windowID, 9002, "it is taken for the first one")
            identify(9002)
            XCTAssertEqual([left.windowID, right.windowID], [nil, 9002])
            XCTAssertTrue(left.isLaunching)
            XCTAssertFalse(right.isLaunching)
            arrive(9001)
            identify(9001)
            XCTAssertEqual([left.windowID, right.windowID], [9001, 9002])
        }
    }

    func testWindowsChangePlacesOnceTheirProgramsAreKnown() throws {
        try withSilentPrograms { left, right in
            arrive(9002)
            arrive(9001)
            XCTAssertEqual([left.windowID, right.windowID], [9002, 9001])
            identify(9002)
            identify(9001)
            XCTAssertEqual([left.windowID, right.windowID], [9001, 9002])
        }
    }

    func testAFailureNamesWhatDidNotOpen() throws {
        try withSilentPrograms { left, right in
            // Before the answers of the mock host, which come here later.
            connection.handle(.launchResult(program: "silent1.exe", failure: nil))
            connection.handle(.launchResult(program: "SILENT2.EXE", failure: "It is not there."))
            XCTAssertTrue(left.isLaunching)
            XCTAssertFalse(right.isLaunching)
            wait(for: "the message") { self.connection.problem != nil }
            XCTAssertTrue(connection.problem?.title.lowercased().contains("silent2") == true)
            connection.problem = nil
            arrive(9001)
        }
    }

    func testAFailedProgramWaitsForNoOtherWindow() throws {
        try withSilentPrograms { left, right in
            // The window of the second one is taken for the first, which then fails.
            arrive(9002)
            connection.handle(.launchResult(program: "silent1.exe", failure: "It is not there."))
            identify(9002)
            XCTAssertEqual([left.windowID, right.windowID], [nil, 9002])
        }
    }

    func testAProgramThatIsOpenAndBringsNoOtherWindowIsShown() throws {
        try withSilentPrograms { left, right in
            arrive(9001)
            identify(9001)
            connection.showLauncher(in: left)
            XCTAssertTrue(connection.launch("silent1.exe", in: left))
            XCTAssertNil(left.windowID, "another window can still come")
            wait(for: "the open one") { left.windowID == 9001 }
            XCTAssertFalse(left.isLaunching)
            XCTAssertTrue(right.isLaunching)
            arrive(9002)
            XCTAssertEqual([left.windowID, right.windowID], [9001, 9002])
        }
    }

    func testATappedNotificationWaitsForItsPC() throws {
        let window = appWindow(1000, 800)
        let host = try XCTUnwrap(ProcessInfo.processInfo.environment["KAFES_TEST_HOST"])
        let pc = ConnectionSettings(host: host, username: "kafes", password: "").destination
        // iOS started Kafes for the tap, or the user connects to another PC first.
        for (tapped, opens) in [(pc, true), ("me@another", false)] {
            connection.openApp(id: "Contoso.Notes_1abc!Main", on: tapped)
            try connect(.apps, window)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 3))
            XCTAssertEqual(!connection.apps.isEmpty, opens, tapped)
            closePrograms()
        }
    }

    func testAConsoleOfKafesDoesNotKeepTheKeyboard() throws {
        try withSilentPrograms { _, _ in
            arrive(9001)
            connection.handle(.activeWindow(9001))
            arrive(9002)
            // It can be anything until Windows says what it is.
            connection.windows[9002].map { $0.isHeld = true }
            connection.handle(.activeWindow(9002))
            XCTAssertEqual(connection.active, 9002)
            connection.handle(.applicationID(window: 9002, id: #"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"#))
            XCTAssertEqual(connection.active, 9001)
            // The user starts another program meanwhile, which gets it.
            connection.handle(.applicationID(window: 9002, id: #"C:\Programs\silent2.exe"#))
            connection.handle(.activeWindow(9002))
            XCTAssertEqual(connection.active, 9002)
        }
    }

    func testAConsoleCanTakeFocusBeforeWindowsListsIt() throws {
        try withSilentPrograms { _, _ in
            arrive(9001)
            connection.handle(.activeWindow(9001))
            connection.handle(.activeWindow(9002))
            arrive(9002)
            connection.windows[9002]?.isHeld = true
            connection.handle(.applicationID(window: 9002, id: #"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"#))
            XCTAssertEqual(connection.active, 9001)
        }
    }

    func testAnAppIdentifiedAfterTakingFocusGetsTheKeyboardBack() throws {
        try withSilentPrograms { _, _ in
            arrive(9001)
            connection.windows[9001]?.isHeld = true
            connection.handle(.activeWindow(9001))
            identify(9001)
            arrive(9002)
            connection.windows[9002]?.isHeld = true
            connection.handle(.activeWindow(9002))
            connection.handle(.applicationID(window: 9002, id: #"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"#))
            XCTAssertEqual(connection.active, 9001)
        }
    }

    func testNoWindowGoesToAnAppWindowThatIsClosed() throws {
        try withSilentPrograms { left, right in
            arrive(9002)
            connection.remove(left)
            identify(9002)
            XCTAssertEqual(right.windowID, 9002)
            arrive(9001)
            identify(9001)
            XCTAssertEqual(right.windowID, 9001, "the other one is in the list of open apps")
        }
    }

    func testAProgramCanBeKnownBeforeItsTitle() throws {
        try withSilentPrograms { left, right in
            arrive(9002, title: "")
            identify(9002)
            XCTAssertEqual([left.windowID, right.windowID], [nil, nil])
            arrive(9002)
            XCTAssertEqual([left.windowID, right.windowID], [nil, 9002])
            arrive(9001)
            XCTAssertEqual([left.windowID, right.windowID], [9001, 9002])
        }
    }

    func testWindowsStayWhereTheUserPutThem() throws {
        try withSilentPrograms { left, right in
            arrive(9002)
            connection.show(9002, in: right)
            identify(9002)
            XCTAssertEqual([left.windowID, right.windowID], [nil, 9002])
            arrive(9001)
            XCTAssertEqual([left.windowID, right.windowID], [9001, 9002])
        }
        connection.disconnect()
        for window in connection.appWindows { connection.remove(window) }
        try withSilentPrograms { left, right in
            arrive(9002)
            arrive(9001)
            connection.show(9002, in: right)
            identify(9002)
            identify(9001)
            XCTAssertEqual([left.windowID, right.windowID], [9001, 9002])
        }
    }

    func testTheTrackpadStartsInItsOwnWindow() throws {
        let (left, _, right, _) = try openTwo()
        try checkTrackpad(in: left)
        try checkTrackpad(in: right)
    }

    private final class TrackpadPan: UIPanGestureRecognizer {
        private var fingers = 0
        private var offset = CGPoint.zero
        private var speed = CGPoint.zero
        private var delivered: XCTestExpectation?
        override var numberOfTouches: Int { fingers }
        override func velocity(in view: UIView?) -> CGPoint { speed }

        override func translation(in view: UIView?) -> CGPoint {
            delivered?.fulfill()
            return offset
        }

        func send(_ phase: State, fingers: Int, by offset: CGPoint, velocity: CGPoint = .zero) {
            self.fingers = fingers
            speed = velocity
            self.offset = offset
            // UIKit may defer the action. Wait for the pad to consume this sample.
            let sample = XCTestExpectation(description: "trackpad pan")
            delivered = sample
            state = phase
            XCTAssertEqual(XCTWaiter.wait(for: [sample], timeout: 2), .completed)
            delivered = nil
        }
    }

    func testTrackpadScrollsWithTwoFingersWithoutMovingThePointer() throws {
        let window = appWindow(1000, 800)
        try connect(.apps, graphics: true, window)
        connection.launch("redraw.exe", in: window)
        wait(for: "the app") { window.windowID != nil }
        let app = try XCTUnwrap(window.windowID.flatMap { connection.windows[$0] })
        // The mock shifts the gradient by 64 rows for each vertical wheel event.
        wait(for: "the gradient") { shows(app, x: 100, y: 64, color: 0xC04020) }
        try checkTrackpad(in: window) { canvas in
            let reference = CanvasReference()
            reference.canvas = canvas
            let pan = TrackpadPan()
            let pad = TrackpadView.Pad(canvas: reference, pan: pan)
            canvas.window?.addSubview(pad)
            XCTAssertEqual(pan.minimumNumberOfTouches, 1)
            XCTAssertEqual(pan.maximumNumberOfTouches, 2)
            let swipe = CGPoint(x: 0, y: -75)
            pan.send(.began, fingers: 2, by: .zero)
            pan.send(.ended, fingers: 0, by: swipe)
            wait(for: "the first scroll", timeout: 5) { shows(app, x: 100, y: 64, color: 0xC08020) }

            pan.send(.began, fingers: 1, by: CGPoint(x: 12, y: 0))
            pan.send(.changed, fingers: 2, by: swipe)
            let flick = CGPoint(x: 0, y: -1000)
            pan.send(.changed, fingers: 1, by: swipe, velocity: flick)
            pan.send(.ended, fingers: 0, by: swipe, velocity: flick)
            wait(for: "the second scroll", timeout: 5) { shows(app, x: 100, y: 64, color: 0xC0C020) }
            // Let the display link run with the pointer still over the gradient.
            let deadline = Date(timeIntervalSinceNow: 0.25)
            while Date() < deadline, shows(app, x: 100, y: 64, color: 0xC0C020) {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            }
            XCTAssertTrue(shows(app, x: 100, y: 64, color: 0xC0C020), "the last finger must not start momentum")
        }
        let menu = try XCTUnwrap(connection.picture(for: window).windows.last?.info.frame.cgRect)
        XCTAssertGreaterThan(menu.minX, app.info.frame.cgRect.midX)
        XCTAssertEqual(menu.minY, app.info.frame.cgRect.midY, accuracy: 1)
    }

    private func checkTrackpad(in window: AppWindow, pan: (RemoteCanvas) -> Void = { _ in }) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let screen = UIWindow(windowScene: scene)
        let canvas = RemoteCanvas(connection: connection, appWindow: window)
        canvas.frame = CGRect(x: 0, y: 0, width: 500, height: 400)
        screen.addSubview(canvas)
        screen.isHidden = false
        defer { screen.isHidden = true }
        wait(for: "the picture") { canvas.accessibilityValue?.hasPrefix("1000×800") == true }
        pan(canvas)
        canvas.tapPointer(.right)
        wait(for: "the menu") { self.connection.picture(for: window).windows.count == 2 }
        XCTAssertTrue(connection.focused === window)
    }

    func testTheMarginOfTheDesktopIsNotItsEdge() throws {
        let (first, second) = (appWindow(1000, 700), appWindow(1000, 700))
        try connect(.desktop, first)
        wait(for: "the desktop") { self.connection.windows[0]?.surface?.width == 1000 }
        connection.focus(second)
        click(-50, 300, in: first)
        click(500, 760, in: first)
        XCTAssertTrue(connection.focused === second, "nothing was pressed")
        // A key is for the desktop also without a click, and goes on for as long as it is held.
        connection.key(0x39, pressed: true, in: first)
        XCTAssertTrue(connection.repeatKey(0x39, for: first.windowID, in: first))
        connection.key(0x39, pressed: false, in: first)
        connection.focus(second)
        // The pointer cannot go further than the screen.
        click(1000, 300, in: first)
        XCTAssertTrue(connection.focused === first)
    }

    func testTheDesktopMovesToAnotherWindow() throws {
        let (first, second) = (appWindow(1000, 700), appWindow(1200, 900))
        try connect(.desktop, second)
        wait(for: "the desktop") { self.connection.windows[0]?.surface?.width == 1000 }
        XCTAssertTrue(connection.desktopWindow === first)
        connection.remove(first)
        wait(for: "the size of the other window") { self.connection.windows[0]?.surface?.width == 1200 }
        XCTAssertFalse(connection.picture(for: second).windows.isEmpty)
    }

    func testAPCKeepsWhatItGetsUntilItsLastUserIsRemoved() {
        let defaults = UserDefaults(suiteName: "ConnectionTests")!
        let (mine, other) = (SavedPC(host: "Office", username: "me", domain: ""), SavedPC(host: "OFFICE", username: "you", domain: ""))
        for pc in [mine, other] { pc.save(in: defaults) }
        let shared = DeviceSharing(microphone: true, camera: true)
        shared.save(host: "Office", tailcat: true, defaults: defaults)
        ClipboardMode.full.save(for: "Office", defaults: defaults)
        connection.setExtras(.init(printer: true), host: "Office", tailcat: false)

        connection.forget(mine)
        XCTAssertNil(connection.problem)
        XCTAssertEqual(connection.savedPCs, [other])
        XCTAssertEqual(DeviceSharing(host: "office", tailcat: true, defaults: defaults), shared)
        XCTAssertEqual(ClipboardMode.saved(for: "office", defaults: defaults), .full)
        XCTAssertTrue(connection.extras(host: "office", tailcat: false).printer)

        connection.forget(other)
        XCTAssertEqual(connection.savedPCs, [])
        XCTAssertEqual(DeviceSharing(host: "office", tailcat: true, defaults: defaults), DeviceSharing(), "another PC can get this name")
        XCTAssertEqual(ClipboardMode.saved(for: "office", defaults: defaults), .text)
        XCTAssertFalse(connection.extras(host: "office", tailcat: false).printer)
    }

    func testAPairingThatDidNotWorkYetStaysWithItsPCAndUser() {
        let window = appWindow(1000, 800)
        let tunnel = Tailcat.Tunnel(helper: URL(fileURLWithPath: "/"), input: "", pendingPairing: "tcnew")
        connection.connect(ConnectionSettings(host: "Desk-42", username: "Me", password: "", tunnel: tunnel, insecure: true), from: window)
        connection.disconnect()
        XCTAssertEqual(connection.unsavedPairing(for: "desk-42"), "tcnew")
        XCTAssertEqual(connection.unsavedPairing(for: "desk-42", username: "me"), "tcnew")
        XCTAssertNil(connection.unsavedPairing(for: "desk-42", username: "you"))
        XCTAssertNil(connection.unsavedPairing(for: "desk-43"))

        // The next connection has none.
        connection.connect(ConnectionSettings(host: "127.0.0.1:1", username: "me", password: "", insecure: true), from: window)
        connection.disconnect()
        XCTAssertNil(connection.unsavedPairing(for: "desk-42"))
    }

    func testAFailureEndsTheConnection() {
        let window = appWindow(1000, 800)
        connection.connect(ConnectionSettings(host: "127.0.0.1:1", username: "kafes", password: "kafes", insecure: true), from: window)
        wait(for: "the failure", timeout: 120) { self.connection.phase == .disconnected }
        XCTAssertNotNil(connection.problem)
    }
}
