import AppKit
import CKafes
import XCTest

@testable import Kafes

/// The app's session and window code against the mock host: a real connection, real
/// pixels and real Mac windows, without a Windows PC. The windows show briefly.
@MainActor
final class MockHostTests: XCTestCase {
    private var host: Process?

    override func tearDown() async throws {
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
        try waitUntilListening(on: UInt16(port), process: process)
        return "127.0.0.1:\(port)"
    }

    /// The session tries its first connection only once. The host serves one
    /// connection at a time and goes on after a client that hangs up at once.
    private func waitUntilListening(on port: UInt16, process: Process, timeout: TimeInterval = 10) throws {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            guard process.isRunning else {
                throw NSError(domain: "MockHostTests", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "The mock host exited with status \(process.terminationStatus)",
                ])
            }
            let probe = socket(AF_INET, SOCK_STREAM, 0)
            guard probe >= 0 else { break }
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(probe, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
            close(probe)
            if connected { return }
            Thread.sleep(forTimeInterval: 0.02)
        }
        throw NSError(domain: "MockHostTests", code: 3, userInfo: [
            NSLocalizedDescriptionKey: "The mock host is not listening on port \(port)",
        ])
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

    /// Manual, one request in flight. Set KAFES_BENCH_ALPHA to opaque, border or dense
    /// and filter to this test in release. Times end at the local surface write, before
    /// display. The mock sends a full gradient shifted by 64 rows on every wheel input.
    func testGraphicsRedrawBenchmark() throws {
        guard let alpha = ProcessInfo.processInfo.environment["KAFES_BENCH_ALPHA"] else {
            throw XCTSkip("Manual graphics benchmark")
        }
        guard ["opaque", "border", "dense"].contains(alpha) else {
            return XCTFail("Expected KAFES_BENCH_ALPHA=opaque, border or dense")
        }
        _ = NSApplication.shared
        let address = try startMockHost(graphics: true)
        let geometry = DesktopGeometry(screenFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080), scale: 2)
        var manager: WindowManager?
        var connected = false
        var failure: String?
        var bytes = 0
        var written = 0.0
        let session = try RemoteSession(
            settings: ConnectionSettings(
                host: address, username: "kafes", password: "kafes", domain: "",
                commandAsControl: true, insecure: true
            ),
            geometry: geometry,
            workArea: KafesRect(x: 0, y: 0, width: 3840, height: 2160)
        ) { event in
            switch event {
            case .connected: connected = true
            case let .failed(detail), let .ended(detail): failure = detail
            case let .display(update):
                manager?.handle(update)
                if case let .windowPixels(_, _, _, _, bgra) = update {
                    written = CACurrentMediaTime()
                    bytes += bgra.count
                }
                if case .windowScroll = update { XCTFail("Expected pixel updates") }
            default: break
            }
        }
        defer { session.close() }
        let windows = WindowManager(control: session, geometry: geometry)
        manager = windows
        defer { windows.closeAll() }
        wait(for: "sign-in") { connected || failure != nil }
        XCTAssertTrue(connected, failure ?? "")
        XCTAssertTrue(session.launch(.executable("redraw.exe")))
        wait(for: "window") { windows.remoteWindows.first?.isVisible == true || failure != nil }
        let window = try XCTUnwrap(windows.remoteWindows.first)

        var phase = 0
        func ready(_ width: Int, _ height: Int) -> Bool {
            guard let surface = window.remoteView.surface, surface.matches(width, height) else { return false }
            func matches(_ x: Int, _ y: Int, translucent: Bool) -> Bool {
                let green = UInt8(truncatingIfNeeded: y + phase * 64)
                let expected = translucent ? Data([16, green / 2 + green % 2, 96, 128]) : Data([32, green, 192, 255])
                return surface.bgra(rows: y..<(y + 1), columns: x..<(x + 1)) == expected
            }
            return matches(width - 1, height - 1, translucent: alpha != "opaque")
                && matches(0, height / 2, translucent: alpha != "opaque")
                && matches(width / 2, height / 2, translucent: alpha == "dense")
        }
        wait(for: "initial alpha") { ready(640, 420) || failure != nil }
        for (width, height) in [(1920, 1080), (2880, 1800), (3840, 2160)] {
            for resize in [true, false] {
                var samples = [Double]()
                for index in 0..<(resize ? 6 : 22) {
                    let w = resize && index.isMultiple(of: 2) ? width - 64 : width
                    let frame = KafesRect(x: 0, y: 0, width: UInt32(w), height: UInt32(height))
                    bytes = 0
                    let start = CACurrentMediaTime()
                    if resize {
                        session.send(.move(id: window.info.id, frame: frame))
                    } else {
                        phase += 1
                        session.send(.mouseWheel(vertical: true, units: -120))
                    }
                    func complete() -> Bool { bytes >= 4 * w * height && written > start && ready(w, height) }
                    wait(for: "redraw \(w)x\(height) #\(index)") { failure != nil || complete() }
                    guard failure == nil, complete() else {
                        return XCTFail(failure ?? "Incomplete paint (\(bytes) bytes)")
                    }
                    if index >= 2 { samples.append((written - start) * 1000) }
                }
                print("BENCH \(alpha) \(width)x\(height) \(resize ? "resize" : "wheel") ms \(samples)")
            }
        }
    }

    func testWindowLifecycleAgainstTheMockHost() throws {
        try exerciseWindow(graphics: false)
    }

    func testPerWindowGraphicsAgainstTheMockHost() throws {
        try exerciseWindow(graphics: true)
    }

    func testSwitchBetweenAppsAndInteractiveDesktop() throws {
        try exerciseDesktop(graphics: false)
    }

    func testSwitchBetweenAppsAndInteractiveDesktopWithGraphics() throws {
        try exerciseDesktop(graphics: true)
    }

    private func exerciseDesktop(graphics: Bool) throws {
        _ = NSApplication.shared
        let address = try startMockHost(graphics: graphics)
        // The mock uses a different background for output-mapped graphics.
        // A fallback to bitmap updates must not pass the graphics test.
        let background: UInt32 = graphics ? 0x20384C : 0x202428
        // Keep the mock windows in the test process. The argument domain belongs to this
        // process alone, so a parallel test never sees the change or saves it.
        let defaults = UserDefaults.standard
        let arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defaults.setVolatileDomain(arguments.merging(["dockIconPerApp": false]) { $1 },
                                   forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }
        let app = AppDelegate()
        app.connect(ConnectionSettings(host: address, username: "kafes", password: "kafes", domain: "",
                                       commandAsControl: true, insecure: true))
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        wait(for: "RemoteApp") { app.windows?.remoteWindows.first?.hasPixels == true }
        app.menuWillOpen(app.startMenu.menu)
        wait(for: "the latency in the Start menu") { app.startMenu.latency != nil }
        for window in try XCTUnwrap(app.windows?.remoteWindows) { window.performClose(nil) }
        wait(for: "the last window to close") { app.windows?.remoteWindows.isEmpty == true }
        wait(for: "the latency to go with it") { app.startMenu.latency == nil }
        app.menuDidClose(app.startMenu.menu)
        app.perform(.toggleDesktop)
        wait(for: "interactive desktop") { app.windows?.workspace?.firstResponder is RemoteContentView }
        let workspace = try XCTUnwrap(app.windows?.workspace)
        XCTAssertTrue(workspace.collectionBehavior.contains(.fullScreenPrimary))
        XCTAssertFalse(workspace.styleMask.contains(.fullScreen))
        XCTAssertTrue(app.windows?.remoteWindows.isEmpty == true)
        let view = try XCTUnwrap(workspace.firstResponder as? RemoteContentView)
        XCTAssertNil(view.remoteWindow)
        wait(for: "desktop background and sample window") {
            shows(view, x: 10, y: 10, color: background) && shows(view, x: 130, y: 130, color: 0x2662D9)
                && shows(view, x: 200, y: 200, color: 0xF4F1EA)
        }
        let content = try XCTUnwrap(workspace.contentView)
        func checkResolution() {
            let width = Int(content.bounds.width * workspace.backingScaleFactor) & ~1
            let height = Int(content.bounds.height * workspace.backingScaleFactor)
            wait(for: "Windows to paint the full \(width) × \(height) desktop") {
                view.surface?.width == width && view.surface?.height == height
                    && shows(view, x: width - 1, y: 0, color: background)
                    && shows(view, x: 0, y: height - 1, color: background)
                    && !workspace.awaitingResize
            }
            XCTAssertEqual(workspace.desktop.frame, content.bounds)
            XCTAssertFalse(workspace.awaitingResize)
        }
        checkResolution()
        // Reproduce a 1412 × 400 Retina window. Leave room for the click at y=200 on 1× displays.
        workspace.setContentSize(CGSize(width: 706, height: workspace.backingScaleFactor == 1 ? 240 : 200))
        checkResolution()

        // A click in the resized desktop must still hit the sample window.
        let surface = try XCTUnwrap(view.surface)
        let point = view.convert(CGPoint(x: 200 * view.bounds.width / CGFloat(surface.width),
                                         y: 200 * view.bounds.height / CGFloat(surface.height)), to: nil)
        XCTAssertTrue(workspace.contentView?.hitTest(point) === view)
        let snapshot = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: snapshot)
        let body = try XCTUnwrap(snapshot.colorAt(
            x: Int(point.x * CGFloat(snapshot.pixelsWide) / content.bounds.width),
            y: Int((content.bounds.height - point.y) * CGFloat(snapshot.pixelsHigh) / content.bounds.height)
        )?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(body.redComponent, 0.8)
        func click(_ location: CGPoint, right: Bool = false) throws {
            let types: [NSEvent.EventType] = right ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]
            for type in types {
                let event = try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: location, modifierFlags: [], timestamp: 0, windowNumber: workspace.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ))
                workspace.sendEvent(event)
            }
        }
        try click(point)
        wait(for: "desktop click") { shows(view, x: 200, y: 200, color: 0xDCEBF7) }
        // A new login would reset the sample window's color.
        workspace.setContentSize(CGSize(width: 461, height: 600))
        checkResolution()
        XCTAssertTrue(shows(view, x: 200, y: 200, color: 0xDCEBF7))
        XCTAssertTrue(workspace.firstResponder === view)
        // Clicking outside a Windows menu must reach the remote desktop.
        let scale = workspace.backingScaleFactor
        try click(view.convert(CGPoint(x: 200 / scale, y: 200 / scale), to: nil), right: true)
        wait(for: "Windows popup") { shows(view, x: 210, y: 210, color: 0xFAFAFA) }
        try click(view.convert(CGPoint(x: 10 / scale, y: 10 / scale), to: nil))
        wait(for: "background click dismissing popup") { shows(view, x: 210, y: 210, color: 0xDCEBF7) }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: workspace.windowNumber,
                context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0
            ))
            workspace.sendEvent(event)
        }
        wait(for: "desktop key press") { shows(view, x: 134, y: 162, color: 0x333A45) }

        app.perform(.toggleDesktop)
        wait(for: "separate windows after switching back") { app.windows?.remoteWindows.first?.isVisible == true }
        XCTAssertNil(app.windows?.workspace)
        XCTAssertNil(view.window)
        XCTAssertFalse(workspace.isVisible)
        app.windows?.closeAll()
    }

    func testMissingTailcatHelperStopsBeforeDirectSignIn() throws {
        _ = NSApplication.shared
        let address = try startMockHost(graphics: false)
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

    func testTrayIconAgainstTheMockHost() throws {
        _ = NSApplication.shared
        let address = try startMockHost(graphics: false)
        let geometry = DesktopGeometry(screenFrame: CGRect(x: 0, y: 0, width: 800, height: 500), scale: 2)
        var connected = false
        var icon: TrayIcon?
        var balloon: TrayBalloon?
        let session = try RemoteSession(
            settings: ConnectionSettings(
                host: address, username: "kafes", password: "kafes", domain: "", commandAsControl: true, insecure: true
            ),
            geometry: geometry, workArea: KafesRect(x: 0, y: 0, width: 1600, height: 1000)
        ) { event in
            switch event {
            case .connected: connected = true
            case let .tray(.icon(new)): icon = new
            case let .tray(.balloon(new)): balloon = new
            default: break
            }
        }
        defer { session.close() }
        wait(for: "the connection") { connected }
        session.launch(.executable("tray.exe"))
        wait(for: "the icon and its balloon") { icon != nil && balloon != nil }
        let shown = try XCTUnwrap(icon)
        XCTAssertEqual(shown.version, 4)
        XCTAssertEqual([shown.width, shown.height, shown.rgba.count], [16, 16, 1024])
        XCTAssertEqual(Array(shown.rgba.prefix(4)), [0x26, 0x62, 0xD9, 0xFF])
        XCTAssertEqual(balloon?.title, "Mock host")
        session.send(.mouseMove(x: 300, y: 48))
        session.notify(shown.id, KAFES_NOTIFY_CONTEXT_MENU)
        wait(for: "the click to arrive") { icon?.tooltip == "ContextMenu at 300,48" }
    }

    private func exerciseWindow(graphics: Bool) throws {
        _ = NSApplication.shared
        let address = try startMockHost(graphics: graphics)

        // A 1600 by 1000 pixel desktop on an 800 by 500 point display.
        let geometry = DesktopGeometry(screenFrame: CGRect(x: 0, y: 0, width: 800, height: 500), scale: 2)
        var manager: WindowManager?
        var connected = false
        var failure: String?
        var resets = 0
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
            case let .display(update):
                if case .desktopReset(width: 3200, height: 1000) = update { resets += 1 }
                manager?.handle(update)
            default: break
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
        XCTAssertTrue(session.launch(.executable("notepad.exe")))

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

        // A window manager moves the window without a live resize.
        window.setFrame(CGRect(x: 0, y: 0, width: 300, height: 400), display: true)
        wait(for: "the server to follow") { window.info.frame == KafesRect(x: 0, y: 200, width: 600, height: 800) }
        wait(for: "the tiled window's pixels") { window.remoteView.surface?.width == 600 }
        XCTAssertEqual(window.frame, CGRect(x: 0, y: 0, width: 300, height: 400))

        // A display appears on the left. The window stays where it is on the Mac.
        let wider = DesktopGeometry(screenFrame: CGRect(x: -800, y: 0, width: 1600, height: 500), scale: 2)
        XCTAssertTrue(session.resizeDesktop(wider))
        wait(for: "the wider desktop") { resets == 1 }
        windows.follow(wider)
        wait(for: "the window's new place") { window.info.frame.x == 1600 && window.drag == nil }
        XCTAssertEqual(window.frame, CGRect(x: 0, y: 0, width: 300, height: 400))

        // Closing asks the server, which removes the window.
        session.send(.close(window.info.id))
        wait(for: "the window to close") { windows.remoteWindows.isEmpty }
        XCTAssertFalse(window.isVisible)
        XCTAssertNil(failure)
    }
}
