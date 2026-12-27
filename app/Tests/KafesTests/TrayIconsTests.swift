import AppKit
import CKafes
import XCTest

@testable import Kafes

@MainActor
final class TrayIconsTests: XCTestCase {
    private final class FakeNotifications: Notifications {
        var shown: [TrayBalloon] = []
        var tokens: [Int] = []
        var removed: [TrayIcon.ID] = []
        var expired: [TrayIcon.ID] = []
        /// The user has yet to allow notifications.
        var waiting: (@MainActor @Sendable () -> Void)?
        var waits = false
        override func show(_ balloon: TrayBalloon, token: Int, shown: @escaping @MainActor @Sendable () -> Void) {
            self.shown.append(balloon)
            tokens.append(token)
            if waits { waiting = shown } else { shown() }
        }
        override func remove(_ id: TrayIcon.ID) { removed.append(id) }
        override func expire(_ id: TrayIcon.ID) { expired.append(id) }
        /// The user answers the last one, or an earlier one.
        func answer(_ id: TrayIcon.ID, _ message: Int, earlier: Int = 0) {
            onAnswer?(id, tokens[tokens.count - 1 - earlier], message)
        }
    }

    private let id = TrayIcon.ID(window: 9, icon: 1)
    private let notifications = FakeNotifications()
    private var inputs: [RemoteInput] = []
    private var messages: [Int] = []
    private lazy var notified = id
    private var tray: TrayIcons!

    override func setUp() async throws {
        _ = NSApplication.shared
        let geometry = DesktopGeometry(screenFrame: CGRect(x: 0, y: 0, width: 800, height: 500), scale: 2)
        tray = TrayIcons(
            notifications: notifications, desktopPoint: geometry.desktopPoint,
            send: { [unowned self] in inputs.append($0) },
            notify: { [unowned self] in XCTAssertEqual($0, notified); messages.append($1) }
        )
    }

    override func tearDown() async throws {
        tray.close()
        tray = nil
    }

    private func icon(version: UInt32 = 4, tooltip: String = "Sync\nUp to date") -> TrayIcon {
        TrayIcon(id: id, version: version, tooltip: tooltip, width: 32, height: 16, rgba: Data(count: 32 * 16 * 4))
    }

    func testAnIconComesChangesAndGoes() throws {
        tray.handle(.icon(TrayIcon(id: id)))
        let item = try XCTUnwrap(tray.items[id])
        XCTAssertNotNil(item.button?.image, "Windows can send the icon later")
        tray.handle(.icon(icon()))
        XCTAssertTrue(tray.items[id] === item)
        XCTAssertEqual(item.button?.toolTip, "Sync\nUp to date")
        XCTAssertEqual(item.button?.image?.size, CGSize(width: 18, height: 9))
        // The same bytes in another shape.
        var tall = icon()
        (tall.width, tall.height) = (16, 32)
        tray.handle(.icon(tall))
        XCTAssertEqual(item.button?.image?.size, CGSize(width: 9, height: 18))
        tray.handle(.removed(id))
        tray.handle(.removed(id))
        XCTAssertTrue(tray.items.isEmpty)
        tray.click(id, at: .zero, right: false)
        XCTAssertTrue(messages.isEmpty)
    }

    func testClicksMoveThePointerAndMatchTheAppsVersion() {
        let point = CGPoint(x: 100, y: 476)
        for (version, right, double, expected) in [
            (4, false, false, [KAFES_NOTIFY_LEFT_DOWN, KAFES_NOTIFY_LEFT_UP, KAFES_NOTIFY_SELECT]),
            (4, false, true, [KAFES_NOTIFY_LEFT_DOUBLE_CLICK, KAFES_NOTIFY_LEFT_UP]),
            (4, true, false, [KAFES_NOTIFY_RIGHT_DOWN, KAFES_NOTIFY_RIGHT_UP, KAFES_NOTIFY_CONTEXT_MENU]),
            (3, true, false, [KAFES_NOTIFY_RIGHT_DOWN, KAFES_NOTIFY_RIGHT_UP]),
            (3, false, false, [KAFES_NOTIFY_LEFT_DOWN, KAFES_NOTIFY_LEFT_UP, KAFES_NOTIFY_SELECT]),
            (0, true, false, [KAFES_NOTIFY_RIGHT_DOWN, KAFES_NOTIFY_RIGHT_UP]),
            (0, false, false, [KAFES_NOTIFY_LEFT_DOWN, KAFES_NOTIFY_LEFT_UP]),
        ] {
            tray.handle(.icon(icon(version: UInt32(version))))
            inputs = []
            messages = []
            tray.click(id, at: point, right: right, double: double)
            XCTAssertEqual(inputs, [.mouseMove(x: 200, y: 48)])
            XCTAssertEqual(messages, expected)
        }
    }

    func testBalloonsBecomeNotificationsThatAnswer() {
        tray.handle(.icon(icon()))
        tray.handle(.balloon(TrayBalloon(id: id, title: "", text: "Done")))
        XCTAssertEqual(notifications.shown, [TrayBalloon(id: id, title: "Sync", text: "Done")])
        XCTAssertEqual(messages, [KAFES_NOTIFY_BALLOON_SHOW])
        notifications.answer(id, KAFES_NOTIFY_BALLOON_CLICK)
        XCTAssertEqual(messages.last, KAFES_NOTIFY_BALLOON_CLICK)
        tray.handle(.balloon(TrayBalloon(id: id, title: "", text: "")))
        XCTAssertEqual(notifications.removed, [id])
        XCTAssertEqual(messages.count, 2, "The app knows already")

        tray.handle(.balloon(TrayBalloon(id: id, title: "", text: "Never mind")))
        tray.handle(.balloon(TrayBalloon(id: id, title: "", text: "")))
        XCTAssertEqual(messages.suffix(2), [KAFES_NOTIFY_BALLOON_SHOW, KAFES_NOTIFY_BALLOON_HIDE])

        tray.handle(.removed(id))
        notifications.answer(id, KAFES_NOTIFY_BALLOON_TIMEOUT)
        XCTAssertEqual(messages.count, 4, "Nobody is left to tell")
    }

    func testAClickOnAnotherIconClosesTheOpenMenu() {
        let other = TrayIcon.ID(window: 10, icon: 1)
        tray.handle(.icon(icon()))
        tray.handle(.icon(TrayIcon(id: other)))
        tray.click(id, at: .zero, right: true)
        tray.click(id, at: .zero, right: true)
        XCTAssertFalse(inputs.contains(.activateWindow(id: 9, active: false)))
        notified = other
        tray.click(other, at: .zero, right: true)
        XCTAssertEqual(inputs.filter { $0 == .activateWindow(id: 9, active: false) }.count, 1)
    }

    func testKeysGoToAMenuOnlyWhileItIsOpen() throws {
        try XCTSkipIf(NSApp.keyWindow != nil)
        func press(_ code: UInt16) throws {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code
            )))
        }
        func show(_ id: UInt32, _ shown: Bool = true, style: UInt32 = 0x8000_0000) {
            let frame = KafesRect(x: 10, y: 10, width: 200, height: 100)
            tray.handle(.windowUpserted(RemoteWindowInfo(
                id: id, ownerID: 9, style: style, extendedStyle: 0, showState: shown ? 5 : 0, title: "",
                frame: frame, visible: shown ? frame : nil
            )))
        }
        /// Whether Windows gets the arrow key.
        func takesKeys() throws -> Bool {
            inputs = []
            try press(0x7D)
            return inputs == [.key(code: 0x7D, pressed: true), .key(code: 0x7D, pressed: false)]
        }
        tray.handle(.icon(icon()))
        show(20)
        XCTAssertFalse(try takesKeys(), "No icon was clicked")
        tray.click(id, at: .zero, right: true)
        XCTAssertFalse(try takesKeys())
        show(1, style: 0x10C0_0000)
        XCTAssertFalse(try takesKeys(), "It is not a menu")
        show(21)
        show(22)
        XCTAssertTrue(try takesKeys())
        tray.handle(.windowDeleted(22))
        XCTAssertTrue(try takesKeys(), "Only a submenu closed")
        show(21, false)
        XCTAssertFalse(try takesKeys())
        show(23)
        XCTAssertFalse(try takesKeys(), "A tooltip is not the menu")

        // A second click opens the menu anew. The first one can go after that.
        tray.click(id, at: .zero, right: true)
        show(24)
        tray.click(id, at: .zero, right: true)
        tray.handle(.windowDeleted(24))
        show(25)
        XCTAssertTrue(try takesKeys())
        tray.handle(.interrupted(true))
        XCTAssertFalse(try takesKeys())
    }

    func testAMenuCanStillBeClosedWithoutItsIcon() {
        let second = TrayIcon.ID(window: 9, icon: 2)
        let other = TrayIcon.ID(window: 10, icon: 1)
        for id in [id, second, other] { tray.handle(.icon(TrayIcon(id: id))) }
        tray.click(id, at: .zero, right: true)
        for id in [id, second] { tray.handle(.removed(id)) }
        notified = other
        tray.click(other, at: .zero, right: true)
        XCTAssertTrue(inputs.contains(.activateWindow(id: 9, active: false)))
    }

    func testAnAnswerToAnEarlierBalloonLeavesTheNewOne() {
        tray.handle(.icon(icon()))
        tray.handle(.balloon(TrayBalloon(id: id, title: "", text: "First")))
        notifications.waits = true
        tray.handle(.balloon(TrayBalloon(id: id, title: "", text: "Second")))
        XCTAssertEqual(messages, [KAFES_NOTIFY_BALLOON_SHOW, KAFES_NOTIFY_BALLOON_HIDE], "The second one takes its place")
        tray.handle(.balloon(TrayBalloon(id: id, title: "", text: "Third")))
        XCTAssertEqual(messages.count, 2, "The app never heard that the second one was there")
        messages = []
        notifications.answer(id, KAFES_NOTIFY_BALLOON_TIMEOUT, earlier: 1)
        XCTAssertTrue(messages.isEmpty)
        notifications.answer(id, KAFES_NOTIFY_BALLOON_CLICK, earlier: 1)
        notifications.waiting?()
        notifications.expired = []
        notifications.answer(id, KAFES_NOTIFY_BALLOON_TIMEOUT)
        XCTAssertEqual(notifications.expired, [id], "Nothing waits for an answered one")
        XCTAssertEqual(messages, [KAFES_NOTIFY_BALLOON_CLICK, KAFES_NOTIFY_BALLOON_SHOW, KAFES_NOTIFY_BALLOON_TIMEOUT])
    }

    func testABalloonExpiresOnce() {
        let times = TrayIcons.balloonTimes
        TrayIcons.balloonTimes = 0...0.05
        defer { TrayIcons.balloonTimes = times }
        tray.handle(.icon(icon()))
        tray.handle(.balloon(TrayBalloon(id: id, title: "", text: "Done", timeout: 5)))
        wait(until: messages.count == 2)
        XCTAssertEqual(messages, [KAFES_NOTIFY_BALLOON_SHOW, KAFES_NOTIFY_BALLOON_TIMEOUT])
        notifications.answer(id, KAFES_NOTIFY_BALLOON_TIMEOUT)
        XCTAssertEqual(messages.count, 2)
        // The app hides its icon in answer. What it said can still be read, and clicked.
        var hidden = icon()
        hidden.isHidden = true
        tray.handle(.icon(hidden))
        XCTAssertTrue(tray.items.isEmpty)
        notifications.answer(id, KAFES_NOTIFY_BALLOON_CLICK)
        XCTAssertEqual(messages.last, KAFES_NOTIFY_BALLOON_CLICK)
        tray.handle(.icon(icon()))
        XCTAssertNotNil(tray.items[id]?.button?.image)
        tray.handle(.removed(id))
        XCTAssertTrue(notifications.removed.isEmpty)

        tray.handle(.icon(icon()))
        notifications.answer(id, KAFES_NOTIFY_BALLOON_CLICK)
        XCTAssertEqual(messages.count, 3, "It was about an earlier icon with the same ID")
        tray.handle(.balloon(TrayBalloon(id: id, title: "", text: "Gone")))
        tray.handle(.removed(id))
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(notifications.removed, [id])
        XCTAssertEqual(messages.count, 4)

        notifications.waits = true
        notifications.expired = []
        messages = []
        tray.handle(.icon(icon()))
        tray.handle(.balloon(TrayBalloon(id: id, title: "", text: "Late")))
        wait(until: !messages.isEmpty)
        notifications.waiting?()
        XCTAssertEqual(notifications.expired, [id])
        XCTAssertEqual(messages, [KAFES_NOTIFY_BALLOON_TIMEOUT], "It was never shown")
    }
}
