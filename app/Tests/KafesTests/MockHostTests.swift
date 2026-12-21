import AppKit
import CKafes
import XCTest

@testable import Kafes

/// The app's session and window code against the mock host: a real connection, real
/// pixels and real Mac windows, without a Windows PC. The windows show briefly.
final class MockHostTests: XCTestCase {
    private var host: Process?

    override func tearDown() {
        host?.terminate()
        host = nil
    }

    private func startMockHost(graphics: Bool) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let candidates = ["release", "debug"].map { root.appendingPathComponent("target/\($0)/kafes-mockhost") }
        guard let binary = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            let message = "Build the mock host first: cargo build -p kafes-mockhost"
            // In CI a missing mock host is a broken build, not a reason to skip.
            if ProcessInfo.processInfo.environment["CI"] != nil {
                throw NSError(domain: "MockHostTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
            }
            throw XCTSkip(message)
        }
        let port = Int.random(in: 40000..<60000)
        let process = Process()
        process.executableURL = binary
        process.arguments = [String(port)]
        var environment = ProcessInfo.processInfo.environment
        environment["KAFES_MOCK_GFX"] = graphics ? "1" : nil
        process.environment = environment
        try process.run()
        host = process
        return "127.0.0.1:\(port)"
    }

    private func wait(for what: String, timeout: TimeInterval = 10, until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !done() {
            guard Date() < deadline else {
                XCTFail("timed out waiting for \(what)")
                return
            }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    /// Whether a pixel has `color`, give or take what a lossy codec changes.
    private func shows(_ window: RemoteWindow, x: Int, y: Int, color: UInt32) -> Bool {
        shows(window.remoteView, x: x, y: y, color: color)
    }

    private func shows(_ view: RemoteContentView, x: Int, y: Int, color: UInt32) -> Bool {
        guard let pixel = view.surface?.pixel(x: x, y: y) else { return false }
        return [0, 8, 16].allSatisfy { shift in
            abs(Int((pixel >> shift) & 0xFF) - Int((color >> shift) & 0xFF)) <= 8
        }
    }

    func testWindowLifecycleAgainstTheMockHost() throws {
        try exerciseWindow(graphics: false)
    }

    func testPerWindowGraphicsAgainstTheMockHost() throws {
        try exerciseWindow(graphics: true)
    }

    func testSwitchBetweenAppsAndInteractiveDesktop() throws {
        _ = NSApplication.shared
        let address = try startMockHost(graphics: false)
        Thread.sleep(forTimeInterval: 1)
        // Keep the mock windows in the test process.
        let defaults = UserDefaults.standard
        let dock = defaults.object(forKey: "dockIconPerApp")
        defaults.set(false, forKey: "dockIconPerApp")
        defer { defaults.set(dock, forKey: "dockIconPerApp") }
        let app = AppDelegate()
        app.connect(ConnectionSettings(host: address, username: "kafes", password: "kafes", domain: "",
                                       commandAsControl: true, insecure: true))
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        wait(for: "RemoteApp") { app.windows?.remoteWindows.first?.hasPixels == true }
        app.perform(.toggleWindowMode)
        let workspace = try XCTUnwrap(app.windows?.workspace)
        workspace.setContentSize(CGSize(width: 480, height: 400))
        let frame = workspace.frame

        app.perform(.toggleDesktop)
        wait(for: "interactive desktop") {
            app.windows?.windowMode == .desktop && workspace.firstResponder is RemoteContentView
        }
        XCTAssertTrue(app.windows?.workspace === workspace)
        XCTAssertEqual(frame, workspace.frame)
        XCTAssertTrue(app.windows?.remoteWindows.isEmpty == true)
        let view = try XCTUnwrap(workspace.firstResponder as? RemoteContentView)
        XCTAssertNil(view.remoteWindow)
        wait(for: "desktop background and sample window") {
            shows(view, x: 10, y: 10, color: 0x202428) && shows(view, x: 130, y: 130, color: 0x2662D9)
                && shows(view, x: 200, y: 200, color: 0xF4F1EA)
        }
        let surface = try XCTUnwrap(view.surface)
        wait(for: "bottom right of the desktop") {
            shows(view, x: surface.width - 1, y: surface.height - 1, color: 0x202428)
        }
        // Click a known position in the scaled, letterboxed desktop.
        let point = view.convert(CGPoint(x: 200 * view.bounds.width / CGFloat(surface.width),
                                         y: 200 * view.bounds.height / CGFloat(surface.height)), to: nil)
        XCTAssertTrue(workspace.contentView?.hitTest(point) === view)
        let content = try XCTUnwrap(workspace.contentView)
        let snapshot = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: snapshot)
        let body = try XCTUnwrap(snapshot.colorAt(
            x: Int(point.x * CGFloat(snapshot.pixelsWide) / content.bounds.width),
            y: Int((content.bounds.height - point.y) * CGFloat(snapshot.pixelsHigh) / content.bounds.height)
        )?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(body.redComponent, 0.8)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: workspace.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            workspace.sendEvent(event)
        }
        wait(for: "desktop click") { shows(view, x: 200, y: 200, color: 0xDCEBF7) }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: workspace.windowNumber,
                context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0
            ))
            workspace.sendEvent(event)
        }
        wait(for: "desktop key press") { shows(view, x: 134, y: 162, color: 0x333A45) }

        app.perform(.toggleDesktop)
        wait(for: "RemoteApp after switching back") { app.windows?.remoteWindows.first?.hasPixels == true }
        XCTAssertTrue(app.windows?.workspace === workspace)
        XCTAssertEqual(app.windows?.windowMode, .single)
        XCTAssertEqual(frame, workspace.frame)
        XCTAssertNil(view.window)
        app.perform(.toggleWindowMode)
        XCTAssertEqual(app.windows?.windowMode, .separate)
        XCTAssertTrue(app.windows?.remoteWindows.first?.isVisible == true)
        app.perform(.toggleDesktop)
        wait(for: "desktop from separate windows") { app.windows?.windowMode == .desktop }
        let desktop = try XCTUnwrap(app.windows?.workspace)
        XCTAssertTrue(desktop.collectionBehavior.contains(.fullScreenPrimary))
        app.perform(.toggleDesktop)
        wait(for: "separate windows after switching back") { app.windows?.remoteWindows.first?.isVisible == true }
        XCTAssertEqual(app.windows?.windowMode, .separate)
        XCTAssertFalse(desktop.isVisible)
        app.windows?.closeAll()
    }

    func testMissingTailcatHelperStopsBeforeDirectSignIn() throws {
        _ = NSApplication.shared
        let address = try startMockHost(graphics: false)
        Thread.sleep(forTimeInterval: 1)
        let tunnel = Tailcat.Tunnel(helper: URL(fileURLWithPath: "/missing-helper"), input: "private-input")
        var failure: String?
        var connected = false
        let session = try RemoteSession(
            settings: ConnectionSettings(
                host: address, username: "kafes", password: "kafes", domain: "",
                commandAsControl: true, insecure: true, tunnel: tunnel
            ),
            geometry: DesktopGeometry(screenFrame: CGRect(x: 0, y: 0, width: 800, height: 500), scale: 2),
            workArea: KafesRect(x: 0, y: 0, width: 1600, height: 1000)
        ) { event in
            switch event {
            case .connected: connected = true
            case let .failed(message): failure = message
            default: break
            }
        }
        defer { session.close() }
        wait(for: "Tailcat failure") { connected || failure != nil }
        XCTAssertFalse(connected)
        let message = try XCTUnwrap(failure)
        XCTAssertTrue(message.contains("Tailcat"), message)
        XCTAssertFalse(message.contains(tunnel.input))
    }

    private func exerciseWindow(graphics: Bool) throws {
        _ = NSApplication.shared
        let address = try startMockHost(graphics: graphics)
        // The mock host needs a moment to listen; the session retries nothing on its first connection.
        Thread.sleep(forTimeInterval: 1)

        // A 1600 by 1000 pixel desktop on an 800 by 500 point display.
        let geometry = DesktopGeometry(screenFrame: CGRect(x: 0, y: 0, width: 800, height: 500), scale: 2)
        var manager: WindowManager?
        var connected = false
        var failure: String?
        let session = try RemoteSession(
            settings: ConnectionSettings(
                host: address, username: "kafes", password: "kafes", domain: "",
                commandAsControl: true, insecure: true
            ),
            geometry: geometry,
            workArea: KafesRect(x: 0, y: 0, width: 1600, height: 1000)
        ) { event in
            switch event {
            case .connected: connected = true
            case let .failed(detail), let .ended(detail): failure = detail
            default: manager?.handle(event)
            }
        }
        defer { session.close() }
        let windows = WindowManager(control: session, geometry: geometry)
        manager = windows
        defer { windows.closeAll() }

        // A plain sign-in waits for the user's choice in Start.
        wait(for: "sign-in") { connected || failure != nil }
        XCTAssertTrue(connected, failure ?? "")
        XCTAssertTrue(windows.remoteWindows.isEmpty)
        XCTAssertTrue(session.launch(program: "notepad.exe"))

        // The launched program's window appears where the server put it, with its pixels.
        wait(for: "the first window") { failure != nil || windows.remoteWindows.first?.isVisible == true }
        XCTAssertNil(failure)
        let window = try XCTUnwrap(windows.remoteWindows.first)
        XCTAssertTrue(window.title.contains("notepad.exe"), window.title)
        XCTAssertFalse(window.info.isTransient)
        // 120 px from the desktop's top-left corner is 60 points; 640 by 420 px is 320 by 210 points.
        XCTAssertEqual(window.frame, CGRect(x: 60, y: 500 - 60 - 210, width: 320, height: 210))
        XCTAssertEqual(window.remoteView.surface?.width, 640)
        XCTAssertEqual(window.remoteView.surface?.height, 420)
        wait(for: "the title bar and close box") {
            shows(window, x: 10, y: 10, color: 0x2662D9) && shows(window, x: 630, y: 10, color: 0xD93025)
        }

        if graphics {
            XCTAssertFalse(window.isOpaque)
            wait(for: "the translucent border") {
                window.remoteView.surface?.bgra(rows: 0..<1).prefix(4) == Data([32, 32, 32, 128])
            }
        }

        // What the view draws: the title bar along the top, the close box at its right end.
        let view = window.remoteView
        view.displayIfNeeded()
        // Sample the one-pixel translucent border at the remote resolution.
        // On a 1x display, a screen-sized snapshot blends it with the opaque interior.
        let surface = try XCTUnwrap(view.surface)
        let drawn = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: surface.width, pixelsHigh: surface.height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        drawn.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: drawn)
        let scale = CGFloat(drawn.pixelsWide) / view.bounds.width
        func drawnColor(x: CGFloat, y: CGFloat) -> [Int] {
            let color = drawn.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB)
            return [color?.redComponent, color?.greenComponent, color?.blueComponent].map { Int((($0 ?? -1) * 255).rounded()) }
        }
        if graphics {
            let alpha = try XCTUnwrap(drawn.colorAt(x: 0, y: 0)?.alphaComponent)
            XCTAssertEqual(alpha, 0.5, accuracy: 0.05)
        }
        // The display's color profile shifts the values, so compare which channel leads.
        let (titleBar, closeBox, body) = (drawnColor(x: 20, y: 6), drawnColor(x: 312, y: 6), drawnColor(x: 20, y: 200))
        XCTAssertTrue(titleBar[2] > titleBar[0] + 60 && titleBar[2] > titleBar[1] + 60, "title bar: \(titleBar)")
        XCTAssertTrue(closeBox[0] > closeBox[1] + 60 && closeBox[0] > closeBox[2] + 60, "close box: \(closeBox)")
        XCTAssertTrue(body.allSatisfy { $0 > 200 }, "body: \(body)")

        // A key press on the Mac reaches the server, which draws a square for it.
        XCTAssertFalse(shows(window, x: 14, y: 42, color: 0x333A45))
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0
            ))
            type == .keyDown ? window.remoteView.keyDown(with: event) : window.remoteView.keyUp(with: event)
        }
        wait(for: "the key press to be drawn") { shows(window, x: 14, y: 42, color: 0x333A45) }

        // Resizing the Mac window asks the server for the new size, and the server's answer wins.
        window.setFrame(CGRect(x: 100, y: 150, width: 400, height: 250), display: true)
        windows.windowDidEndLiveResize(Notification(name: NSWindow.didEndLiveResizeNotification, object: window))
        wait(for: "the resize") { window.remoteView.surface?.width == 800 }
        XCTAssertEqual(window.frame, CGRect(x: 100, y: 150, width: 400, height: 250))
        XCTAssertEqual(window.info.frame.x, 200)
        XCTAssertEqual(window.info.frame.y, 200)
        XCTAssertEqual(window.remoteView.surface?.height, 500)
        wait(for: "the resized window's close box") { shows(window, x: 790, y: 10, color: 0xD93025) }

        // Group the existing app and launch another on this same connection.
        windows.toggleWindowMode()
        let workspace = try XCTUnwrap(windows.workspace)
        XCTAssertTrue(view.window === workspace)
        XCTAssertFalse(window.isVisible)
        workspace.setContentSize(CGSize(width: 400, height: 400))
        XCTAssertTrue(session.launch(program: "calc.exe"))
        wait(for: "both views in the workspace") { workspace.desktop.subviews.count == 2 }
        let calculator = try XCTUnwrap(windows.remoteWindows.first { $0 !== window })
        XCTAssertTrue(calculator.remoteView.window === workspace)
        XCTAssertFalse(calculator.isVisible)

        // The 1600 × 1000 desktop fits in 400 × 250 points with 75-point
        // margins. Click the second app's close box at desktop pixel (790, 170).
        let point = CGPoint(x: 197.5, y: 282.5)
        XCTAssertTrue(workspace.contentView?.hitTest(point) === calculator.remoteView)
        wait(for: "Calculator to paint") { shows(calculator, x: 630, y: 10, color: 0xD93025) }
        let content = try XCTUnwrap(workspace.contentView)
        let snapshot = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: snapshot)
        let closeColor = try XCTUnwrap(snapshot.colorAt(
            x: Int(point.x * CGFloat(snapshot.pixelsWide) / content.bounds.width),
            y: Int((content.bounds.height - point.y) * CGFloat(snapshot.pixelsHigh) / content.bounds.height)
        )?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(closeColor.redComponent, closeColor.blueComponent + 0.3)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: workspace.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            workspace.sendEvent(event)
        }
        wait(for: "only Calculator to close") { windows.remoteWindows.count == 1 }
        XCTAssertTrue(workspace.firstResponder === view)
        windows.toggleWindowMode()
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(view.window === window)
        XCTAssertEqual(window.frame, CGRect(x: 100, y: 150, width: 400, height: 250))
        XCTAssertEqual(view.bounds.size, window.frame.size)

        // Closing asks the server, which removes the window.
        session.closeWindow(window.info.id)
        wait(for: "the window to close") { windows.remoteWindows.isEmpty }
        XCTAssertFalse(window.isVisible)
        XCTAssertNil(failure)
    }
}
