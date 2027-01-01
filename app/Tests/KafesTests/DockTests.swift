import AppKit
import CKafes
import IOSurface
import XCTest

@testable import Kafes

func dockChannels() throws -> (DockChannel<DockRequest>, DockChannel<DockCommand>) {
    var fds: [Int32] = [0, 0]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    return (DockChannel(fd: fds[0]), DockChannel(fd: fds[1]))
}

/// Records what the window code asks of the Windows side.
private final class RecordingControl: RemoteControl {
    var calls: [RemoteInput] = []
    func send(_ input: RemoteInput) { calls.append(input) }

    var activated: Bool { calls.contains { if case .activateWindow = $0 { return true }; return false } }
    var restored: [UInt32] { calls.compactMap { if case let .restore(id) = $0 { return id }; return nil } }
}

private extension RemoteInput {
    static func down(_ code: UInt16) -> Self { .key(code: code, pressed: true) }
    static func up(_ code: UInt16) -> Self { .key(code: code, pressed: false) }
}

/// Stands in for a Dock app process.
private final class FakeLink: DockAppLink {
    let bundleID: String
    let name: String
    var received: [DockCommand] = []
    var onSend: ((DockCommand) -> Void)?
    var ended = false

    init(bundleID: String, name: String) {
        self.bundleID = bundleID
        self.name = name
    }

    func send(_ command: DockCommand) {
        received.append(command)
        onSend?(command)
    }
    func replay(_ surface: WindowSurface, id: UInt32) {
        surface.sendBands(id: id, to: send)
    }
    var sharesPictures = true
    func share(_ update: PictureUpdate, id: UInt32, contentWidth: Int, contentHeight: Int) -> Bool {
        guard sharesPictures else { return false }
        send(.display(.windowPicture(id: id, contentWidth: contentWidth, contentHeight: contentHeight, update)))
        return true
    }

    func end() { ended = true }

    var windowIDs: [UInt32] {
        received.compactMap { if case let .windowUpserted(info) = $0.update { return info.id } else { return nil } }
    }
}

@MainActor
final class DockRouterTests: XCTestCase {
    private let geometry = DesktopGeometry(screenFrame: CGRect(x: 0, y: 0, width: 800, height: 600), scale: 1)
    private var control: RecordingControl!
    private var local: WindowManager! {
        didSet { managers.append(local) }
    }
    /// Tests replace `local`, and must not leave its windows on the screen.
    private var managers: [WindowManager] = []
    private var router: DockRouter!
    private var requested: [UInt32] = []
    private var links: [FakeLink] = []
    private var front = "com.example.other"
    private var yielded: [String] = []
    private var toggles = 0
    private var delays: (settle: TimeInterval, move: TimeInterval, moveSizeEnd: TimeInterval, resize: TimeInterval)!

    override func setUp() async throws {
        _ = NSApplication.shared
        // The same order of events at a fraction of the wall-clock time. Waits below scale with these.
        delays = (WindowManager.settleDelay, WindowManager.moveTimeout,
                  WindowManager.moveSizeEndTimeout, WorkspaceWindow.resizeDelay)
        WindowManager.settleDelay = 0.03
        WindowManager.moveTimeout = 0.15
        WindowManager.moveSizeEndTimeout = 0.3
        WorkspaceWindow.resizeDelay = 0.03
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
        router.endGrace = 0.05
    }

    override func tearDown() async throws {
        router.closeAll()
        managers.forEach { $0.closeAll() }
        managers = []
        (WindowManager.settleDelay, WindowManager.moveTimeout,
         WindowManager.moveSizeEndTimeout, WorkspaceWindow.resizeDelay) = delays
    }

    private func window(_ id: UInt32, title: String = "", owner: UInt32 = 0, shown: Bool = true, minimized: Bool = false) -> WindowEvent {
        let frame = KafesRect(x: 10, y: 10, width: 200, height: 100)
        return .windowUpserted(RemoteWindowInfo(
            id: id, ownerID: owner, style: 0x10C0_0000, extendedStyle: 0, showState: minimized ? 2 : shown ? 5 : 0,
            title: title, frame: frame, visible: shown ? frame : nil
        ))
    }

    private func pixels(_ id: UInt32) -> WindowEvent {
        .windowPixels(
            id: id, contentWidth: 1, contentHeight: 1, region: KafesRect(x: 0, y: 0, width: 1, height: 1),
            bgra: Data([1, 2, 3, 255])
        )
    }

    private func wait(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// Past the grace period in which a Dock app outlives its last window.
    private func waitPastEndGrace() {
        wait(router.endGrace + 0.1)
    }

    /// Past the pause before the desktop follows the window's size.
    private func waitPastResizeDelay() {
        wait(WorkspaceWindow.resizeDelay + 0.1)
    }

    // A busy main run loop can delay the resize timer. Don't send the next
    // size or simulate a server reset until the request is actually in flight.
    private func waitForDesktopResize(_ host: WorkspaceWindow, file: StaticString = #filePath, line: UInt = #line) {
        wait(until: host.awaitingResize)
        XCTAssertTrue(host.awaitingResize, "Timed out waiting for a desktop resize request", file: file, line: line)
    }

    func testTheDesktopShowsPicturesAndScrolls() throws {
        let manager = WindowManager(control: control, geometry: geometry)
        defer { manager.closeAll() }
        let host = manager.takeWorkspace()
        manager.showDesktop(in: host, onClose: {})
        let all = KafesRect(x: 0, y: 0, width: 200, height: 100)
        let rows = Data((0..<100).flatMap { [UInt8](repeating: UInt8($0 * 2), count: 200 * 4) })
        manager.handle(.windowPixels(id: 0, contentWidth: 200, contentHeight: 100, region: all, bgra: rows))
        let surface = try XCTUnwrap((host.firstResponder as? RemoteContentView)?.surface)

        let move = WindowScroll(contentWidth: 200, contentHeight: 100, region: KafesRect(x: 0, y: 0, width: 200, height: 90))
        manager.handle(.windowScroll(id: 0, move: move, rows: (10..<100).map { UInt16($0) }.withUnsafeBytes { Data($0) }))
        XCTAssertEqual(surface.bgra(rows: 0..<90), rows.suffix(90 * 200 * 4))

        let picture = try WindowPictureTests.picture(WindowPictureTests.buffer(width: 208, height: 112, seed: 1), mapped: (200, 100), isOpaque: true)
        manager.handle(.windowPicture(id: 0, contentWidth: 200, contentHeight: 100, PictureUpdate(picture, regions: [all])))
        let expected = try XCTUnwrap(WindowSurface(width: 200, height: 100))
        XCTAssertTrue(expected.show(picture, in: [all.cgRect]))
        XCTAssertEqual(surface.bgra(rows: 0..<100), expected.bgra(rows: 0..<100))
    }

    func testDesktopLayoutChangesUseUnicodeForTypingAndPreserveShortcuts() throws {
        let us = "com.apple.keylayout.US"
        let manager = WindowManager(control: control, geometry: geometry, initialKeyboardSource: us)
        defer { manager.closeAll() }
        let host = manager.takeWorkspace()
        manager.showDesktop(in: host, onClose: {})
        manager.handle(pixels(0))
        let view = try XCTUnwrap(host.firstResponder as? RemoteContentView)
        func type(_ code: UInt16, _ text: String, flags: NSEvent.ModifierFlags = [], base: String? = nil) throws {
            for kind in [NSEvent.EventType.keyDown, .keyUp] {
                let event = try XCTUnwrap(NSEvent.keyEvent(
                    with: kind, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: host.windowNumber,
                    context: nil, characters: text, charactersIgnoringModifiers: base ?? text, isARepeat: false, keyCode: code
                ))
                if kind == .keyDown { view.keyDown(with: event) } else { view.keyUp(with: event) }
            }
        }
        control.calls.removeAll()
        manager.updateInputSource("com.apple.keylayout.German", inputMethod: false)
        try type(16, "z") // The physical US Y key
        try type(16, "Z", flags: .shift)
        try type(41, "ö")
        XCTAssertEqual(control.calls, [.text("z"), .text("Z"), .text("ö")])

        func option(_ down: Bool, right: Bool = true) throws {
            view.flagsChanged(with: try XCTUnwrap(NSEvent.keyEvent(
                with: .flagsChanged, location: .zero,
                modifierFlags: down ? [.option, .init(rawValue: right ? 0x0040 : 0x0020)] : [],
                timestamp: 0, windowNumber: host.windowNumber, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: right ? 0x3D : 0x3A
            )))
        }
        control.calls.removeAll()
        try option(true)
        try type(37, "@", flags: .option, base: "l")
        try option(false)
        XCTAssertEqual(control.calls, [.text("@")])
        control.calls.removeAll()
        try option(true)
        try type(123, "\u{F702}", flags: .option)
        try option(false)
        XCTAssertEqual(control.calls, [.down(59), .down(123), .up(123), .up(59)])
        control.calls.removeAll()
        try option(true)
        try option(false)
        XCTAssertEqual(control.calls, [.down(61), .up(61)])
        control.calls.removeAll()
        try option(true, right: false)
        try type(37, "@", flags: .option, base: "l")
        try option(false, right: false)
        try type(49, " ", flags: .shift)
        XCTAssertEqual(control.calls, [.down(58), .down(37), .up(37), .up(58), .down(49), .up(49)])

        control.calls.removeAll()
        try type(16, "z", flags: .command)
        try type(16, "z", flags: .control)
        try type(123, "\u{F702}")
        try type(36, "\r")
        try type(0x54, "2", flags: .numericPad)
        XCTAssertEqual(control.calls, [.down(16), .up(16), .down(16), .up(16), .down(123), .up(123),
                                       .down(36), .up(36), .down(84), .up(84)])
        control.calls.removeAll()
        func startAccent() {
            view.setMarkedText("´", selectedRange: NSRange(location: 1, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        startAccent()
        try option(true, right: false)
        try type(0x33, "\u{7f}", flags: .option)
        try option(false, right: false)
        XCTAssertEqual(control.calls, [.down(58), .down(51), .up(51), .up(58)])
        control.calls.removeAll()
        for (code, text) in [(UInt16(0x33), "\u{7f}"), (0x35, "\u{1b}")] {
            startAccent()
            try type(code, text)
            XCTAssertFalse(view.hasMarkedText())
        }
        XCTAssertTrue(control.calls.isEmpty)
        manager.updateInputSource(us, inputMethod: false)
        try type(16, "y")
        XCTAssertEqual(control.calls, [.down(16), .up(16)])
    }

    /// Presses and releases modifiers and keys the way a keyboard does.
    private func typist(_ view: RemoteContentView) -> (_ code: UInt16, _ down: Bool, _ flags: UInt) -> Void {
        { code, down, flags in
            let modifier = [0x37, 0x38, 0x3A, 0x3B].contains(code)
            let event = NSEvent.keyEvent(
                with: modifier ? .flagsChanged : down ? .keyDown : .keyUp, location: .zero, modifierFlags: .init(rawValue: flags),
                timestamp: 0, windowNumber: view.window?.windowNumber ?? 0, context: nil,
                characters: modifier ? "" : "x", charactersIgnoringModifiers: modifier ? "" : "x", isARepeat: false, keyCode: code
            )!
            if modifier { view.flagsChanged(with: event) } else if down { view.keyDown(with: event) } else { view.keyUp(with: event) }
        }
    }

    func testMacTextShortcutsPressWindowsKeysWithoutTheirModifiers() throws {
        local.handle(window(1))
        let type = typist(try XCTUnwrap(local.remoteWindows.first).remoteView)
        let command = NSEvent.ModifierFlags.command.rawValue | 0x0008
        let option = NSEvent.ModifierFlags.option.rawValue | 0x0020
        control.calls.removeAll()

        // ⌘←, then ⌘C without letting go of ⌘.
        type(0x37, true, command)
        type(0x7B, true, command)
        type(0x7B, true, command)
        type(0x08, true, command)
        type(0x37, false, 0)
        XCTAssertEqual(control.calls, [
            .down(0x37), .up(0x37), .down(0x73), .up(0x73), .down(0x73), .up(0x73),
            .down(0x37), .down(0x08), .up(0x08), .up(0x37),
        ])
        control.calls.removeAll()
        type(0x37, true, command)
        type(0x7D, true, command)
        type(0x37, false, 0)
        XCTAssertEqual(control.calls, [.down(0x37), .down(0x77), .up(0x77), .up(0x37)])

        // ⌥⌫ must not leave Alt pressed on its own, which opens the menu bar.
        control.calls.removeAll()
        type(0x3A, true, option)
        type(0x33, true, option)
        type(0x33, false, option)
        type(0x3A, false, 0)
        XCTAssertEqual(control.calls, [.down(0x3A), .down(0x3B), .up(0x3A), .down(0x33), .up(0x33), .up(0x3B)])

        let terminal = WindowManager(control: control, geometry: geometry, textShortcuts: false)
        defer { terminal.closeAll() }
        terminal.handle(window(2))
        control.calls.removeAll()
        typist(try XCTUnwrap(terminal.remoteWindows.first).remoteView)(0x7B, true, command)
        XCTAssertEqual(control.calls, [.down(0x7B), .up(0x7B)])
    }

    func testKeysReachAMenuThatIsAllADockAppShows() throws {
        let monitor = try XCTUnwrap(local.monitorMenuKeys())
        defer { NSEvent.removeMonitor(monitor) }
        try XCTSkipIf(NSApp.keyWindow != nil)
        func press(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code
            )))
        }
        // The owner of a tray icon is a hidden window.
        local.handle(window(1, shown: false))
        try press(0x35)
        XCTAssertTrue(control.calls.isEmpty)
        let frame = KafesRect(x: 10, y: 10, width: 200, height: 100)
        local.handle(.windowUpserted(RemoteWindowInfo(
            id: 2, ownerID: 1, style: 0x8000_0000, extendedStyle: 0, showState: 5, title: "", frame: frame, visible: frame
        )))
        local.handle(pixels(2))
        control.calls.removeAll()
        try press(0x35)
        try press(0x7D, .function)
        try press(0x35, .command)
        XCTAssertEqual(control.calls, [.down(0x35), .up(0x35), .down(0x7D), .up(0x7D)])
    }

    func testTheEditAndWindowMenusReachWindows() throws {
        local.handle(window(1))
        let window = try XCTUnwrap(local.remoteWindows.first)
        control.calls.removeAll()
        window.remoteView.copy(nil)
        let c = try XCTUnwrap(KeyboardLayout.keyCode(for: "c"))
        XCTAssertEqual(control.calls, [.down(0x3B), .down(c), .up(c), .up(0x3B)])
        control.calls.removeAll()
        window.performMiniaturize(nil)
        window.performClose(nil)
        XCTAssertEqual(control.calls, [.minimize(1), .close(1)])
        XCTAssertTrue(window.isVisible || !window.hasPixels, "Windows closes the window")
        let zoom = NSMenuItem(title: "", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        XCTAssertFalse(window.validateMenuItem(zoom), "The window has no maximize box")
        window.info.style |= 0x0001_0000
        XCTAssertTrue(window.validateMenuItem(zoom))
    }

    func testWindowsKeepTheirPictureButTakeNoInputWhileReconnecting() throws {
        router.handle(window(1))
        router.handle(.applicationID(window: 1, id: ""))
        router.handle(window(2, title: "Other"))
        router.handle(.applicationID(window: 2, id: "other.exe"))
        router.handle(pixels(1))
        let window = try XCTUnwrap(local.remoteWindows.first)
        XCTAssertTrue(window.isVisible)
        let views = window.remoteView.subviews.count
        router.handle(.interrupted(true))
        XCTAssertEqual(links[0].received.last, .display(.interrupted(true)))
        XCTAssertTrue(window.isVisible)
        XCTAssertNotNil(window.remoteView.surface)
        XCTAssertEqual(window.remoteView.subviews.count, views + 1)

        control.calls.removeAll()
        let type = typist(window.remoteView)
        let command = NSEvent.ModifierFlags.command.rawValue | 0x0008
        type(0x00, true, 0)
        type(0x00, false, 0)
        window.performMiniaturize(nil)
        window.remoteView.paste(nil)
        type(0x37, true, command)
        XCTAssertTrue(control.calls.isEmpty)
        // An app that starts now shows the same.
        router.handle(self.window(3, title: "Late"))
        router.handle(.applicationID(window: 3, id: "late.exe"))
        let late = links[1].received
        XCTAssertLessThan(try XCTUnwrap(late.firstIndex(of: .display(.interrupted(true)))),
                          try XCTUnwrap(late.firstIndex(of: .display(self.window(3, title: "Late")))))
        router.handle(self.window(4, title: "Late too"))
        router.handle(.applicationID(window: 4, id: "late.exe"))
        XCTAssertEqual(links[1].received.filter { $0 == .display(.interrupted(true)) }.count, 1,
                       "Again, it would forget which windows Windows has listed")

        // This attempt to reconnect fails after Windows listed the window.
        router.handle(self.window(1))
        router.handle(.interrupted(true))

        router.handle(.interrupted(false))
        window.remoteView.paste(nil)
        XCTAssertTrue(control.calls.isEmpty, "The window may have closed meanwhile")
        XCTAssertEqual(window.remoteView.subviews.count, views + 1)
        router.handle(self.window(1))
        XCTAssertEqual(window.remoteView.subviews.count, views)
        XCTAssertEqual(control.calls, [.down(0x37)], "⌘ is still held")

        // A new connection has the keyboard layout from the start of the session.
        let layout = RemoteInput.keyboardLayout(KeyboardLayout.windowsID(for: KeyboardLayout.currentSourceID))
        local.findKeyWindow = { window }
        for listedFirst in [false, true] {
            router.handle(.interrupted(true))
            control.calls.removeAll()
            if listedFirst { router.handle(self.window(1)) }
            router.handle(.interrupted(false))
            router.handle(self.window(1))
            router.handle(self.window(1))
            XCTAssertEqual(control.calls, [layout], "Once, when Windows shows the window again")
        }
        local.findKeyWindow = { nil }

        // Windows can list a window just before it reports the new connection.
        router.handle(.interrupted(true))
        router.handle(self.window(1))
        control.calls.removeAll()
        window.remoteView.paste(nil)
        XCTAssertTrue(control.calls.isEmpty)
        router.handle(.interrupted(false))
        XCTAssertEqual(window.remoteView.subviews.count, views)
        window.remoteView.paste(nil)
        XCTAssertFalse(control.calls.isEmpty)
    }

    /// A window that can be resized and maximized, at `frame`.
    private func resizable(_ frame: KafesRect, state: Int = KAFES_SHOW_NORMAL, visible: Bool = true,
                           style: UInt32 = 0x10CF_0000) -> WindowEvent {
        .windowUpserted(RemoteWindowInfo(
            id: 1, ownerID: 0, style: style, extendedStyle: 0, showState: UInt32(state), title: "",
            frame: frame, visible: visible ? frame : nil
        ))
    }

    /// Puts window 1 into full screen without taking over the screen of whoever runs the tests.
    private func enterFullScreen(
        from info: WindowEvent, onHomeChanged: ((UInt32, RemoteWindow.Home?) -> Void)? = nil,
        whileEntering: () -> Void = {}
    ) throws -> (window: RemoteWindow, frame: CGRect) {
        // A desktop as large as the display the window is on.
        let screen = try XCTUnwrap(NSScreen.screens.first)
        local = WindowManager(control: control, geometry: DesktopGeometry(screenFrame: screen.frame, scale: 1))
        local.animateFullScreen = { [unowned self] _ in toggles += 1 }
        local.onHomeChanged = onHomeChanged
        local.handle(info)
        local.handle(pixels(1))
        let window = try XCTUnwrap(local.remoteWindows.first)
        let frame = window.frame
        XCTAssertTrue(local.canToggleFullScreen(window))
        control.calls.removeAll()
        window.toggleFullScreen(nil)
        XCTAssertEqual(toggles, 1)
        XCTAssertFalse(local.canToggleFullScreen(window), "The animation is still running")
        whileEntering()
        window.setFrame(screen.frame, display: false)
        local.windowDidEnterFullScreen(Notification(name: NSWindow.didEnterFullScreenNotification, object: window))
        return (window, frame)
    }

    private func finishLeaving(_ window: RemoteWindow, frame: CGRect) {
        window.setFrame(frame, display: false)
        local.windowDidExitFullScreen(Notification(name: NSWindow.didExitFullScreenNotification, object: window))
    }

    func testFullScreenFillsTheDisplayAndReturns() throws {
        let place = KafesRect(x: 10, y: 10, width: 200, height: 100)
        let (window, frame) = try enterFullScreen(from: resizable(place))
        let full = local.geometry.pixelBounds
        XCTAssertEqual(control.calls, [.move(id: 1, frame: full)])
        local.handle(resizable(full))
        XCTAssertEqual(window.frame, local.geometry.screenFrame)
        XCTAssertEqual(window.remoteView.surfaceFrame, window.remoteView.bounds)
        // An app that refuses the size shows where Windows has it.
        local.handle(resizable(KafesRect(x: 50, y: 20, width: 300, height: 200)))
        XCTAssertEqual(window.frame, local.geometry.screenFrame)
        XCTAssertEqual(window.remoteView.surfaceFrame, CGRect(x: 50, y: 20, width: 300, height: 200))

        control.calls.removeAll()
        window.toggleFullScreen(nil)
        XCTAssertEqual(toggles, 2)
        finishLeaving(window, frame: frame)
        XCTAssertEqual(control.calls, [.move(id: 1, frame: place)])
        local.handle(resizable(full))
        XCTAssertEqual(window.frame, frame, "Windows has not answered yet")
        local.handle(resizable(place))
        XCTAssertNil(window.drag)
        XCTAssertEqual(window.frame, frame)
        XCTAssertEqual(window.remoteView.surfaceFrame, window.remoteView.bounds)
    }

    func testFullScreenShowsAllOfAWindowThatHungOffTheDesktop() throws {
        let place = KafesRect(x: -100, y: 100, width: 500, height: 300)
        // The desktop cuts off its left side, and the others have an invisible border.
        let shown = KafesRect(x: 0, y: 100, width: 393, height: 293)
        var info = RemoteWindowInfo(id: 1, ownerID: 0, style: 0x10CF_0000, extendedStyle: 0,
                                    showState: UInt32(KAFES_SHOW_NORMAL), title: "", frame: place, visible: shown)
        let (window, frame) = try enterFullScreen(from: .windowUpserted(info))
        let full = local.geometry.pixelBounds
        XCTAssertEqual(control.calls, [.move(id: 1, frame: KafesRect(x: 0, y: 0, width: full.width + 7, height: full.height + 7))])

        // A dialog is in the same Space, unlike other windows.
        local.handle(self.window(2, owner: 1))
        local.handle(self.window(3, owner: 2))
        local.handle(self.window(4))
        let inSpace = local.remoteWindows.filter { local.fullScreenOwner(of: $0) === window }.map(\.info.id)
        XCTAssertEqual(Set(inSpace), [1, 2, 3])
        [2, 3, 4].forEach { local.handle(pixels($0)) }
        for dialogs: [UInt32] in [[3, 2], [2, 3]] {
            local.handle(.zOrder(dialogs + [1, 4]))
            let order = NSApp.orderedWindows.compactMap { ($0 as? RemoteWindow)?.info.id }.filter(dialogs.contains)
            XCTAssertEqual(order, dialogs)
        }

        // The desktop grows to the left, so what it cut off there looks like a border.
        control.calls.removeAll()
        var larger = local.geometry.screenFrame
        larger.origin.x -= 50
        larger.size.width += 50
        local.follow(DesktopGeometry(screenFrame: larger, scale: 1))
        XCTAssertTrue(control.calls.contains(.move(id: 1, frame: KafesRect(x: 50, y: 0, width: full.width + 7, height: full.height + 7))))

        info.frame = full
        info.visible = full
        local.handle(.windowUpserted(info))
        window.toggleFullScreen(nil)
        control.calls.removeAll()
        finishLeaving(window, frame: frame)
        XCTAssertEqual(control.calls, [.move(id: 1, frame: place.offset(dx: 50, dy: 0))])
    }

    func testOnlyTheWindowTakesThePointerInFullScreen() throws {
        let (window, _) = try enterFullScreen(from: resizable(KafesRect(x: 10, y: 10, width: 200, height: 100)))
        local.handle(resizable(KafesRect(x: 50, y: 20, width: 300, height: 200)))
        let view = window.remoteView
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: view.convert(CGPoint(x: x, y: y), to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
        }
        let buttons = { [unowned self] in
            control.calls.compactMap { if case let .mouseButton(_, _, _, pressed) = $0 { return pressed } else { return nil } }
        }
        control.calls.removeAll()
        view.mouseMoved(with: try mouse(.mouseMoved, 40, 100))
        view.mouseDown(with: try mouse(.leftMouseDown, 40, 100))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 100, 100))
        view.mouseUp(with: try mouse(.leftMouseUp, 100, 100))
        XCTAssertTrue(control.calls.isEmpty, "Windows has something else there")

        view.mouseMoved(with: try mouse(.mouseMoved, 100, 100))
        XCTAssertEqual(control.calls.count, 1)
        view.mouseDown(with: try mouse(.leftMouseDown, 100, 100))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 40, 100))
        XCTAssertEqual(control.calls.count, 3, "A drag goes on past the edge")
        view.mouseUp(with: try mouse(.leftMouseUp, 40, 100))
        XCTAssertEqual(buttons(), [true, false])
    }

    func testAWindowReturnsFromFullScreenOnAnotherDesktop() throws {
        let place = KafesRect(x: 10, y: 10, width: 200, height: 100)
        let maximized = KafesRect(x: 0, y: 30, width: 700, height: 500)
        let (window, frame) = try enterFullScreen(from: resizable(maximized, state: KAFES_SHOW_MAXIMIZED))
        local.handle(resizable(place))
        // A display appears to the left, in full screen and while the app is hidden.
        let growDesktop = { [unowned self] in
            var larger = local.geometry.screenFrame
            larger.origin.x -= 50
            larger.size.width += 50
            local.follow(DesktopGeometry(screenFrame: larger, scale: 1))
        }
        growDesktop()
        local.handle(resizable(local.geometry.pixelBounds, visible: false))
        finishLeaving(window, frame: frame)
        growDesktop()
        control.calls.removeAll()
        local.handle(resizable(local.geometry.pixelBounds))
        XCTAssertEqual(control.calls, [.move(id: 1, frame: place.offset(dx: 100, dy: 0)), .maximize(1)])
        XCTAssertEqual(window.frame, frame)
    }

    func testAWindowThatLeftFullScreenWhileDisconnectedReturns() throws {
        let place = KafesRect(x: 10, y: 10, width: 200, height: 100)
        for listedFirst in [false, true] {
            toggles = 0
            let (window, frame) = try enterFullScreen(from: resizable(place))
            let full = local.geometry.pixelBounds
            local.handle(resizable(full))
            local.handle(.interrupted(true))
            window.toggleFullScreen(nil)
            finishLeaving(window, frame: frame)
            control.calls.removeAll()
            // Windows can list a window just before it reports the new connection.
            if listedFirst { local.handle(resizable(full)) }
            XCTAssertEqual(window.frame, frame)
            XCTAssertEqual(window.remoteView.surfaceFrame, CGRect(origin: .zero, size: frame.size), "All of the last picture")
            local.handle(.interrupted(false))
            local.handle(resizable(full))
            XCTAssertEqual(control.calls.filter { if case .move = $0 { return true } else { return false } },
                           [.move(id: 1, frame: place)])
            XCTAssertEqual(window.frame, frame)
            local.closeAll()
        }
    }

    func testAWindowReturnsFromFullScreenAlthoughTheConnectionEndsOnTheWay() throws {
        let place = KafesRect(x: 10, y: 10, width: 200, height: 100)
        let maximized = KafesRect(x: 0, y: 30, width: 700, height: 500)
        for state in [KAFES_SHOW_NORMAL, KAFES_SHOW_MAXIMIZED] {
            toggles = 0
            let (window, frame) = try enterFullScreen(from: resizable(state == KAFES_SHOW_NORMAL ? place : maximized, state: state))
            if state == KAFES_SHOW_MAXIMIZED { local.handle(resizable(place)) }
            let full = local.geometry.pixelBounds
            local.handle(resizable(full))
            window.toggleFullScreen(nil)
            control.calls.removeAll()
            finishLeaving(window, frame: frame)
            let expected: [RemoteInput] = [.move(id: 1, frame: place)] + (state == KAFES_SHOW_NORMAL ? [] : [.maximize(1)])
            XCTAssertEqual(control.calls, expected)
            local.handle(resizable(full))
            XCTAssertEqual(control.calls, expected, "It is on its way")

            // Windows never got that far.
            local.handle(.interrupted(true))
            local.handle(resizable(full))
            control.calls.removeAll()
            local.handle(.interrupted(false))
            XCTAssertEqual(control.calls.filter { if case .keyboardLayout = $0 { return false } else { return true } }, expected)
            XCTAssertEqual(window.frame, frame)

            local.handle(resizable(state == KAFES_SHOW_NORMAL ? place : maximized, state: state))
            XCTAssertNil(window.home)
            control.calls.removeAll()
            local.handle(resizable(full))
            XCTAssertTrue(control.calls.isEmpty, "Only once")
            local.closeAll()
        }
    }

    func testAWindowEntersFullScreenAgainOnceWindowsMovedItBack() throws {
        let place = KafesRect(x: 10, y: 10, width: 200, height: 100)
        let (window, frame) = try enterFullScreen(from: resizable(place))
        local.handle(resizable(local.geometry.pixelBounds))
        window.toggleFullScreen(nil)
        finishLeaving(window, frame: frame)
        XCTAssertEqual(toggles, 2)
        XCTAssertFalse(local.canToggleFullScreen(window))
        window.toggleFullScreen(nil)
        XCTAssertEqual(toggles, 2)
        XCTAssertEqual(window.placed?.frame, place, "Not the size of the display, which Windows still has")
        local.handle(resizable(place))
        window.toggleFullScreen(nil)
        XCTAssertEqual(toggles, 3)
        XCTAssertEqual(window.placed?.frame, place)
    }

    func testAWindowWhoseDisplayIsGoneStaysWhereWindowsHasIt() throws {
        let (window, frame) = try enterFullScreen(from: resizable(KafesRect(x: 10, y: 10, width: 200, height: 100)))
        local.handle(resizable(local.geometry.pixelBounds, visible: false))
        finishLeaving(window, frame: frame)
        local.follow(DesktopGeometry(screenFrame: CGRect(x: frame.maxX + 50, y: 0, width: 800, height: 600), scale: 1))
        control.calls.removeAll()
        let there = KafesRect(x: 0, y: 0, width: 700, height: 500)
        local.handle(resizable(there))
        XCTAssertTrue(control.calls.isEmpty)
        XCTAssertEqual(window.frame, local.geometry.screenRect(for: there))
    }

    func testAnAppReturnsFromFullScreenAfterItsDockAppEnded() throws {
        let place = KafesRect(x: 10, y: 10, width: 200, height: 100)
        let maximized = KafesRect(x: 0, y: 30, width: 700, height: 500)
        for state in [KAFES_SHOW_NORMAL, KAFES_SHOW_MAXIMIZED] {
            // What the Dock app does.
            toggles = 0
            router.handle(resizable(place))
            router.handle(.applicationID(window: 1, id: "app.exe"))
            let first = try XCTUnwrap(links.last)
            var reported: RemoteWindow.Home?
            let (_, frame) = try enterFullScreen(from: resizable(state == KAFES_SHOW_NORMAL ? place : maximized, state: state)) {
                reported = $1
                self.router.homeChanged($0, $1)
            }
            let full = local.geometry.pixelBounds
            if state == KAFES_SHOW_MAXIMIZED { local.handle(resizable(place)) }
            for home in [try XCTUnwrap(reported), nil] {
                let message = DockRequest.home(id: 1, home)
                XCTAssertEqual(try JSONDecoder().decode(DockRequest.self, from: JSONEncoder().encode(message)), message)
            }

            router.handle(resizable(full, visible: false))
            let deadline = Date().addingTimeInterval(5)
            while !first.ended, Date() < deadline { wait(0.05) }
            XCTAssertTrue(first.ended)
            // The next one.
            router.handle(resizable(full))
            let second = try XCTUnwrap(links.last)
            XCTAssertFalse(second === first)
            let geometry = local.geometry
            local.closeAll()
            local = WindowManager(control: control, geometry: geometry)
            local.onHomeChanged = { reported = $1 }
            control.calls.removeAll()
            for command in second.received {
                if let event = command.update { local.handle(event) }
                if case let .home(id, home) = command { local.returnHome(id, home) }
            }
            let move = RemoteInput.move(id: 1, frame: place)
            XCTAssertEqual(control.calls, state == KAFES_SHOW_NORMAL ? [move] : [move, .maximize(1)])
            XCTAssertEqual(local.remoteWindows.first?.frame, frame)
            XCTAssertNotNil(reported, "Windows has yet to move it")
            local.handle(resizable(place))
            if state == KAFES_SHOW_MAXIMIZED { local.handle(resizable(maximized, state: state)) }
            XCTAssertNil(reported, "It is there")
            local.closeAll()
            router.handle(.windowDeleted(1))
        }
    }

    func testAWindowMacOSKeepsOutOfFullScreenGoesOnAsBefore() throws {
        let timeout = WindowManager.fullScreenTimeout
        WindowManager.fullScreenTimeout = 0.05
        defer { WindowManager.fullScreenTimeout = timeout }
        let screen = try XCTUnwrap(NSScreen.screens.first)
        local = WindowManager(control: control, geometry: DesktopGeometry(screenFrame: screen.frame, scale: 1))
        local.animateFullScreen = { _ in }
        local.handle(resizable(KafesRect(x: 10, y: 10, width: 200, height: 100)))
        local.handle(pixels(1))
        let window = try XCTUnwrap(local.remoteWindows.first)
        window.toggleFullScreen(nil)
        XCTAssertNotNil(window.fullScreen)
        let moved = KafesRect(x: 30, y: 20, width: 200, height: 100)
        local.handle(resizable(moved))
        wait(until: window.fullScreen == nil)
        XCTAssertNil(window.fullScreen)
        XCTAssertEqual(window.frame, local.geometry.screenRect(for: moved))
        XCTAssertTrue(local.canToggleFullScreen(window))
    }

    func testAMaximizedWindowIsMaximizedAgainAfterFullScreen() throws {
        let maximized = KafesRect(x: 0, y: 30, width: 700, height: 500)
        let (window, frame) = try enterFullScreen(from: resizable(maximized, state: KAFES_SHOW_MAXIMIZED))
        XCTAssertEqual(control.calls, [.restore(1)])
        local.handle(resizable(maximized, state: KAFES_SHOW_MAXIMIZED))
        XCTAssertEqual(toggles, 1, "Windows has not restored it yet")
        let place = KafesRect(x: 10, y: 10, width: 200, height: 100)
        local.handle(resizable(place))
        XCTAssertEqual(control.calls.last, .move(id: 1, frame: local.geometry.pixelBounds))
        window.toggleFullScreen(nil)
        control.calls.removeAll()
        finishLeaving(window, frame: frame)
        XCTAssertEqual(control.calls, [.move(id: 1, frame: place), .maximize(1)])
    }

    func testFullScreenWaitsForThePlaceAWindowIsRestoredTo() throws {
        let maximized = KafesRect(x: 0, y: 30, width: 700, height: 500)
        let place = KafesRect(x: 10, y: 10, width: 200, height: 100)
        // Windows can say so before it tells the new place, or the place is the same one.
        for restored in [place, maximized] {
            toggles = 0
            let (window, frame) = try enterFullScreen(from: resizable(maximized, state: KAFES_SHOW_MAXIMIZED))
            local.handle(resizable(maximized))
            XCTAssertEqual(control.calls, [.restore(1)])
            if restored == place { local.handle(resizable(place)) } else { wait(WindowManager.moveTimeout + 0.2) }
            XCTAssertEqual(control.calls, [.restore(1), .move(id: 1, frame: local.geometry.pixelBounds)])
            window.toggleFullScreen(nil)
            control.calls.removeAll()
            finishLeaving(window, frame: frame)
            XCTAssertEqual(control.calls, [.move(id: 1, frame: restored), .maximize(1)])
            local.closeAll()
        }
    }

    func testAWindowRestoredWhileItEntersFullScreenFillsTheDisplay() throws {
        let maximized = KafesRect(x: 0, y: 30, width: 700, height: 500)
        let place = KafesRect(x: 10, y: 10, width: 200, height: 100)
        let (window, frame) = try enterFullScreen(from: resizable(maximized, state: KAFES_SHOW_MAXIMIZED), whileEntering: {
            local.handle(resizable(place))
            XCTAssertTrue(control.calls.isEmpty, "The display is not the window's yet")
        })
        XCTAssertEqual(control.calls, [.move(id: 1, frame: local.geometry.pixelBounds)])
        window.toggleFullScreen(nil)
        control.calls.removeAll()
        finishLeaving(window, frame: frame)
        XCTAssertEqual(control.calls, [.move(id: 1, frame: place), .maximize(1)])
    }

    func testAMaximizedWindowFillsTheDisplayWithTheBordersItHasWhenRestored() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first).frame
        // Maximized, its borders are off the desktop.
        let bounds = DesktopGeometry(screenFrame: screen, scale: 1).pixelBounds
        var info = RemoteWindowInfo(
            id: 1, ownerID: 0, style: 0x10CF_0000, extendedStyle: 0, showState: UInt32(KAFES_SHOW_MAXIMIZED), title: "",
            frame: KafesRect(x: -8, y: -8, width: bounds.width + 16, height: bounds.height + 16), visible: bounds
        )
        _ = try enterFullScreen(from: .windowUpserted(info))
        info.showState = UInt32(KAFES_SHOW_NORMAL)
        info.frame = KafesRect(x: 100, y: 100, width: 314, height: 207)
        info.visible = KafesRect(x: 107, y: 100, width: 300, height: 200)
        local.handle(.windowUpserted(info))
        XCTAssertEqual(control.calls.last, .move(
            id: 1, frame: KafesRect(x: -7, y: 0, width: bounds.width + 14, height: bounds.height + 7)
        ))
    }

    func testMaximizingOrMinimizingInWindowsEndsFullScreen() throws {
        let place = KafesRect(x: 10, y: 10, width: 200, height: 100)
        let maximized = KafesRect(x: 0, y: 30, width: 700, height: 500)
        var reported: RemoteWindow.Home?
        let (window, frame) = try enterFullScreen(from: resizable(place)) { reported = $1 }
        XCTAssertEqual(reported?.after, .normal)
        local.handle(resizable(maximized, state: KAFES_SHOW_MAXIMIZED))
        local.handle(resizable(maximized, state: KAFES_SHOW_MAXIMIZED))
        XCTAssertEqual(toggles, 2)
        XCTAssertEqual(reported?.after, .maximized(restored: place), "Its Dock app may end during the animation")
        control.calls.removeAll()
        finishLeaving(window, frame: frame)
        XCTAssertEqual(control.calls, [.restore(1), .move(id: 1, frame: place), .maximize(1)],
                       "Windows would otherwise restore it to the size of the display")
        XCTAssertEqual(window.frame, local.geometry.screenRect(for: maximized))
        local.handle(resizable(place))
        XCTAssertEqual(window.frame, local.geometry.screenRect(for: maximized), "Only on the way")

        toggles = 0
        local.closeAll()
        let (hidden, before) = try enterFullScreen(from: resizable(place))
        local.handle(resizable(local.geometry.pixelBounds, visible: false))
        XCTAssertEqual(toggles, 2)
        XCTAssertTrue(hidden.isVisible, "It leaves its Space first")
        finishLeaving(hidden, frame: before)
        XCTAssertFalse(hidden.isVisible)
        control.calls.removeAll()
        local.handle(resizable(local.geometry.pixelBounds))
        XCTAssertEqual(control.calls.last, .move(id: 1, frame: place))
        XCTAssertEqual(hidden.frame, before)

        toggles = 0
        local.closeAll()
        let (again, large) = try enterFullScreen(from: resizable(maximized, state: KAFES_SHOW_MAXIMIZED))
        local.handle(resizable(place))
        local.handle(resizable(local.geometry.pixelBounds, visible: false))
        finishLeaving(again, frame: large)
        // The connection drops before the user opens it again.
        local.handle(.interrupted(true))
        local.handle(.interrupted(false))
        control.calls.removeAll()
        local.handle(resizable(local.geometry.pixelBounds))
        XCTAssertEqual(control.calls, [.move(id: 1, frame: place), .maximize(1)])
        XCTAssertEqual(again.frame, large)
    }

    func testOnlyResizableWindowsOnTheDesktopGetFullScreen() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        local.handle(window(1))
        local.handle(pixels(1))
        let fixed = try XCTUnwrap(local.remoteWindows.first)
        local.animateFullScreen = { _ in XCTFail("The window cannot be resized") }
        fixed.toggleFullScreen(nil)
        XCTAssertFalse(local.canToggleFullScreen(fixed))
        XCTAssertTrue(fixed.collectionBehavior.contains(.fullScreenPrimary))
        local = WindowManager(control: control, geometry: DesktopGeometry(screenFrame: screen.frame, scale: 1))
        let place = KafesRect(x: 10, y: 10, width: 200, height: 100)
        // With only a maximize button, then only a frame to resize it by.
        for (style, expected) in [(UInt32(0x10C9_0000), false), (0x10CC_0000, true)] {
            local.handle(resizable(place, style: style))
            local.handle(pixels(1))
            XCTAssertEqual(local.canToggleFullScreen(try XCTUnwrap(local.remoteWindows.first)), expected)
        }
        local.handle(window(2, owner: 1))
        let dialog = try XCTUnwrap(local.remoteWindows.first { $0.info.id == 2 })
        XCTAssertTrue(dialog.collectionBehavior.contains(.fullScreenAuxiliary))

        // The desktop leaves out part of this display.
        let smaller = screen.frame.insetBy(dx: 0, dy: 50)
        local = WindowManager(control: control, geometry: DesktopGeometry(screenFrame: smaller, scale: 1))
        local.handle(resizable(KafesRect(x: 10, y: 10, width: 200, height: 100)))
        local.handle(pixels(1))
        XCTAssertFalse(local.canToggleFullScreen(try XCTUnwrap(local.remoteWindows.first)))
    }

    func testMovesByMacOSReachWindowsOnce() throws {
        local.handle(window(1))
        local.handle(pixels(1))
        let window = try XCTUnwrap(local.remoteWindows.first)
        control.calls.removeAll()
        local.handle(self.window(1))
        wait(WindowManager.settleDelay * 2)
        XCTAssertTrue(control.calls.isEmpty, "The server's own frame is not a move")

        // Tiling animates the window through several frames.
        for step in 1...3 { window.setFrame(CGRect(x: 0, y: 0, width: 200 + 100 * step, height: 600), display: true) }
        local.handle(self.window(1, title: "Still busy"))
        XCTAssertEqual(window.frame.width, 500)
        wait(until: !control.calls.isEmpty)
        let half = KafesRect(x: 0, y: 0, width: 500, height: 600)
        XCTAssertEqual(control.calls, [.move(id: 1, frame: half)])

        var info = try XCTUnwrap(windowInfo(self.window(1)))
        info.frame = half
        info.visible = half
        local.handle(.windowUpserted(info))
        XCTAssertNil(window.drag)
        XCTAssertEqual(window.frame, CGRect(x: 0, y: 0, width: 500, height: 600))

        // An app that refuses the size gets its own way.
        window.setFrame(CGRect(x: 0, y: 0, width: 100, height: 100), display: true)
        wait(until: window.frame.width == 500)
        XCTAssertEqual(window.frame, CGRect(x: 0, y: 0, width: 500, height: 600))
    }

    func testAMoveDuringAnotherStartsWhereTheFirstDid() throws {
        local.handle(window(1))
        local.handle(pixels(1))
        let window = try XCTUnwrap(local.remoteWindows.first)
        control.calls.removeAll()
        window.setFrame(CGRect(x: 0, y: 0, width: 500, height: 600), display: true)
        wait(until: !control.calls.isEmpty)
        // Windows answers the first move once the next has begun.
        window.setFrame(CGRect(x: 100, y: 0, width: 300, height: 600), display: true)
        var info = try XCTUnwrap(windowInfo(self.window(1)))
        info.frame = KafesRect(x: 0, y: 0, width: 500, height: 600)
        info.visible = info.frame
        local.handle(.windowUpserted(info))
        control.calls.removeAll()
        wait(until: !control.calls.isEmpty)
        XCTAssertEqual(control.calls, [.move(id: 1, frame: KafesRect(x: 100, y: 0, width: 300, height: 600))])
    }

    func testAWindowListedAfterTheDisplaysChangeStaysInPlace() throws {
        local.handle(window(1))
        local.handle(pixels(1))
        let window = try XCTUnwrap(local.remoteWindows.first)
        let frame = window.frame
        local.handle(.interrupted(true))
        local.handle(.interrupted(false))
        control.calls.removeAll()
        local.follow(DesktopGeometry(screenFrame: CGRect(x: -1000, y: 0, width: 1800, height: 900), scale: 1))
        XCTAssertTrue(control.calls.isEmpty, "Windows may have closed it")
        local.handle(self.window(1))
        XCTAssertEqual(control.calls.last, .move(id: 1, frame: KafesRect(x: 1010, y: 310, width: 200, height: 100)))
        XCTAssertEqual(window.frame, frame)
        control.calls.removeAll()
        local.handle(self.window(1))
        XCTAssertEqual(window.frame, frame)
        XCTAssertTrue(control.calls.isEmpty)
    }

    func testAMaximizedWindowStaysMaximizedWhenTheDisplaysChange() throws {
        var info = try XCTUnwrap(windowInfo(window(1)))
        info.showState = UInt32(KAFES_SHOW_MAXIMIZED)
        local.handle(.windowUpserted(info))
        let window = try XCTUnwrap(local.remoteWindows.first)
        let frame = window.frame
        control.calls.removeAll()
        local.follow(DesktopGeometry(screenFrame: CGRect(x: -1000, y: 0, width: 1800, height: 900), scale: 1))
        XCTAssertTrue(control.calls.isEmpty)
        XCTAssertNil(window.drag)
        XCTAssertEqual(window.frame, frame)
    }

    func testWindowsStayInPlaceWhenTheDisplaysChange() throws {
        router.handle(window(1))
        router.handle(.applicationID(window: 1, id: ""))
        router.handle(window(2, title: "Other"))
        router.handle(.applicationID(window: 2, id: "other.exe"))
        router.handle(pixels(1))
        let window = try XCTUnwrap(local.remoteWindows.first)
        let frame = window.frame
        control.calls.removeAll()
        // A display appears to the left of, and higher than, the one there was.
        let wider = DesktopGeometry(screenFrame: CGRect(x: -1000, y: 0, width: 1800, height: 900), scale: 1)
        router.follow(wider)
        XCTAssertEqual(links[0].received.last, .geometry(wider))
        let moved = KafesRect(x: 1010, y: 310, width: 200, height: 100)
        XCTAssertEqual(control.calls, [.move(id: 1, frame: moved)])
        // The server's list still has the old place.
        router.handle(self.window(1))
        XCTAssertEqual(window.frame, frame)
        var info = try XCTUnwrap(windowInfo(self.window(1)))
        info.frame = moved
        info.visible = moved
        router.handle(.windowUpserted(info))
        XCTAssertNil(window.drag)
        XCTAssertEqual(window.frame, frame)
    }

    func testDesktopWaitsForFullScreenTransitionsAndCancelsStaleResizes() throws {
        let host = local.takeWorkspace()
        var requests: [DesktopGeometry] = []
        local.onDesktopResize = {
            requests.append($0)
            return true
        }
        local.showDesktop(in: host, onClose: {})
        local.handle(pixels(0))

        let view = try XCTUnwrap(host.firstResponder as? RemoteContentView)
        func key(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: host.windowNumber,
                context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0
            ))
        }
        view.keyDown(with: try key(.keyDown))

        // Drive AppKit's transition notifications without changing the test runner's Space.
        host.windowWillEnterFullScreen(Notification(name: NSWindow.willEnterFullScreenNotification))
        host.setContentSize(CGSize(width: 600, height: 300))
        waitPastResizeDelay()
        XCTAssertTrue(requests.isEmpty)
        host.windowDidEnterFullScreen(Notification(name: NSWindow.didEnterFullScreenNotification))
        waitForDesktopResize(host)
        XCTAssertEqual(requests, [host.desktopGeometry])

        // Windows may already have moved the control under the pointer.
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: CGPoint(x: 100, y: 150), modifierFlags: [], timestamp: 0,
            windowNumber: host.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        let wheelEvent = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                                wheel1: 1, wheel2: 0, wheel3: 0))
        let wheel = try XCTUnwrap(NSEvent(cgEvent: wheelEvent))
        XCTAssertTrue(wheel.phase.isEmpty)
        control.calls.removeAll()
        view.mouseDown(with: click)
        view.scrollWheel(with: wheel)
        view.keyUp(with: try key(.keyUp))
        view.keyDown(with: try key(.keyDown))
        view.insertText("stale", replacementRange: NSRange(location: NSNotFound, length: 0))
        func modifier(_ code: UInt16, _ flags: UInt) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .flagsChanged, location: .zero, modifierFlags: .init(rawValue: flags), timestamp: 0,
                windowNumber: host.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: code
            ))
        }
        view.flagsChanged(with: try modifier(0x3B, 0x0001))
        view.flagsChanged(with: try modifier(0x38, 0x0003))
        view.flagsChanged(with: try modifier(0x38, 0x0001))
        XCTAssertEqual(control.calls, [.up(0)])
        control.calls.removeAll()
        func paintResize() {
            let size = host.desktopGeometry.pixelSize
            local.handle(.desktopReset(width: 1600, height: 1000))
            XCTAssertTrue(host.awaitingResize)
            local.handle(.windowPixels(id: 0, contentWidth: Int(size.width), contentHeight: Int(size.height),
                                       region: KafesRect(x: 0, y: 0, width: 1, height: 1), bgra: Data([1, 2, 3, 255])))
        }
        paintResize()
        XCTAssertEqual(control.calls, [.down(59)])
        view.flagsChanged(with: try modifier(0x3B, 0))
        XCTAssertEqual(control.calls.last, .up(59))
        control.calls.removeAll()
        view.scrollWheel(with: wheel)
        guard case .mouseMove = control.calls.first, case .mouseWheel = control.calls.last else {
            return XCTFail("Expected motion then scrolling, got \(control.calls)")
        }
        view.mouseDown(with: click)
        guard case .mouseButton(_, _, _, true) = control.calls.last else { return XCTFail("Missing mouse down") }

        host.windowWillExitFullScreen(Notification(name: NSWindow.willExitFullScreenNotification))
        host.setContentSize(CGSize(width: 520, height: 360))
        host.setContentSize(CGSize(width: 400, height: 400))
        host.windowDidExitFullScreen(Notification(name: NSWindow.didExitFullScreenNotification))
        waitForDesktopResize(host)
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.last, host.desktopGeometry)
        paintResize()

        host.windowDidResize(Notification(name: NSWindow.didResizeNotification))
        waitPastResizeDelay()
        XCTAssertEqual(requests.count, 2)
        host.setContentSize(CGSize(width: 500, height: 300))
        local.sessionReconnecting()
        waitPastResizeDelay()
        XCTAssertEqual(requests.count, 2)
    }

    func testDesktopForwardsLatestSizeAndWaitsForPaintEvenAtTheSameResolution() {
        let host = local.takeWorkspace()
        var requests: [DesktopGeometry] = []
        local.onDesktopResize = {
            requests.append($0)
            return true
        }
        local.showDesktop(in: host, onClose: {})
        let frame = WindowEvent.windowPixels(id: 0, contentWidth: 640, contentHeight: 480,
                                               region: KafesRect(x: 0, y: 0, width: 1, height: 1),
                                               bgra: Data([1, 2, 3, 255]))
        local.handle(frame)
        host.setContentSize(CGSize(width: 690, height: 380))
        waitForDesktopResize(host)
        XCTAssertEqual(requests, [host.desktopGeometry])
        host.setContentSize(CGSize(width: 730, height: 440))
        waitPastResizeDelay()
        XCTAssertEqual(requests.count, 1)
        // Ignore ordinary paints until Windows confirms the resize. This
        // server limits both requested layouts to the original 640 × 480.
        local.handle(frame)
        XCTAssertTrue(host.awaitingResize)
        local.handle(.desktopReset(width: 1600, height: 1000))
        XCTAssertTrue(host.awaitingResize)
        local.handle(frame)
        waitForDesktopResize(host)
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.last, host.desktopGeometry)
        local.handle(.desktopReset(width: 1600, height: 1000))
        XCTAssertTrue(host.awaitingResize)
        local.handle(frame)
        XCTAssertFalse(host.awaitingResize)

        // A resize during reactivation must survive a reconnect, without
        // submitting old input to the replacement RDP connection.
        host.setContentSize(CGSize(width: 620, height: 330))
        waitForDesktopResize(host)
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests.last, host.desktopGeometry)
        host.setContentSize(CGSize(width: 580, height: 420))
        local.sessionReconnecting()
        local.handle(.desktopReset(width: 1600, height: 1000))
        local.handle(frame)
        waitForDesktopResize(host)
        XCTAssertEqual(requests.count, 4)
        XCTAssertEqual(requests.last, host.desktopGeometry)
        // A transport interruption loses the in-flight request.
        local.sessionReconnecting()
        local.handle(.desktopReset(width: 1600, height: 1000))
        local.handle(frame)
        waitForDesktopResize(host)
        XCTAssertEqual(requests.count, 5)
        XCTAssertEqual(requests.last, host.desktopGeometry)

        // A resize fallback already requested that size. Do not immediately
        // retry when the server chooses a smaller bitmap.
        local.sessionReconnecting(.resize)
        local.handle(.desktopReset(width: 1600, height: 1000))
        local.handle(frame)
        waitPastResizeDelay()
        XCTAssertEqual(requests.count, 5)
    }

    func testDesktopWaitsForFreshPixelsBeforeAcceptingInput() throws {
        let host = local.takeWorkspace()
        local.showDesktop(in: host, onClose: {})
        XCTAssertTrue(host.desktop.subviews.isEmpty)
        local.handle(pixels(0))
        let old = try XCTUnwrap(host.firstResponder as? RemoteContentView)
        local.sessionReconnecting()
        XCTAssertTrue(host.desktop.subviews.isEmpty)
        XCTAssertFalse(host.firstResponder === old)
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: host.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        control.calls.removeAll()
        old.mouseDragged(with: event)
        old.insertText("stale", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(control.calls.isEmpty)
        local.handle(.windowPixels(id: 0, contentWidth: 400, contentHeight: 250,
                                   region: KafesRect(x: 0, y: 0, width: 1, height: 1), bgra: Data([1, 2, 3, 255])))
        let fresh = try XCTUnwrap(host.firstResponder as? RemoteContentView)
        XCTAssertFalse(fresh === old)
        XCTAssertEqual(host.desktop.bounds.width, 400, accuracy: 0.001)
        XCTAssertEqual(host.desktop.bounds.height, 250, accuracy: 0.001)
        fresh.insertText("live", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(control.calls, [.text("live")])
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

    func testWindowThatOnlyFlashesUpGetsNoDockApp() throws {
        router.mayFlash = { $0 == "console" }
        router.flashTimeout = 0.1
        router.handle(window(1))
        router.handle(.applicationID(window: 1, id: "console"))
        XCTAssertTrue(links.isEmpty)
        router.handle(window(1, shown: false))
        RunLoop.main.run(until: Date() + 0.3)
        XCTAssertTrue(links.isEmpty)
        XCTAssertFalse(local.remoteWindows.contains { $0.info.id == 1 })

        router.handle(window(2))
        router.handle(.applicationID(window: 2, id: "console"))
        RunLoop.main.run(until: Date() + 0.3)
        XCTAssertEqual(links.first?.windowIDs.contains(2), true, "one that stays is the user's")
        XCTAssertEqual(router.openApps.map(\.appID), ["console"])
    }

    func testAConsoleThatFlashesUpDoesNotKeepTheKeyboard() throws {
        router.mayFlash = { $0 == "console" }
        router.handle(window(1, title: "Notepad"))
        router.handle(.applicationID(window: 1, id: "notepad"))
        router.handle(.activeWindow(1))
        // It can be anything until Windows says what it is, and can be active before it is listed.
        router.handle(.activeWindow(2))
        router.handle(window(2))
        XCTAssertFalse(control.activated)
        router.handle(.applicationID(window: 2, id: "console"))
        XCTAssertEqual(control.calls, [.activateWindow(id: 1, active: true)])

        // Also if it takes the keyboard again, but not if the user goes to another window.
        control.calls.removeAll()
        router.handle(.activeWindow(1))
        router.handle(.activeWindow(2))
        XCTAssertEqual(control.calls, [.activateWindow(id: 1, active: true)])
        control.calls.removeAll()
        router.handle(window(3, title: "Calculator"))
        router.handle(.applicationID(window: 3, id: "calculator"))
        router.handle(.activeWindow(3))
        XCTAssertFalse(control.activated)

        // Nor does a window come back that the user minimized.
        router.handle(window(3, title: "Calculator", shown: false, minimized: true))
        router.handle(.activeWindow(2))
        XCTAssertFalse(control.activated)
    }

    func testAConsoleOfTheUserKeepsTheKeyboard() throws {
        router.mayFlash = { $0 == "console" }
        router.flashTimeout = 0.1
        router.handle(window(1))
        router.handle(.applicationID(window: 1, id: "notepad"))
        router.handle(.activeWindow(1))
        router.handle(window(2))
        router.handle(.applicationID(window: 2, id: "console"))
        wait(0.3)
        router.handle(.activeWindow(2))
        XCTAssertFalse(control.activated, "one that stays is the user's")
    }

    func testAMinimizedConsoleGetsNoDockAppWhileItsCommandRuns() throws {
        var running = true
        router.mayFlash = { _ in running }
        router.flashTimeout = 0.1
        router.handle(window(1))
        router.handle(.applicationID(window: 1, id: "console"))
        router.handle(window(1, shown: false, minimized: true))
        RunLoop.main.run(until: Date() + 0.3)
        XCTAssertTrue(links.isEmpty)
        running = false
        RunLoop.main.run(until: Date() + 0.3)
        XCTAssertEqual(links.first?.windowIDs.contains(1), true, "nothing else would show it")
    }

    // MARK: Gestures and drops

    /// AppKit offers no way to make a gesture event.
    private final class Gesture: NSEvent {
        var amount: CGFloat = 0
        var step: NSEvent.Phase = .changed
        var flags: NSEvent.ModifierFlags = []
        override var magnification: CGFloat { amount }
        override var deltaX: CGFloat { amount }
        override var phase: NSEvent.Phase { step }
        override var modifierFlags: NSEvent.ModifierFlags { flags }
        override var locationInWindow: NSPoint { .zero }

        static func of(_ amount: CGFloat, _ step: NSEvent.Phase = .changed, flags: NSEvent.ModifierFlags = []) -> Gesture {
            let gesture = Gesture()
            (gesture.amount, gesture.step, gesture.flags) = (amount, step, flags)
            return gesture
        }
    }

    private func showWindow() throws -> RemoteWindow {
        local.handle(window(1))
        local.handle(pixels(1))
        control.calls.removeAll()
        return try XCTUnwrap(local.remoteWindows.first)
    }

    private var keysAndWheel: [RemoteInput] {
        control.calls.filter {
            switch $0 {
            case .key, .mouseWheel: return true
            default: return false
            }
        }
    }

    func testPinchZoomsInWholeNotchesWhileItHoldsControl() throws {
        let view = try showWindow().remoteView
        let control: UInt16 = 0x3B
        view.magnify(with: Gesture.of(0, .began))
        for _ in 0..<5 { view.magnify(with: Gesture.of(0.03)) }
        XCTAssertEqual(keysAndWheel, [.down(control), .mouseWheel(vertical: true, units: 120)])
        view.magnify(with: Gesture.of(-0.2))
        view.magnify(with: Gesture.of(0, .ended))
        XCTAssertEqual(keysAndWheel.dropFirst(2), [.mouseWheel(vertical: true, units: -240), .up(control)])

        // One too small to zoom presses nothing.
        self.control.calls.removeAll()
        for gesture in [Gesture.of(0, .began), .of(0.05), .of(0, .ended)] { view.magnify(with: gesture) }
        XCTAssertEqual(keysAndWheel, [])

        // The user holds Ctrl, which stays down.
        for gesture in [Gesture.of(0, .began), .of(0.1, flags: .control), .of(0, .ended)] { view.magnify(with: gesture) }
        XCTAssertEqual(keysAndWheel, [.mouseWheel(vertical: true, units: 120)])
    }

    func testPinchAndUserEachKeepTheirHoldOnControl() throws {
        let view = try showWindow().remoteView
        let press = typist(view)
        let control: UInt16 = 0x3B
        for (code, flag) in [(control, UInt(0x0001)), (0x37, 0x0008)] {
            // Letting go of the key does not end the zoom.
            self.control.calls.removeAll()
            for gesture in [Gesture.of(0, .began), .of(0.1)] { view.magnify(with: gesture) }
            press(code, true, flag)
            press(code, false, 0)
            XCTAssertEqual(keysAndWheel.suffix(3), [.down(code), .up(code), .down(control)])

            // Nor does the end of the zoom let go of the key.
            press(code, true, flag)
            view.magnify(with: Gesture.of(0, .ended))
            XCTAssertEqual(keysAndWheel.suffix(3), [.down(code), .up(control), .down(code)])
            press(code, false, 0)
            XCTAssertEqual(keysAndWheel.last, .up(code))
        }
    }

    func testAPinchPressesNoKeyThatATextShortcutLetGo() throws {
        let view = try showWindow().remoteView
        let press = typist(view)
        let command: UInt16 = 0x37, left: UInt16 = 0x7B
        func pinch() {
            control.calls.removeAll()
            for gesture in [Gesture.of(0, .began), .of(0.1), .of(0, .ended)] { view.magnify(with: gesture) }
        }
        let zoom: [RemoteInput] = [.down(0x3B), .mouseWheel(vertical: true, units: 120), .up(0x3B)]
        press(command, true, 0x100008)
        press(left, true, 0xB00008)
        XCTAssertTrue(control.calls.contains(.up(command)), "Home goes without Ctrl")
        press(left, false, 0xB00008)
        pinch()
        XCTAssertEqual(keysAndWheel, zoom)
        press(command, false, 0)
        pinch()
        XCTAssertEqual(keysAndWheel, zoom)
    }

    func testAnInterruptedPinchLeavesNoKeyDown() throws {
        let view = try showWindow().remoteView
        view.magnify(with: Gesture.of(0, .began))
        view.magnify(with: Gesture.of(0.1))
        local.handle(.interrupted(true))
        XCTAssertEqual(control.calls.last, .releaseAll)
        control.calls.removeAll()
        view.magnify(with: Gesture.of(0.5))
        view.magnify(with: Gesture.of(0, .ended))
        XCTAssertEqual(control.calls, [])
    }

    func testSwipeGoesBackAndForward() throws {
        let view = try showWindow().remoteView
        for direction: CGFloat in [1, -1, 0] { view.swipe(with: Gesture.of(direction)) }
        let buttons = control.calls.compactMap { call -> String? in
            guard case let .mouseButton(_, _, button, pressed) = call else { return nil }
            return "\(button) \(pressed)"
        }
        XCTAssertEqual(buttons, ["back true", "back false", "forward true", "forward false"])
    }

    private final class Drag: NSObject, NSDraggingInfo {
        let draggingPasteboard = NSPasteboard(name: .init("KafesTest-\(UUID().uuidString)"))
        var draggingSourceOperationMask: NSDragOperation = [.copy, .generic]
        var draggingDestinationWindow: NSWindow?
        var draggingLocation = NSPoint.zero
        var draggedImageLocation = NSPoint.zero
        var draggedImage: NSImage?
        var draggingSource: Any?
        var draggingSequenceNumber = 1
        var draggingFormation = NSDraggingFormation.default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        var springLoadingHighlight = NSSpringLoadingHighlight.none
        func slideDraggedImage(to screenPoint: NSPoint) {}
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                    searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                    using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
        func resetSpringLoading() {}

        @MainActor init(_ files: [URL]) {
            super.init()
            draggingPasteboard.clearContents()
            draggingPasteboard.writeObjects(files as [NSURL])
        }

        deinit { draggingPasteboard.releaseGlobally() }
    }

    func testDroppedFilesActivateTheWindowFirst() throws {
        let window = try showWindow()
        let view = window.remoteView
        let file = URL(fileURLWithPath: "/etc/hosts", isDirectory: false)
        let drag = Drag([file])
        XCTAssertEqual(view.draggingEntered(drag), [], "Windows gets no files")

        var dropped: [([URL], UInt32)] = []
        local.onDrop = { [unowned self] in
            XCTAssertEqual(control.calls.first, .activateWindow(id: 1, active: true))
            dropped.append(($0, $1))
        }
        XCTAssertEqual(view.draggingEntered(drag), .copy)
        XCTAssertEqual(view.draggingEntered(Drag([file, URL(fileURLWithPath: "/etc", isDirectory: true)])), [])
        XCTAssertTrue(view.performDragOperation(drag))
        XCTAssertEqual(dropped.map(\.0), [[file]])
        XCTAssertEqual(dropped.map(\.1), [1])

        local.handle(.interrupted(true))
        XCTAssertEqual(view.draggingEntered(drag), [])
        XCTAssertFalse(view.performDragOperation(drag))
        XCTAssertEqual(dropped.count, 1)
    }

    func testDockAppPassesDroppedFilesOn() throws {
        let bundle = DockAppBundle(url: URL(fileURLWithPath: "/"), bundleID: "test", name: "test")
        let host = DockAppHost(bundle: bundle, geometry: geometry, takesFiles: true, control: control)
        let (kafes, app) = try dockChannels()
        defer { host.end(); app.close() }
        let file = URL(fileURLWithPath: "/tmp/ü.txt")
        app.onMessage = { [unowned app] command in
            if case .setup(_, _, _, takesFiles: true) = command { app.send(.dropped([file], window: 7)) }
        }
        let arrived = expectation(description: "drop")
        host.onDrop = { files, window in
            XCTAssertEqual(files, [file])
            XCTAssertEqual(window, 7)
            arrived.fulfill()
        }
        app.start()
        kafes.start()
        host.attach(kafes)
        wait(for: [arrived], timeout: 3)
    }

    func testDockMenuOffersWhatTheAppCanDo() {
        let app = DockAppDelegate()
        func titles(_ opens: Bool, _ kept: Bool?) -> [String]? {
            DockAppDelegate.dockMenu(target: app, opensNewWindows: opens, kept: kept)?.items.map(\.title)
        }
        XCTAssertNil(titles(false, nil))
        XCTAssertEqual(titles(false, false), ["Keep in Start Menu"])
        XCTAssertEqual(titles(true, true), ["New Window", "Remove from Start Menu"])
    }

    func testLateAppIDReplaysFocusAndLatestPaintWithOwnedDialog() throws {
        front = "dev.kafes.Kafes"
        router.handle(window(1))
        router.handle(window(2, owner: 1))
        for _ in 0..<50 { router.handle(pixels(1)) }
        router.handle(.activeWindow(2))
        router.handle(.zOrder([2, 1]))
        router.handle(.cursor(.hidden))
        let area = KafesRect(x: 13, y: 15, width: 2, height: 14)
        router.handle(.textInputArea(area))
        router.handle(.applicationID(window: 1, id: "paint"))
        let link = try XCTUnwrap(links.first)
        XCTAssertEqual(requested, [1])
        XCTAssertEqual(link.windowIDs, [1, 2])
        XCTAssertTrue(link.received.contains(.display(.activeWindow(2))))
        XCTAssertTrue(link.received.contains(.activate))
        XCTAssertTrue(link.received.contains(.display(.zOrder([2, 1]))))
        XCTAssertTrue(link.received.contains(.display(.cursor(.hidden))))
        XCTAssertTrue(link.received.contains(.display(.textInputArea(area))))
        XCTAssertEqual(link.received.filter { if case .windowPixels = $0.update { return true }; return false }.count, 1)
    }

    func testAWindowIsIdentifiedAgainAfterAReconnection() throws {
        router.handle(window(1))
        requested = []
        router.handle(.interrupted(true))
        wait(0.1)
        XCTAssertTrue(local.remoteWindows.isEmpty, "No answer could come")
        router.handle(.interrupted(false))
        XCTAssertTrue(requested.isEmpty)
        router.handle(window(1))
        XCTAssertEqual(requested, [1])
        router.handle(.applicationID(window: 1, id: "paint"))
        XCTAssertEqual(links.first?.windowIDs, [1])
        XCTAssertTrue(local.remoteWindows.isEmpty)
    }

    func testOldTimeoutCannotClaimAReusedWindowID() throws {
        router.resolveTimeout = 0.01
        router.handle(window(1))
        router.handle(.activeWindow(1))
        router.handle(.windowDeleted(1))
        router.resolveTimeout = 1
        router.handle(window(1))
        wait(0.07)
        router.handle(.applicationID(window: 1, id: "paint"))
        let link = try XCTUnwrap(links.first)
        XCTAssertEqual(link.windowIDs, [1])
        XCTAssertFalse(link.received.contains(.display(.activeWindow(1))))
        XCTAssertTrue(local.remoteWindows.isEmpty)
    }

    func testRemoteInputAreaPositionsTheIMEInScreenCoordinates() throws {
        local.handle(window(1))
        let window = try XCTUnwrap(local.remoteWindows.first)
        let area = KafesRect(x: 40, y: 50, width: 1, height: 18)
        local.handle(.textInputArea(area))
        let range = NSRange(location: 0, length: 0)
        window.remoteView.setMarkedText("漢", selectedRange: range, replacementRange: range)
        XCTAssertEqual(window.remoteView.firstRect(forCharacterRange: range, actualRange: nil), geometry.screenRect(for: area))
        window.remoteView.insertText("漢", replacementRange: range)
        XCTAssertEqual(control.calls.last, .text("漢"))
        local.handle(.textInputArea(nil))
        XCTAssertNil(local.textInputFrame)
    }

    func testScrollingKeepsFractionsButNeverQueuesWholeStepsBehindAReversal() {
        var scroll = ScrollDelta()
        func units(_ y: CGFloat, precise: Bool) -> Int16 {
            scroll.units(x: 0, y: y, precise: precise).vertical
        }
        XCTAssertEqual(units(0.125, precise: true), 0)
        XCTAssertEqual(units(0.125, precise: true), 1)
        XCTAssertEqual(units(180.125, precise: true), 720)
        XCTAssertEqual(units(-2, precise: true), -8)
        XCTAssertEqual(units(3, precise: false), 360)
        XCTAssertEqual(units(-1, precise: false), -120)
        XCTAssertEqual(units(.nan, precise: true), 0)
        XCTAssertEqual(units(100_000, precise: true), .max)
        XCTAssertEqual(units(-1, precise: true), -4)
        XCTAssertEqual(scroll.units(x: 0.125, y: 1, precise: true).horizontal, 0)
        XCTAssertEqual(scroll.units(x: 0.125, y: -1, precise: true).horizontal, -1)
        XCTAssertEqual(scroll.units(x: -1, y: 0, precise: false).horizontal, 120)
    }

    func testScrollingPresentsCompleteFramesWithoutWritingTheCurrentBuffer() throws {
        local.handle(window(1))
        let view = try XCTUnwrap(local.remoteWindows.first?.remoteView)
        let display = try XCTUnwrap(view.subviews.compactMap { $0 as? SurfaceView }.first)
        func paint(_ x: Int32, _ y: Int32, _ value: UInt8) {
            view.paint(contentWidth: 201, contentHeight: 101, region: KafesRect(x: x, y: y, width: 1, height: 1),
                       bgra: Data([value, 0, 0, 255]))
        }
        func pixel(_ buffer: IOSurface, _ x: Int, _ y: Int) -> UInt8 {
            XCTAssertEqual(buffer.lock(options: .readOnly, seed: nil), 0)
            defer { _ = buffer.unlock(options: .readOnly, seed: nil) }
            return buffer.baseAddress.load(fromByteOffset: y * buffer.bytesPerRow + 4 * x, as: UInt8.self)
        }
        paint(0, 0, 11)
        display.updateLayer()
        let first = try XCTUnwrap(display.layer?.contents as? IOSurface)
        XCTAssertEqual(pixel(first, 0, 0), 11)
        paint(0, 0, 22)
        paint(200, 100, 33)
        display.updateLayer()
        let second = try XCTUnwrap(display.layer?.contents as? IOSurface)
        XCTAssertFalse(first === second)
        XCTAssertEqual(pixel(first, 0, 0), 11)
        XCTAssertEqual(pixel(second, 0, 0), 22)
        XCTAssertEqual(pixel(second, 200, 100), 33)
        // A resize can deliver another paint while the compositor still reads both buffers.
        first.incrementUseCount()
        second.incrementUseCount()
        defer { first.decrementUseCount(); second.decrementUseCount() }
        paint(103, 55, 44)
        display.updateLayer()
        let third = try XCTUnwrap(display.layer?.contents as? IOSurface)
        XCTAssertFalse(third === first || third === second)
        XCTAssertEqual(pixel(third, 0, 0), 22)
        XCTAssertEqual(pixel(third, 200, 100), 33)
        XCTAssertEqual(pixel(third, 103, 55), 44)
        XCTAssertEqual(pixel(first, 0, 0), 11)
        XCTAssertEqual(pixel(second, 103, 55), 0)
        // With two busy buffers and the third on screen, fall back instead of allocating a fourth.
        paint(0, 0, 55)
        display.updateLayer()
        XCTAssertEqual(pixel(third, 0, 0), 22)
        guard !(display.layer?.contents is IOSurface) else { return XCTFail("Expected a snapshot") }
        let snapshot = try XCTUnwrap(display.layer?.contents as! CGImage?)
        let bytes = try XCTUnwrap(snapshot.dataProvider?.data) as Data
        XCTAssertEqual(bytes.first, 55)
        view.install(WindowSurface(width: 9, height: 7))
        display.updateLayer()
        let resized = try XCTUnwrap(display.layer?.contents as? IOSurface)
        XCTAssertEqual(resized.width, 9)
        XCTAssertEqual(resized.height, 7)
        XCTAssertEqual(pixel(resized, 0, 0), 0)
        view.install(nil)
        display.updateLayer()
        XCTAssertNil(display.layer?.contents)
    }

    func testScrollCopiesOriginalRowsAtFractionalScaleWithoutTouchingTheMargins() throws {
        let surface = try XCTUnwrap(WindowSurface(width: 5, height: 8))
        let full = KafesRect(x: 0, y: 0, width: 5, height: 8)
        let pixels = Data((0..<40).flatMap { [UInt8($0), 1, 2, 128] })
        let moves: [(Int, [UInt16])] = [(0, [2, 2, 4, 4, 5, 7, 7]), (2, [0, 0, 2, 4, 4, 5])]
        for (top, rows) in moves {
            XCTAssertTrue(surface.write(region: full, bgra: pixels))
            let region = KafesRect(x: 1, y: Int32(top), width: 3, height: UInt32(rows.count))
            let move = WindowScroll(contentWidth: 5, contentHeight: 8, region: region)
            var expected = pixels
            for (index, row) in rows.enumerated() {
                let source = Int(row) * 20 + 4
                let target = (top + index) * 20 + 4
                expected[target..<(target + 12)] = pixels[source..<(source + 12)]
            }
            XCTAssertTrue(surface.scroll(move, rows: rows.withUnsafeBytes { Data($0) }))
            XCTAssertEqual(surface.bgra(rows: 0..<8), expected)
        }
    }

    func testScrollRejectsStaleOrInvalidRowsBeforeChangingAnyPixel() throws {
        let surface = try XCTUnwrap(WindowSurface(width: 1, height: 4))
        let pixels = Data(0..<16)
        XCTAssertTrue(surface.write(region: KafesRect(x: 0, y: 0, width: 1, height: 4), bgra: pixels))
        let region = KafesRect(x: 0, y: 1, width: 1, height: 2)
        let move = WindowScroll(contentWidth: 1, contentHeight: 4, region: region)
        let stale = WindowScroll(contentWidth: 1, contentHeight: 3, region: region)
        XCTAssertFalse(surface.scroll(stale, rows: Data([0, 0, 1, 0])))
        XCTAssertFalse(surface.scroll(move, rows: Data([0, 0])))
        XCTAssertFalse(surface.scroll(move, rows: Data([2, 0, 4, 0])))
        XCTAssertFalse(surface.scroll(move, rows: Data([0, 0, 3, 0])))
        XCTAssertEqual(surface.bgra(rows: 0..<4), pixels)
    }

    func testPicturesReachTheDockAppAsPixelsWithoutRoomAndSurviveItsFailure() throws {
        router.handle(window(1))
        router.handle(.applicationID(window: 1, id: "video.exe"))
        let link = try XCTUnwrap(links.first)
        let all = KafesRect(x: 0, y: 0, width: 200, height: 100)
        let blank = Data(repeating: 255, count: 200 * 100 * 4)
        router.handle(.windowPixels(id: 1, contentWidth: 200, contentHeight: 100, region: all, bgra: blank))
        func update(_ seed: Int) throws -> PictureUpdate {
            let picture = try WindowPictureTests.picture(WindowPictureTests.buffer(width: 208, height: 112, seed: seed), mapped: (200, 100))
            return PictureUpdate(picture, regions: [KafesRect(x: 10, y: 20, width: 150, height: 60)])
        }
        func shown(_ update: PictureUpdate) throws -> Data {
            let surface = try XCTUnwrap(WindowSurface(width: 200, height: 100))
            surface.write(region: all, bgra: blank)
            XCTAssertTrue(surface.show(try XCTUnwrap(update.picture), in: update.regions.map(\.cgRect)))
            return surface.bgra(rows: 0..<100)
        }

        let first = try update(1)
        router.handle(.windowPicture(id: 1, contentWidth: 200, contentHeight: 100, first))
        XCTAssertEqual(link.received.last?.update, .windowPicture(id: 1, contentWidth: 200, contentHeight: 100, first))

        link.sharesPictures = false
        let second = try update(2)
        router.handle(.windowPicture(id: 1, contentWidth: 200, contentHeight: 100, second))
        guard case let .windowPixels(_, _, _, region, bgra) = link.received.last?.update else { return XCTFail("Expected pixels") }
        XCTAssertEqual(region, second.regions[0])
        let expected = try XCTUnwrap(WindowSurface(width: 200, height: 100))
        expected.write(region: all, bgra: blank)
        expected.write(region: region, bgra: bgra)
        XCTAssertEqual(expected.bgra(rows: 0..<100), try shown(second))

        link.sharesPictures = true
        let third = try update(3)
        router.handle(.windowPicture(id: 1, contentWidth: 200, contentHeight: 100, third))
        router.dockAppFailed(bundleID: link.bundleID)
        let recovered = try XCTUnwrap(local.remoteWindows.first?.remoteView.surface)
        XCTAssertEqual(recovered.bgra(rows: 0..<100), try shown(third))
    }

    func testPendingAndRecoveredWindowsRetainScrollOrder() throws {
        router.handle(window(1))
        router.handle(.windowPixels(id: 1, contentWidth: 1, contentHeight: 3,
                                    region: KafesRect(x: 0, y: 0, width: 1, height: 3),
                                    bgra: Data([1, 0, 0, 255, 2, 0, 0, 255, 3, 0, 0, 255])))
        let move = WindowScroll(contentWidth: 1, contentHeight: 3, region: KafesRect(x: 0, y: 0, width: 1, height: 2))
        let event = WindowEvent.windowScroll(id: 1, move: move, rows: Data([1, 0, 2, 0]))
        router.handle(event)
        router.handle(.applicationID(window: 1, id: "paint"))
        let link = try XCTUnwrap(links.first)
        router.handle(event)
        XCTAssertEqual(link.received.last, .display(event))
        router.dockAppFailed(bundleID: link.bundleID)
        let surface = try XCTUnwrap(local.remoteWindows.first?.remoteView.surface)
        XCTAssertEqual(surface.pixel(x: 0, y: 0), 3)
        XCTAssertEqual(surface.pixel(x: 0, y: 1), 3)
    }

    func testMovingAScaledWindowPreservesItsRightAndBottomControls() throws {
        // Windows can map a 400 by 220 window to a 448 by 256 graphics target.
        // It also leaves 8 invisible pixels on the left, right and bottom.
        var info = try XCTUnwrap(windowInfo(window(1)))
        info.frame = KafesRect(x: -100, y: -60, width: 400, height: 220)
        info.visible = KafesRect(x: 0, y: 0, width: 292, height: 152)
        local.handle(.windowUpserted(info))
        let view = try XCTUnwrap(local.remoteWindows.first?.remoteView)
        func paint(_ region: KafesRect) {
            local.handle(.windowPixels(
                id: 1, contentWidth: 448, contentHeight: 256, region: region,
                bgra: Data(repeating: 255, count: Int(region.width * region.height) * 4)
            ))
        }
        func check(at points: [CGPoint], file: StaticString = #filePath, line: UInt = #line) throws {
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            let scale = CGFloat(image.pixelsWide) / view.bounds.width
            for point in points {
                let color = try XCTUnwrap(image.colorAt(x: Int(point.x * scale), y: Int(point.y * scale)))
                XCTAssertGreaterThan(color.alphaComponent, 0.9, "Missing control at \(point)", file: file, line: line)
            }
        }

        paint(KafesRect(x: 420, y: 10, width: 16, height: 16))  // Close button
        paint(KafesRect(x: 118, y: 232, width: 16, height: 12)) // Status bar
        try check(at: [CGPoint(x: 12, y: 144)])

        // Move fully onto the desktop without receiving another pixel update.
        info.frame.x = 100
        info.frame.y = 40
        info.visible = KafesRect(x: 108, y: 40, width: 384, height: 212)
        local.handle(.windowUpserted(info))
        try check(at: [CGPoint(x: 374, y: 15), CGPoint(x: 104, y: 204)])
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
        XCTAssertEqual(shell.received, [.display(window(5, title: "Rdptray")), .display(pixels(5))])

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
            if case let .windowPixels(_, _, _, region, _) = command.update { return region }
            return nil
        }
        XCTAssertEqual(bands, [
            KafesRect(x: 0, y: 0, width: 2048, height: 2048),
            KafesRect(x: 0, y: 2048, width: 2048, height: 952),
        ])
    }

    private func windowInfo(_ event: WindowEvent) -> RemoteWindowInfo? {
        if case let .windowUpserted(info) = event { return info }
        return nil
    }

    func testWindowWithoutAnApplicationIsShownByKafes() {
        router.handle(window(7, title: "Mystery"))
        XCTAssertTrue(local.remoteWindows.isEmpty)
        // The main loop can be busy past the timeout with the fallback still queued.
        let deadline = Date().addingTimeInterval(5)
        while local.remoteWindows.isEmpty && Date() < deadline {
            wait(0.01)
        }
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
        XCTAssertEqual(paint.received.last, .display(.windowDeleted(1)))
        // A new window within the grace period keeps the app.
        router.handle(window(2, title: "B - Paint"))
        router.handle(.applicationID(window: 2, id: "paint"))
        waitPastEndGrace()
        XCTAssertFalse(paint.ended)

        router.handle(.windowDeleted(2))
        wait(until: paint.ended)
        XCTAssertTrue(paint.ended)
    }

    func testHiddenHelperDoesNotKeepDockAppAliveAndCanReturnWithItsPixels() throws {
        router.handle(window(1, title: "A - Paint"))
        router.handle(.applicationID(window: 1, id: "paint"))
        let paint = try XCTUnwrap(links.first)
        router.handle(window(2, title: "Helper", owner: 1, shown: false))
        router.handle(pixels(2))
        router.handle(.windowDeleted(1))
        wait(until: paint.ended)
        XCTAssertTrue(paint.ended)
        XCTAssertTrue(router.appBundleIDs.isEmpty)

        router.handle(window(2, title: "Helper"))
        XCTAssertEqual(links.count, 2)
        let reopened = try XCTUnwrap(links.last)
        XCTAssertEqual(reopened.bundleID, paint.bundleID)
        XCTAssertEqual(reopened.windowIDs, [2])
        XCTAssertEqual(reopened.received.last, .display(pixels(2)))
    }

    func testCloakedWindowEndsDockAppUnlessItReturnsDuringGracePeriod() throws {
        router.handle(window(1))
        router.handle(.applicationID(window: 1, id: "paint"))
        let paint = try XCTUnwrap(links.first)
        var cloaked = try XCTUnwrap(windowInfo(window(1)))
        cloaked.visible = nil // Cloaking leaves the normal show state intact.
        router.handle(.windowUpserted(cloaked))
        router.handle(window(1))
        waitPastEndGrace()
        XCTAssertFalse(paint.ended)

        router.handle(.windowUpserted(cloaked))
        wait(until: paint.ended)
        XCTAssertTrue(paint.ended)
    }

    func testParkedHelpersShareTheRecoveryBudgetWithLiveApps() throws {
        router.recoveryLimit = try XCTUnwrap(WindowSurface(width: 1, height: 1)).allocationSize
        router.handle(window(1))
        router.handle(.applicationID(window: 1, id: "paint"))
        router.handle(window(2, owner: 1, shown: false))
        router.handle(pixels(2))
        router.handle(.windowDeleted(1))
        wait(until: links.first?.ended == true)
        XCTAssertTrue(try XCTUnwrap(links.first).ended)

        // The new visible window needs the only slot. Reopening the helper
        // should still route it, but its old bitmap should have been evicted.
        router.handle(window(3))
        router.handle(.applicationID(window: 3, id: "other"))
        router.handle(pixels(3))
        router.handle(.windowDeleted(3))
        router.handle(window(2))
        let reopened = try XCTUnwrap(links.last)
        XCTAssertEqual(reopened.windowIDs, [2])
        XCTAssertEqual(reopened.received.count, 1, "only window metadata should be replayed")
        router.handle(pixels(2))
        XCTAssertFalse(reopened.ended)
    }

    func testParkedBitmapResizeDeletionAndReattachmentBalanceTheBudget() throws {
        router.recoveryLimit = try XCTUnwrap(WindowSurface(width: 1, height: 1)).allocationSize
        for id: UInt32 in [1, 2, 3] {
            router.handle(window(id, shown: false))
            router.handle(pixels(id))
            router.handle(.applicationID(window: id, id: "app-\(id)"))
            if id == 1 {
                router.handle(.windowDeleted(id))
            } else if id == 2 {
                router.handle(.windowPixels(
                    id: id, contentWidth: 256, contentHeight: 256, region: KafesRect(x: 0, y: 0, width: 1, height: 1),
                    bgra: Data([1, 2, 3, 255])
                ))
            }
        }
        router.handle(window(3))
        let app = try XCTUnwrap(links.first)
        XCTAssertFalse(app.ended)
        XCTAssertEqual(app.received.last, .display(pixels(3)))
        router.handle(window(2))
        let resized = try XCTUnwrap(links.last)
        XCTAssertFalse(resized.ended)
        XCTAssertEqual(resized.windowIDs, [2])
    }

    func testOversizedLiveGroupDoesNotDiscardUnrelatedParkedPixels() throws {
        router.recoveryLimit = try XCTUnwrap(WindowSurface(width: 1, height: 1)).allocationSize
        router.handle(window(1, shown: false))
        router.handle(pixels(1))
        router.handle(.applicationID(window: 1, id: "parked"))
        router.handle(window(2))
        router.handle(.applicationID(window: 2, id: "large"))
        router.handle(.windowPixels(id: 2, contentWidth: 512, contentHeight: 512,
                                    region: KafesRect(x: 0, y: 0, width: 1, height: 1), bgra: Data([1, 2, 3, 255])))
        XCTAssertEqual(local.remoteWindows.map(\.info.id), [2])
        router.handle(window(1))
        XCTAssertEqual(links.last?.received.last, .display(pixels(1)))
    }

    func testParkedWindowReturningMinimizedCanBeRestoredFromTheDock() throws {
        let policy = NSApp.activationPolicy()
        XCTAssertTrue(NSApp.setActivationPolicy(.regular))
        defer { NSApp.setActivationPolicy(policy) }
        let original = FakeLink(bundleID: "app.paint", name: "Paint")
        let replacement = FakeLink(bundleID: original.bundleID, name: original.name)
        let proxy = WindowManager(control: control, geometry: geometry)
        defer { proxy.closeAll() }
        replacement.onSend = { $0.update.map(proxy.handle) }
        router = DockRouter(local: local, requestApplicationID: { _ in }, makeApp: { _, _ in
            original.ended ? replacement : original
        })

        var info = try XCTUnwrap(windowInfo(window(1)))
        info.visible = KafesRect(x: 16, y: 12, width: 188, height: 96)
        let expected = geometry.screenRect(for: try XCTUnwrap(info.visible))
        router.handle(.windowUpserted(info))
        router.handle(.applicationID(window: 1, id: "paint"))
        router.handle(pixels(1))
        info.visible = nil
        router.handle(.windowUpserted(info))
        wait(until: original.ended)
        XCTAssertTrue(original.ended)

        info.showState = RemoteWindowInfo.showMinimized
        info.frame = KafesRect(x: -32000, y: -32000, width: 160, height: 28)
        let minimized = expectation(forNotification: NSWindow.didMiniaturizeNotification, object: nil) {
            ($0.object as? RemoteWindow)?.info.id == 1
        }
        router.handle(.windowUpserted(info))
        wait(for: [minimized], timeout: 5)
        let window = try XCTUnwrap(proxy.remoteWindows.first)
        XCTAssertTrue(window.isMiniaturized)
        XCTAssertEqual(window.frame, expected)
        XCTAssertEqual(window.remoteView.surface?.pixel(x: 0, y: 0), 0x030201)
        XCTAssertTrue(control.restored.isEmpty && !control.activated)

        let reopened = expectation(forNotification: NSWindow.didDeminiaturizeNotification, object: window)
        window.deminiaturize(nil)
        wait(for: [reopened], timeout: 5)
        XCTAssertEqual(control.restored, [1])
    }

    func testMinimizedWindowKeepsDockAppUntilHidden() throws {
        router.handle(window(1))
        router.handle(.applicationID(window: 1, id: "paint"))
        router.handle(window(2))
        router.handle(.applicationID(window: 2, id: "paint"))
        let paint = try XCTUnwrap(links.first)
        var info = try XCTUnwrap(windowInfo(window(2, shown: false)))
        info.showState = RemoteWindowInfo.showMinimized
        router.handle(.windowUpserted(info))
        router.handle(.windowDeleted(1))
        waitPastEndGrace()
        XCTAssertFalse(paint.ended)

        info.showState = UInt32(KAFES_SHOW_HIDDEN)
        router.handle(.windowUpserted(info))
        wait(until: paint.ended)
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

        // Both initial frames were already sent. Only window 2 gets another
        // dirty rectangle before the proxy fails.
        router.handle(pixels(1))
        let full = KafesRect(x: 0, y: 0, width: 2, height: 1)
        let right = KafesRect(x: 1, y: 0, width: 1, height: 1)
        router.handle(.windowPixels(id: 2, contentWidth: 2, contentHeight: 1, region: full,
                                    bgra: Data([4, 5, 6, 255, 7, 8, 9, 255])))
        router.handle(.windowPixels(id: 2, contentWidth: 2, contentHeight: 1, region: right,
                                    bgra: Data([10, 11, 12, 255])))
        router.dockAppFailed(bundleID: paint.bundleID)
        XCTAssertEqual(Set(local.remoteWindows.map(\.info.id)), [1, 2])
        let first = try XCTUnwrap(local.remoteWindows.first { $0.info.id == 1 }?.remoteView.surface)
        let second = try XCTUnwrap(local.remoteWindows.first { $0.info.id == 2 }?.remoteView.surface)
        XCTAssertEqual(first.pixel(x: 0, y: 0), 0x030201)
        XCTAssertEqual(second.pixel(x: 0, y: 0), 0x060504)
        XCTAssertEqual(second.pixel(x: 1, y: 0), 0x0C0B0A)
        XCTAssertTrue(paint.ended)
        XCTAssertTrue(control.calls.contains(.releaseAll))

        router.handle(.windowPixels(id: 2, contentWidth: 2, contentHeight: 1, region: right,
                                    bgra: Data([7, 8, 9, 255])))
        XCTAssertEqual(second.pixel(x: 1, y: 0), 0x090807)
        XCTAssertEqual(links.count, 1)
    }

    func testRecoveryPreservesTheActiveDialogWithoutActivatingItsOwner() throws {
        router.handle(window(1))
        router.handle(.applicationID(window: 1, id: "paint"))
        router.handle(window(2, owner: 1))
        router.handle(pixels(1))
        router.handle(pixels(2))
        router.handle(.zOrder([2, 1]))
        router.handle(.activeWindow(2))
        router.dockAppFailed(bundleID: "app.paint")

        let dialog = try XCTUnwrap(local.remoteWindows.first { $0.info.id == 2 })
        XCTAssertTrue(dialog.isVisible)
        if NSApp.isActive { XCTAssertTrue(dialog.isKeyWindow) }
        // Background test processes don't get key-window notifications from AppKit.
        // A notification for the active dialog should produce no activation echo.
        local.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: dialog))
        XCTAssertFalse(control.activated)
        let owner = try XCTUnwrap(local.remoteWindows.first { $0.info.id == 1 })
        local.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: owner))
        XCTAssertTrue(control.calls.contains(.activateWindow(id: 1, active: true)))
    }

    func testAMinimizedWindowKeepsItsPlaceWhenTheDisplaysChange() throws {
        var info = try XCTUnwrap(windowInfo(window(1)))
        router.handle(.windowUpserted(info))
        info.showState = RemoteWindowInfo.showMinimized
        info.visible = nil
        info.frame = KafesRect(x: -32000, y: -32000, width: 160, height: 28)
        router.handle(.windowUpserted(info))
        // A display appears to the left of, and higher than, the one there was.
        router.follow(DesktopGeometry(screenFrame: CGRect(x: -1000, y: 0, width: 1800, height: 900), scale: 1))
        router.handle(.applicationID(window: 1, id: "paint"))
        let received = try XCTUnwrap(links.first).received.compactMap { update -> RemoteWindowInfo? in
            if case let .windowUpserted(info) = update.update { return info } else { return nil }
        }
        XCTAssertEqual(received.map(\.frame), [KafesRect(x: 1010, y: 310, width: 200, height: 100), info.frame])
    }

    func testRecoveryKeepsAMinimizedWindowInTheDockUntilReopened() throws {
        // The test runner needs the same Dock presence as Kafes to minimize a window.
        let policy = NSApp.activationPolicy()
        XCTAssertTrue(NSApp.setActivationPolicy(.regular))
        defer { NSApp.setActivationPolicy(policy) }
        guard case var .windowUpserted(info) = window(1) else { return XCTFail() }
        info.visible = KafesRect(x: 16, y: 12, width: 188, height: 96)
        let expected = geometry.screenRect(for: try XCTUnwrap(info.visible))
        router.handle(.windowUpserted(info))
        router.handle(.applicationID(window: 1, id: "paint"))
        router.handle(pixels(1))
        info.showState = RemoteWindowInfo.showMinimized
        info.visible = nil
        info.frame = KafesRect(x: -32000, y: -32000, width: 160, height: 28)
        router.handle(.windowUpserted(info))
        let minimized = expectation(forNotification: NSWindow.didMiniaturizeNotification, object: nil) {
            ($0.object as? RemoteWindow)?.info.id == 1
        }
        router.dockAppFailed(bundleID: "app.paint")

        let recovered = try XCTUnwrap(local.remoteWindows.first)
        wait(for: [minimized], timeout: 5)
        XCTAssertTrue(recovered.isMiniaturized)
        XCTAssertEqual(recovered.frame, expected)
        XCTAssertNil(recovered.info.visible)
        XCTAssertEqual(recovered.remoteView.surface?.pixel(x: 0, y: 0), 0x030201)
        XCTAssertTrue(control.restored.isEmpty && !control.activated)
        let reopened = expectation(forNotification: NSWindow.didDeminiaturizeNotification, object: recovered)
        recovered.deminiaturize(nil)
        wait(for: [reopened], timeout: 5)
        XCTAssertEqual(control.restored, [1])
    }

    func testLargeParkedWindowsWaitForTheProxyAndReplayOnlyCurrentPixels() throws {
        let bundle = DockAppBundle(url: URL(fileURLWithPath: "/"), bundleID: "test", name: "test")
        let host = DockAppHost(bundle: bundle, geometry: geometry, control: control)
        router = DockRouter(local: local, requestApplicationID: { _ in }, makeApp: { _, _ in host })
        host.onFailure = { [weak router] in router?.dockAppFailed(bundleID: "test") }
        // Together these surfaces exceed the proxy's 96 MiB startup queue.
        let one = KafesRect(x: 0, y: 0, width: 1, height: 1)
        for id: UInt32 in [1, 2, 3] {
            router.handle(window(id, shown: false))
            router.handle(.applicationID(window: id, id: "paint"))
            router.handle(.windowPixels(id: id, contentWidth: id == 3 ? 1 : 5120, contentHeight: id == 3 ? 2 : 2880,
                                        region: one, bgra: Data([1, 2, 3, 255])))
        }
        router.handle(window(4))
        router.handle(pixels(4))
        router.handle(.applicationID(window: 4, id: "paint"))
        XCTAssertTrue(local.remoteWindows.isEmpty)
        XCTAssertEqual(router.appBundleIDs, ["test"])

        // Delete, resize and scroll before the process connects.
        router.handle(.windowDeleted(1))
        router.handle(pixels(2))
        router.handle(.windowPixels(id: 3, contentWidth: 1, contentHeight: 2,
                                    region: KafesRect(x: 0, y: 1, width: 1, height: 1), bgra: Data([8, 2, 3, 255])))
        let scroll = WindowScroll(contentWidth: 1, contentHeight: 2, region: one)
        router.handle(.windowScroll(id: 3, move: scroll, rows: Data([1, 0])))
        router.handle(.activeWindow(4))
        host.send(.activate)

        let (kafes, app) = try dockChannels()
        defer { host.end(); app.close() }
        let received = expectation(description: "all current bitmaps")
        received.expectedFulfillmentCount = 3
        var bitmaps: [UInt32: Data] = [:]
        var activated = false
        app.onMessage = { command in
            if case .windowScroll = command.update { XCTFail("Scroll already applied to the bitmap") }
            if command == .activate {
                XCTAssertNotNil(bitmaps[4])
                XCTAssertNil(bitmaps[3])
                activated = true
            }
            if case let .windowPixels(id, _, _, _, payload) = command.update {
                bitmaps[id] = payload
                received.fulfill()
            }
        }
        app.start()
        kafes.start()
        host.attach(kafes)
        wait(for: [received], timeout: 3)
        XCTAssertTrue(activated)
        XCTAssertEqual(bitmaps, [2: Data([1, 2, 3, 255]), 3: Data([8, 2, 3, 255, 8, 2, 3, 255]), 4: Data([1, 2, 3, 255])])
    }

    func testStalledProxyFallsBackWithAllPixels() throws {
        let bundle = DockAppBundle(url: URL(fileURLWithPath: "/"), bundleID: "test", name: "test")
        let host = DockAppHost(bundle: bundle, geometry: geometry, control: control)
        router = DockRouter(local: local, requestApplicationID: { _ in }, makeApp: { _, _ in host })
        host.onFailure = { [weak router] in router?.dockAppFailed(bundleID: "test") }
        router.handle(window(1))
        router.handle(.applicationID(window: 1, id: "paint"))
        router.handle(pixels(1))
        // No socket attaches. Saturating the actual startup queue must
        // recover the window even if the server sends no further frames.
        for _ in 0..<4096 { router.handle(.zOrder([1])) }
        let restored = try XCTUnwrap(local.remoteWindows.first)
        XCTAssertEqual(restored.remoteView.surface?.pixel(x: 0, y: 0), 0x030201)
        XCTAssertTrue(router.appBundleIDs.isEmpty)
    }

    func testFailureDuringFocusReplayDoesNotYieldToTheFailedDockApp() throws {
        front = "dev.kafes.Kafes"
        router.handle(window(1))
        router.handle(.applicationID(window: 1, id: "paint"))
        let link = try XCTUnwrap(links.first)
        router.handle(window(2))
        router.handle(pixels(2))
        router.handle(.activeWindow(2))

        // A full startup queue can fail synchronously inside send.
        link.onSend = { [weak router, bundleID = link.bundleID] command in
            if case .activeWindow(2) = command.update { router?.dockAppFailed(bundleID: bundleID) }
        }
        router.handle(.applicationID(window: 2, id: "paint"))
        XCTAssertTrue(link.ended)
        XCTAssertTrue(yielded.isEmpty)
        XCTAssertFalse(link.received.contains(.activate))
        XCTAssertEqual(Set(local.remoteWindows.map(\.info.id)), [1, 2])
    }

    func testFailureOnFirstMetadataSendRecoversWholeGroupAndStopsReplay() throws {
        let link = FakeLink(bundleID: "test", name: "Test")
        router = DockRouter(local: local, requestApplicationID: { _ in }, makeApp: { _, _ in link })
        link.onSend = { [weak router] _ in router?.dockAppFailed(bundleID: "test") }
        router.handle(window(1, shown: false))
        router.handle(pixels(1))
        router.handle(.applicationID(window: 1, id: "test"))
        router.handle(window(2))
        router.handle(window(3, owner: 2))
        router.handle(pixels(2))
        router.handle(pixels(3))
        router.handle(.cursor(.hidden))
        router.handle(.activeWindow(3))
        router.handle(.applicationID(window: 2, id: "TEST"))
        XCTAssertEqual(link.received, [.display(window(2))])
        XCTAssertEqual(Set(local.remoteWindows.map(\.info.id)), [1, 2, 3])
        for window in local.remoteWindows {
            XCTAssertEqual(window.remoteView.surface?.pixel(x: 0, y: 0), 0x030201)
        }
    }

    func testRecoveryBudgetTransfersPendingSurfaceAndOwnedDialogToLocal() throws {
        router.recoveryLimit = 0
        router.handle(window(1))
        router.handle(window(2, owner: 1))
        router.handle(pixels(1))
        router.handle(pixels(2))
        router.handle(.applicationID(window: 1, id: "paint"))
        XCTAssertTrue(try XCTUnwrap(links.first).ended)
        XCTAssertEqual(Set(local.remoteWindows.map(\.info.id)), [1, 2])
        for window in local.remoteWindows {
            XCTAssertEqual(window.remoteView.surface?.pixel(x: 0, y: 0), 0x030201)
        }
    }

    func testRecoveryBudgetSuppressesOwnerActivationUntilPendingDialogsAreReady() throws {
        router.recoveryLimit = 0
        router.handle(window(1))
        router.handle(window(2, owner: 1))
        router.handle(window(3, owner: 2))
        for id: UInt32 in [1, 2, 3] { router.handle(pixels(id)) }
        router.handle(.zOrder([3, 2, 1]))
        router.handle(.activeWindow(3))

        // Simulate AppKit making the owner key during the dialog's initial layout,
        // even when the test process is in the background.
        let layout = expectation(forNotification: NSWindow.didResizeNotification, object: nil) { [local] notification in
            MainActor.assumeIsolated {
                guard let dialog = notification.object as? RemoteWindow, dialog.info.id == 3,
                      let local, let owner = local.remoteWindows.first(where: { $0.info.id == 1 }) else { return false }
                local.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: owner))
                return true
            }
        }
        router.handle(.applicationID(window: 1, id: "paint"))
        wait(for: [layout], timeout: 0)

        let dialog = try XCTUnwrap(local.remoteWindows.first { $0.info.id == 3 })
        XCTAssertTrue(dialog.isVisible)
        if NSApp.isActive { XCTAssertTrue(dialog.isKeyWindow) }
        local.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: dialog))
        XCTAssertFalse(control.activated, "\(control.calls)")
    }

    func testRecoveryBudgetKeepsTheLastPlacementOfAPendingMinimizedDialog() throws {
        let policy = NSApp.activationPolicy()
        XCTAssertTrue(NSApp.setActivationPolicy(.regular))
        defer { NSApp.setActivationPolicy(policy) }
        router.recoveryLimit = 0
        front = "dev.kafes.Kafes"
        router.handle(window(1))
        router.handle(.activeWindow(1))
        var dialog = try XCTUnwrap(windowInfo(window(2, owner: 1)))
        dialog.visible = KafesRect(x: 16, y: 12, width: 188, height: 96)
        let expected = geometry.screenRect(for: try XCTUnwrap(dialog.visible))
        router.handle(.windowUpserted(dialog))
        router.handle(pixels(2))
        dialog.showState = RemoteWindowInfo.showMinimized
        dialog.visible = nil
        dialog.frame = KafesRect(x: -32000, y: -32000, width: 160, height: 28)
        router.handle(.windowUpserted(dialog))

        // Only the dialog has pixels, so it triggers recovery during attachment.
        let minimized = expectation(forNotification: NSWindow.didMiniaturizeNotification, object: nil) {
            ($0.object as? RemoteWindow)?.info.id == 2
        }
        router.handle(.applicationID(window: 1, id: "paint"))
        XCTAssertTrue(yielded.isEmpty, "the dialog failed before the group was ready for activation")
        wait(for: [minimized], timeout: 5)
        let restored = try XCTUnwrap(local.remoteWindows.first { $0.info.id == 2 })
        XCTAssertTrue(restored.isMiniaturized)
        XCTAssertEqual(restored.frame, expected)
        XCTAssertEqual(restored.remoteView.surface?.pixel(x: 0, y: 0), 0x030201)
    }

    func testRecoveryBudgetRestoresAllParkedMinimizedWindowsTogether() throws {
        let policy = NSApp.activationPolicy()
        XCTAssertTrue(NSApp.setActivationPolicy(.regular))
        defer { NSApp.setActivationPolicy(policy) }
        router.recoveryLimit = try 2 * XCTUnwrap(WindowSurface(width: 1, height: 1)).allocationSize
        front = "dev.kafes.Kafes"
        for id: UInt32 in [2, 3] {
            var info = try XCTUnwrap(windowInfo(window(id, shown: false)))
            info.showState = RemoteWindowInfo.showMinimized
            router.handle(.windowUpserted(info))
            router.handle(.applicationID(window: id, id: "PAINT"))
            router.handle(pixels(id))
        }
        XCTAssertTrue(links.isEmpty)

        // Both parked windows fit. Their newly visible sibling exceeds the shared budget.
        let minimized = expectation(forNotification: NSWindow.didMiniaturizeNotification, object: nil) {
            ($0.object as? RemoteWindow)?.isMiniaturized == true
        }
        minimized.expectedFulfillmentCount = 2
        router.handle(window(1))
        router.handle(pixels(1))
        router.handle(.activeWindow(1))
        router.handle(.applicationID(window: 1, id: "paint"))
        XCTAssertTrue(yielded.isEmpty, "the parked windows failed before the group was ready for activation")
        wait(for: [minimized], timeout: 5)
        XCTAssertEqual(Set(local.remoteWindows.filter(\.isMiniaturized).map(\.info.id)), [2, 3])
        XCTAssertTrue(try XCTUnwrap(links.first).ended)
    }

    func testFirstBigIconBecomesTheDockIcon() throws {
        router.handle(window(1, title: "A - Paint"))
        router.handle(.applicationID(window: 1, id: "paint"))
        let paint = try XCTUnwrap(links.first)
        let icon = { (big: Bool, size: Int) in
            WindowEvent.windowIcon(id: 1, big: big, width: size, height: size, rgba: Data(count: size * size * 4))
        }
        router.handle(icon(false, 16))
        router.handle(icon(false, 16))
        router.handle(icon(true, 32))
        router.handle(icon(true, 48))
        let icons = paint.received.compactMap { command -> Int? in
            if case let .windowIcon(_, _, width, _, _) = command.update { return width } else { return nil }
        }
        XCTAssertEqual(icons, [16, 32])
    }
}

final class DockChannelTests: XCTestCase {
    @MainActor func testHubRejectsEachUnregisteredDockApp() throws {
        let path = "/tmp/kafes-\(UUID().uuidString).sock"
        let hub = try XCTUnwrap(DockHub(path: path))
        defer { hub.removeSocketFile() }
        let rejected = expectation(description: "both apps disconnected")
        rejected.expectedFulfillmentCount = 2
        let apps = try ["one", "two"].map { key in
            let app = try XCTUnwrap(DockChannel<DockCommand>.connect(path: path))
            app.onClose = { rejected.fulfill() }
            app.start()
            app.send(.hello(key: key))
            return app
        }
        defer { apps.forEach { $0.close() } }
        wait(for: [rejected], timeout: 5)
        XCTAssertNil(DockChannel<DockCommand>.connect(path: String(repeating: "a", count: 104)))
    }

    func testLargePaintWaitsForLastReferenceBeforeReusingSharedStorage() throws {
        let (host, app) = try dockChannels()
        defer { host.close(); app.close() }
        let region = KafesRect(x: 0, y: 0, width: 512, height: 512)
        let count = 512 * 512 * 4
        func paint(_ byte: UInt8) -> DockCommand {
            .display(.windowPixels(id: 1, contentWidth: 512, contentHeight: 512, region: region,
                                   bgra: Data(repeating: byte, count: count)))
        }
        let pair = expectation(description: "second paint delivered while first is held")
        let reused = expectation(description: "third paint reuses released storage")
        let closed = expectation(description: "writer closed with outstanding data")
        var held: Data?
        var address: UInt?
        app.onClose = { closed.fulfill() }
        app.onMessage = { command in
            guard case let .windowPixels(1, 512, 512, rect, payload) = command.update else {
                return XCTFail("Expected a paint")
            }
            XCTAssertEqual(rect, region)
            let base = payload.withUnsafeBytes { UInt(bitPattern: $0.baseAddress) }
            switch payload.first {
            case 1:
                address = base
                held = payload
            case 2:
                XCTAssertNotEqual(base, address)
                XCTAssertEqual(payload, Data(repeating: 2, count: count))
                pair.fulfill()
            case 3:
                XCTAssertEqual(base, address)
                held = payload
                reused.fulfill()
            default: XCTFail("Unexpected paint")
            }
        }
        // The request follows the release on the same ordered stream.
        host.onMessage = { [weak host] request in
            XCTAssertEqual(request, .input(.releaseAll))
            host?.send(paint(3))
        }
        host.start()
        app.start()
        host.send(paint(1))
        host.send(paint(2))
        wait(for: [pair], timeout: 5)
        XCTAssertEqual(held, Data(repeating: 1, count: count))
        held = nil
        app.send(.releaseAll)
        wait(for: [reused], timeout: 5)
        host.close()
        wait(for: [closed], timeout: 5)
        XCTAssertEqual(held, Data(repeating: 3, count: count))
        held?[0] = 4
        XCTAssertEqual(held?.first, 4)
    }

    func testScrollWithMissingRowsClosesChannelBeforeDelivery() throws {
        let (host, app) = try dockChannels()
        let closed = expectation(description: "malformed scroll rejected")
        app.onMessage = { _ in XCTFail("invalid scroll reached the renderer") }
        app.onClose = { closed.fulfill() }
        app.start()
        host.start()
        let move = WindowScroll(contentWidth: 1, contentHeight: 2, region: KafesRect(x: 0, y: 0, width: 1, height: 2))
        host.send(.display(.windowScroll(id: 1, move: move, rows: Data([1, 0]))))
        wait(for: [closed], timeout: 5)
        host.close()
        app.close()
    }

    func testLengthsADockAppCannotSendCloseTheChannel() throws {
        // The lengths of the message and its payload. The high bit announces shared pixels.
        for (message, payload): (UInt32, UInt32) in [(0, 1), ((1 << 20) + 1, 0), (2, 4), (2, 1 << 31 | 4)] {
            var fds: [Int32] = [0, 0]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            let kafes = DockChannel<DockRequest>(fd: fds[0])
            let app = fds[1]
            defer {
                kafes.close()
                Darwin.close(app)
            }
            let closed = expectation(description: "lengths \(message) and \(payload) rejected")
            kafes.onMessage = { _ in XCTFail("A bad frame was delivered") }
            kafes.onClose = { closed.fulfill() }
            kafes.start()
            let lengths = [message.littleEndian, payload.littleEndian]
            XCTAssertEqual(lengths.withUnsafeBytes { write(app, $0.baseAddress, $0.count) }, 8)
            wait(for: [closed], timeout: 5)
        }
    }

    func testMessagesAndPayloadsCrossTheSocket() throws {
        let (kafes, app) = try dockChannels()

        var commands: [DockCommand] = []
        var requests: [DockRequest] = []
        let closed = expectation(description: "the app saw Kafes go away")
        app.onMessage = { commands.append($0) }
        app.onClose = { closed.fulfill() }
        kafes.onMessage = { requests.append($0) }
        app.start()
        kafes.start()

        // Larger than a tuned socket buffer so the next header still tests
        // framing across multiple reads.
        var big = Data(repeating: 0x55, count: (3 << 20) + 3)
        big[0] = 0x12
        big[big.count - 1] = 0x34
        let region = KafesRect(x: 1, y: 2, width: 3, height: 4)
        let updates: [WindowEvent] = [
            .windowPixels(id: 9, contentWidth: 640, contentHeight: 480, region: region, bgra: big),
            .cursor(.bitmap(width: 1, height: 1, hotspotX: 0, hotspotY: 0, rgba: Data([1, 2, 3, 255]))),
            .windowIcon(id: 9, big: true, width: 1, height: 1, rgba: Data([4, 5, 6, 255])),
            .moveSize(id: 9, .resize(horizontal: .start, vertical: .end, width: 1...500, height: 2...100)),
            .moveSize(id: 9, nil),
            .activeWindow(nil),
        ]
        for update in updates { kafes.send(.display(update)) }
        app.send(.text("é漢"))
        app.send(.move(id: 9, frame: region))

        let deadline = Date().addingTimeInterval(5)
        while (commands.count < updates.count || requests.count < 2), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(commands, updates.map(DockCommand.display))
        XCTAssertEqual(requests, [.input(.text("é漢")), .input(.move(id: 9, frame: region))])

        kafes.close()
        wait(for: [closed], timeout: 5)
    }
}

final class DockAppBundleTests: XCTestCase {
    func testDockIconFitsMacMarginsWithoutStretchingArtwork() throws {
        let icon = try XCTUnwrap(DockAppBundle.icon(width: 32, height: 16, rgba: Data(repeating: 255, count: 32 * 16 * 4)))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 100, pixelsHigh: 100, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        icon.draw(in: CGRect(x: 0, y: 0, width: 100, height: 100))

        // A 2:1 image occupies the centered 80 x 40 area of a 100 x 100 tile.
        for x in [5, 95] { XCTAssertEqual(bitmap.colorAt(x: x, y: 50)?.alphaComponent, 0) }
        for y in [25, 75] { XCTAssertEqual(bitmap.colorAt(x: 50, y: y)?.alphaComponent, 0) }
        for x in [12, 88] {
            for y in [32, 68] { XCTAssertEqual(bitmap.colorAt(x: x, y: y)?.alphaComponent, 1) }
        }
    }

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
        // The executable is a copy: a second path to Kafes' own file would let macOS mistake
        // the running Kafes for this bundle.
        let executable = first.url.appendingPathComponent("Contents/MacOS/Kafes").path
        let inode = { (path: String) in (try? FileManager.default.attributesOfItem(atPath: path))?[.systemFileNumber] as? Int }
        let copied = try XCTUnwrap(inode(executable))
        XCTAssertNotEqual(copied, inode(kafes))
        XCTAssertEqual(FileManager.default.contents(atPath: executable), Data("#!/bin/sh\n".utf8))

        // An unchanged Kafes keeps the copy; a hard link from an older Kafes is replaced.
        _ = try prepare("PC", "App!One", "Paint/Tools")
        XCTAssertEqual(inode(executable), copied)
        try FileManager.default.removeItem(atPath: executable)
        try FileManager.default.linkItem(atPath: kafes, toPath: executable)
        _ = try prepare("PC", "App!One", "Paint/Tools")
        XCTAssertNotEqual(inode(executable), inode(kafes))

        // A rebuilt Kafes replaces the copy.
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: URL(fileURLWithPath: kafes))
        _ = try prepare("PC", "App!One", "Paint/Tools")
        XCTAssertEqual(FileManager.default.contents(atPath: executable), Data("#!/bin/sh\nexit 0\n".utf8))
        XCTAssertNotEqual(inode(executable), inode(kafes))

        // A copy that fails leaves the executable that was there, and nothing beside it.
        let moved = kafes + ".moved"
        try FileManager.default.moveItem(atPath: kafes, toPath: moved)
        try FileManager.default.createDirectory(atPath: kafes, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: kafes)
        XCTAssertThrowsError(try prepare("PC", "App!One", "Paint/Tools"))
        XCTAssertEqual(FileManager.default.contents(atPath: executable), Data("#!/bin/sh\nexit 0\n".utf8))
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: (executable as NSString).deletingLastPathComponent),
            ["Kafes"]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: kafes)
        try FileManager.default.removeItem(atPath: kafes)
        try FileManager.default.moveItem(atPath: moved, toPath: kafes)

        // Same app, different case and a new title: the same bundle and name.
        let again = try prepare("pc", "app!one", "Renamed")
        XCTAssertEqual(again.url.resolvingSymlinksInPath(), first.url.resolvingSymlinksInPath())
        XCTAssertEqual(again.name, "Paint-Tools")

        let other = try prepare("PC", "App!Two", "Paint")
        XCTAssertNotEqual(other.bundleID, first.bundleID)
    }

    func testLauncherResolvesItsKafesOriginWithoutOpeningAnotherAppWithTheSameID() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func app(_ name: String, id: String, executable: String) throws -> URL {
            let url = root.appendingPathComponent(name + ".app", isDirectory: true)
            let contents = url.appendingPathComponent("Contents", isDirectory: true)
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let info = ["CFBundleIdentifier": id, "CFBundleExecutable": executable,
                        "CFBundleName": name, "CFBundlePackageType": "APPL"]
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
            return url
        }
        let shared = "com.microsoft.rdc.macos"
        let own = try app("OwnKafes", id: DockAppBundle.mainBundleID, executable: "Kafes")
        let origin = try app("Origin", id: shared, executable: "Kafes")
        let foreign = try app("Windows App", id: shared, executable: "Windows App")
        let launcher = try DockAppBundle.prepare(host: "pc", appID: "notepad", name: "Notepad",
                                                 launcher: true, root: root, executable: nil, origin: origin)
        let plist = try XCTUnwrap(NSDictionary(contentsOf: launcher.url.appendingPathComponent("Contents/Info.plist")))
        XCTAssertEqual(plist[DockAppBundle.originPathKey] as? String, origin.path)
        XCTAssertEqual(plist[DockAppBundle.originBundleKey] as? String, shared)
        let info = [DockAppBundle.originPathKey: origin.path, DockAppBundle.originBundleKey: shared]
        let chosen = try XCTUnwrap(DockAppBundle.mainApplication(info: info, running: [(shared, foreign)]) { _ in foreign })
        XCTAssertEqual(chosen.url, origin)
        XCTAssertFalse(chosen.running)
        let active = try XCTUnwrap(DockAppBundle.mainApplication(info: info, running: [(shared, origin)]) { _ in foreign })
        XCTAssertTrue(active.running)
        XCTAssertNil(DockAppBundle.mainApplication(info: [DockAppBundle.originBundleKey: shared],
                                                   running: [(shared, foreign)]) { _ in foreign })
        let moved = try XCTUnwrap(DockAppBundle.mainApplication(info: [
            DockAppBundle.originPathKey: root.appendingPathComponent("missing.app").path,
            DockAppBundle.originBundleKey: shared,
        ], running: [(shared, foreign), (shared, origin)]) { _ in foreign })
        XCTAssertEqual(moved.url, origin)
        XCTAssertTrue(moved.running)
        let fallback = try XCTUnwrap(DockAppBundle.mainApplication(info: [:], running: [(shared, foreign)]) {
            $0 == DockAppBundle.mainBundleID ? own : foreign
        })
        XCTAssertEqual(fallback.url, own)
        XCTAssertFalse(fallback.running)
    }
}

final class DeliveryTests: XCTestCase {
    func testCancellationReleasesBlockedProducerBeforeJoining() {
        let budget = DeliveryBudget(limit: 16384)
        XCTAssertTrue(budget.reserve(32768))
        let completed = expectation(description: "producer cancelled")
        DispatchQueue.global().async {
            XCTAssertFalse(budget.reserve(1))
            completed.fulfill()
        }
        budget.cancel()
        wait(for: [completed], timeout: 1)
    }

    @MainActor func testDockStartupAllowsOneLargeUpdateAlongsideSetupMessages() {
        let bundle = DockAppBundle(url: URL(fileURLWithPath: "/"), bundleID: "test", name: "test")
        let control = RecordingControl()
        let host = DockAppHost(bundle: bundle, geometry: DesktopGeometry(screenFrame: .zero, scale: 1), control: control)
        var failed = false
        host.onFailure = { failed = true }
        host.send(.display(.zOrder([1])))
        // Exercise the 8K paint budget without allocating the equivalent bitmap.
        let region = KafesRect(x: 0, y: 1, width: 7680, height: 4319)
        let move = WindowScroll(contentWidth: 7680, contentHeight: 4320, region: region)
        let rows = Array(UInt16(0)..<4319).withUnsafeBytes { Data($0) }
        host.send(.display(.windowScroll(id: 1, move: move, rows: rows)))
        XCTAssertFalse(failed)
        host.send(.display(.windowScroll(id: 1, move: move, rows: rows)))
        XCTAssertTrue(failed)
    }

    @MainActor func testQueuedYieldCancelsDeferredActivation() throws {
        let bundle = DockAppBundle(url: URL(fileURLWithPath: "/"), bundleID: "test", name: "test")
        let geometry = DesktopGeometry(screenFrame: .zero, scale: 1)
        let host = DockAppHost(bundle: bundle, geometry: geometry, control: RecordingControl())
        let (kafes, app) = try dockChannels()
        defer { host.end(); app.close() }
        let flushed = expectation(description: "second write batch received")
        let handoff = DockCommand.yieldActivation(bundleID: "other")
        var focus: [DockCommand] = []
        app.onMessage = { command in
            if command == .activate || command == handoff { focus.append(command) }
            if command.update == .cursor(.standard) { flushed.fulfill() }
        }
        app.start()
        kafes.start()
        host.send(.activate)
        host.send(handoff)
        host.attach(kafes)
        // This marker follows any activation deferred to the end of the first batch.
        host.send(.display(.cursor(.standard)))
        wait(for: [flushed], timeout: 2)
        XCTAssertEqual(focus, [handoff])
    }

    @MainActor func testSlowDockLaunchMergesOnlySupersededPaints() throws {
        let bundle = DockAppBundle(url: URL(fileURLWithPath: "/"), bundleID: "test", name: "test")
        let geometry = DesktopGeometry(screenFrame: .zero, scale: 1)
        let control = RecordingControl()
        let host = DockAppHost(bundle: bundle, geometry: geometry, control: control)
        let (kafes, app) = try dockChannels()
        defer {
            host.end()
            app.close()
        }
        let flushed = expectation(description: "backlog received")
        var paints: [UInt8] = []
        app.onMessage = { command in
            if let byte = command.update?.payload.first { paints.append(byte) }
            if command.update == .cursor(.standard) { flushed.fulfill() }
        }
        app.start()
        kafes.start()
        for i in 0..<100 {
            let x: Int32 = i < 50 ? 0 : 1
            let region = KafesRect(x: x, y: 0, width: 1, height: 1)
            host.send(.display(.windowPixels(id: 1, contentWidth: 2, contentHeight: 1, region: region,
                                              bgra: Data(repeating: UInt8(i), count: 4))))
        }
        // A second copy of the same rows reads the result of the first one.
        let move = WindowScroll(contentWidth: 2, contentHeight: 3, region: KafesRect(x: 0, y: 0, width: 2, height: 2))
        for _ in 0..<2 {
            host.send(.display(.windowScroll(id: 1, move: move, rows: Data([1, 0, 2, 0]))))
        }
        host.send(.display(.cursor(.standard)))
        host.attach(kafes)
        wait(for: [flushed], timeout: 2)
        XCTAssertEqual(paints, [49, 99, 1, 1])
    }

    func testKeyboardLayoutMappingAndUnknownSource() {
        XCTAssertEqual(KeyboardLayout.windowsID(for: "com.apple.keylayout.ABC"), 0x0409)
        XCTAssertEqual(KeyboardLayout.windowsID(for: "com.apple.keylayout.German"), 0x0407)
        XCTAssertEqual(KeyboardLayout.windowsID(for: "com.apple.keylayout.German-DIN-2137"), 0x0407)
        XCTAssertEqual(KeyboardLayout.windowsID(for: "com.apple.keylayout.Turkish-Standard"), 0x1041F)
        XCTAssertEqual(KeyboardLayout.windowsID(for: "com.apple.keylayout.Turkish"), 0x1041F)
        XCTAssertEqual(KeyboardLayout.windowsID(for: "com.apple.keylayout.Turkish-QWERTY-PC"), 0x041F)
        XCTAssertEqual(KeyboardLayout.windowsID(for: "com.apple.keylayout.Turkish-QWERTY"), 0x041F)
        XCTAssertEqual(KeyboardLayout.windowsID(for: "custom.keylayout.ABC"), 0)
    }
}
