import AppKit
import CKafes
import UserNotifications

/// An icon Windows would show in its notification area.
struct TrayIcon: Equatable {
    struct ID: Hashable {
        let window: UInt32
        let icon: UInt32
    }

    let id: ID
    /// What the app understands: from version 3 on, more than plain mouse messages.
    var version: UInt32 = 0
    var tooltip = ""
    /// Straight-alpha RGBA rows. Empty until Windows sends an icon.
    var width = 0
    var height = 0
    var rgba = Data()
    /// Not in the menu bar, but its app can still show balloons and hear about them.
    var isHidden = false
}

/// A notification from an app's tray icon.
struct TrayBalloon: Equatable {
    let id: TrayIcon.ID
    let title: String
    /// An empty text takes the last one away.
    let text: String
    var isSilent = false
    var timeout: TimeInterval = 0
}

enum TrayEvent: Equatable {
    case icon(TrayIcon)
    case removed(TrayIcon.ID)
    case balloon(TrayBalloon)
}

/// Shows the tray icons of Windows apps in the menu bar, and their balloons as notifications.
final class TrayIcons: NSObject {
    /// Sends a KAFES_NOTIFY_* message to the owner of an icon.
    typealias Notify = (TrayIcon.ID, Int) -> Void

    private let notify: Notify
    private let send: (RemoteInput) -> Void
    /// The desktop pixel under a screen point.
    private let desktopPoint: (CGPoint) -> (x: UInt16, y: UInt16)
    private let notifications: Notifications?
    private var icons: [TrayIcon.ID: (icon: TrayIcon, item: NSStatusItem?)] = [:]
    /// Balloons whose app has yet to hear what became of them, with their timeouts and whether
    /// it heard that they are there.
    private var balloons: [TrayIcon.ID: (token: Int, timeout: DispatchWorkItem, shown: Bool)] = [:]
    /// Counts the balloons, so that each has a token of its own.
    private var lastToken = 0
    /// The first balloon of each icon. Earlier ones were of another icon with the same ID.
    private var firstTokens: [TrayIcon.ID: Int] = [:]
    /// The window whose menu may still be open.
    private var clicked: UInt32?
    /// What came of the last click, for the keys.
    private enum Menu {
        case awaited
        /// The menu and its submenus, in whichever process they are.
        case open(Set<UInt32>)
    }
    private var menu: Menu?
    private var observer: NSObjectProtocol?
    private var keyMonitor: Any?

    init(
        notifications: Notifications? = Notifications.system(),
        desktopPoint: @escaping (CGPoint) -> (x: UInt16, y: UInt16),
        send: @escaping (RemoteInput) -> Void, notify: @escaping Notify
    ) {
        self.notifications = notifications
        self.desktopPoint = desktopPoint
        self.send = send
        self.notify = notify
        super.init()
        notifications?.onAnswer = { [weak self] id, token, message in
            // An icon that is gone has nobody left to answer.
            guard let self, self.icons[id] != nil, let first = self.firstTokens[id], token >= first else { return }
            // The answer can be to an earlier balloon than the one there now.
            let waiting = self.balloons[id]?.token == token && self.forgetBalloon(id)
            // In Notification Center, a click still opens what an expired one was about.
            if message == KAFES_NOTIFY_BALLOON_CLICK { AppDelegate.activateKafes() } else if !waiting { return }
            self.notify(id, message)
        }
        // A tray app's menu belongs to no window here that could lose the focus, so Windows
        // would keep it open when the user turns to another app.
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if let app, !Self.isKafes(app) { self?.closeMenu() }
        }
        // The menu may be in the process of a Dock app while Kafes is in front.
        keyMonitor = MenuKeys.monitor(while: { [weak self] in
            if case .open = self?.menu { return true } else { return false }
        }, send: send)
    }

    var items: [TrayIcon.ID: NSStatusItem] { icons.compactMapValues(\.item) }

    func handle(_ event: TrayEvent) {
        switch event {
        case let .icon(icon): show(icon)
        case let .removed(id): remove(id)
        case let .balloon(balloon):
            let id = balloon.id
            let wasShown = balloons[id]?.shown == true
            forgetBalloon(id)
            // Taken away, or replaced by this one.
            if wasShown { notify(id, KAFES_NOTIFY_BALLOON_HIDE) }
            guard !balloon.text.isEmpty else {
                notifications?.remove(id)
                return
            }
            // The app may hide its icon then. The notification stays in Notification Center.
            let timeout = DispatchWorkItem { [weak self] in
                self?.balloons[id] = nil
                self?.notifications?.expire(id)
                self?.notify(id, KAFES_NOTIFY_BALLOON_TIMEOUT)
            }
            lastToken += 1
            let token = lastToken
            balloons[id] = (token, timeout, false)
            if firstTokens[id] == nil { firstTokens[id] = token }
            let seconds = min(max(balloon.timeout, Self.balloonTimes.lowerBound), Self.balloonTimes.upperBound)
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: timeout)
            // Windows shows the app's name there when the app has no title for it.
            let name = icons[id]?.icon.tooltip.split(whereSeparator: \.isNewline).first.map(String.init)
            notifications?.show(TrayBalloon(
                id: id, title: balloon.title.isEmpty ? name ?? "" : balloon.title,
                text: balloon.text, isSilent: balloon.isSilent
            ), token: token) { [weak self] in
                // By then, it may have expired or made way for another one.
                guard let self, self.balloons[id]?.token == token else { return }
                self.balloons[id]?.shown = true
                self.notify(id, KAFES_NOTIFY_BALLOON_SHOW)
            }
        }
    }

    /// Windows keeps a balloon for at least and at most this many seconds.
    static var balloonTimes: ClosedRange<TimeInterval> = 10...30

    /// Whether its app was still waiting to hear about it.
    @discardableResult
    private func forgetBalloon(_ id: TrayIcon.ID) -> Bool {
        guard let balloon = balloons.removeValue(forKey: id) else { return false }
        balloon.timeout.cancel()
        notifications?.expire(id)
        return true
    }

    func close() {
        icons.keys.forEach(remove)
        notifications?.onAnswer = nil
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        observer = nil
        keyMonitor = nil
    }

    private func show(_ icon: TrayIcon) {
        let previous = icons[icon.id]
        guard !icon.isHidden else {
            icons[icon.id] = (icon, nil)
            if let item = previous?.item { NSStatusBar.system.removeStatusItem(item) }
            return
        }
        let item = previous?.item ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        icons[icon.id] = (icon, item)
        guard let button = item.button else { return }
        let isNew = previous?.item == nil
        if isNew {
            button.target = self
            button.action = #selector(clicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        if isNew || previous?.icon.width != icon.width || previous?.icon.height != icon.height || previous?.icon.rgba != icon.rgba {
            button.image = Self.image(for: icon)
        }
        button.toolTip = icon.tooltip
        button.setAccessibilityLabel(icon.tooltip.isEmpty ? "Windows app" : icon.tooltip)
    }

    private func remove(_ id: TrayIcon.ID) {
        if forgetBalloon(id) { notifications?.remove(id) }
        firstTokens[id] = nil
        if let item = icons.removeValue(forKey: id)?.item { NSStatusBar.system.removeStatusItem(item) }
        // Its menu can still be open, so `clicked` stays.
    }

    private static func image(for icon: TrayIcon) -> NSImage? {
        guard let image = WindowManager.image(width: icon.width, height: icon.height, rgba: icon.rgba, scale: 1) else {
            return NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil)
        }
        let scale = 18 / max(image.size.width, image.size.height)
        image.size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        return image
    }

    // MARK: Clicks

    @objc private func clicked(_ button: NSStatusBarButton) {
        guard let id = icons.first(where: { $0.value.item?.button === button })?.key else { return }
        // VoiceOver presses the button without a mouse event, and only those count clicks.
        let event = NSApp.currentEvent.flatMap { [.leftMouseUp, .rightMouseUp].contains($0.type) ? $0 : nil }
        let right = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        let frame = button.window?.frame ?? CGRect(origin: NSEvent.mouseLocation, size: .zero)
        click(id, at: CGPoint(x: frame.midX, y: frame.minY), right: right, double: !right && event?.clickCount == 2)
    }

    /// `point` is where on the screen a menu should open.
    func click(_ id: TrayIcon.ID, at point: CGPoint, right: Bool, double: Bool = false) {
        guard let icon = icons[id]?.icon else { return }
        if clicked != id.window { closeMenu() }
        clicked = id.window
        menu = .awaited
        AppDelegate.activateKafes()
        let position = desktopPoint(point)
        send(.mouseMove(x: position.x, y: position.y))
        // Windows sends no selection for a second click.
        var messages = right
            ? [KAFES_NOTIFY_RIGHT_DOWN, KAFES_NOTIFY_RIGHT_UP, KAFES_NOTIFY_CONTEXT_MENU]
            : [double ? KAFES_NOTIFY_LEFT_DOUBLE_CLICK : KAFES_NOTIFY_LEFT_DOWN, KAFES_NOTIFY_LEFT_UP, KAFES_NOTIFY_SELECT]
        // Older apps only know mouse messages. In version 3, a context menu message came from the keyboard only.
        if double || icon.version < (right ? 4 : 3) { messages.removeLast() }
        messages.forEach { notify(id, $0) }
    }

    /// Nothing says when a menu closes, but its window goes then.
    func handle(_ event: WindowEvent) {
        guard let menu else { return }
        var open: Set<UInt32> = []
        if case let .open(windows) = menu { open = windows }
        switch event {
        case let .windowUpserted(info) where info.isTransient && info.visible != nil: open.insert(info.id)
        case let .windowUpserted(info): open.remove(info.id)
        case let .windowDeleted(id): open.remove(id)
        // Windows closes menus when it loses the connection.
        case .interrupted(true): return self.menu = nil
        default: return
        }
        if !open.isEmpty { self.menu = .open(open) } else if case .open = menu { self.menu = nil }
    }

    private func closeMenu() {
        menu = nil
        guard let window = clicked else { return }
        clicked = nil
        send(.activateWindow(id: window, active: false))
    }

    /// Kafes itself or one of its Dock apps, which may just be showing what the icon opened.
    private static func isKafes(_ app: NSRunningApplication) -> Bool {
        app == .current || app.bundleIdentifier.map { id in
            [DockAppBundle.proxyPrefix, DockAppBundle.launcherPrefix].contains { id.hasPrefix($0) }
        } ?? false
    }
}

/// The keys for a Windows menu that has no Mac window beside it to take them, as with a tray icon.
enum MenuKeys {
    /// Escape, Return, Enter, Space and the arrows.
    private static let codes: Set<UInt16> = [0x35, 0x24, 0x4C, 0x31, 0x7B, 0x7C, 0x7D, 0x7E]

    static func monitor(while mayBeOpen: @escaping () -> Bool, send: @escaping (RemoteInput) -> Void) -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // With a key window, the keys belong there: what is open can also be a tooltip.
            guard mayBeOpen(), NSApp.keyWindow == nil, codes.contains(event.keyCode),
                  event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return event }
            send(.key(code: event.keyCode, pressed: true))
            send(.key(code: event.keyCode, pressed: false))
            return nil
        }
    }
}

/// What Windows apps have to say, as Mac notifications.
class Notifications: NSObject {
    /// The user clicked or dismissed the one with this token: the message its icon's owner expects.
    var onAnswer: ((TrayIcon.ID, _ token: Int, _ message: Int) -> Void)?

    func show(_ balloon: TrayBalloon, token: Int, shown: @escaping () -> Void) {}
    func remove(_ id: TrayIcon.ID) {}
    /// Too late to show it. One that is there already stays in Notification Center.
    func expire(_ id: TrayIcon.ID) {}

    /// The user clicked one that a Windows app with this ID sent.
    var onOpen: ((_ appID: String) -> Void)?

    func show(_ notification: WindowsNotification) {}
    func remove(windowsID id: UInt32) {}

    /// New for each connection, whose apps are the only ones to hear about its notifications.
    /// `nil` outside an app bundle, such as in tests, where macOS has no notifications.
    static func system() -> Notifications? {
        Bundle.main.bundleURL.pathExtension == "app" ? SystemNotifications() : nil
    }
}

private final class SystemNotifications: Notifications, UNUserNotificationCenterDelegate {
    private static let category = "tray"
    private static let window = "window"
    private static let icon = "icon"
    private static let connection = "connection"
    private static let token = "token"
    private static let app = "app"

    private let center = UNUserNotificationCenter.current()
    /// Tells these notifications from any left by an earlier connection, which can have the same IDs.
    private let connection = UUID().uuidString
    /// What Windows still shows, by identifier, with the token of a balloon. The user can take a while to allow them.
    private var wanted: [String: Int] = [:]

    override init() {
        super.init()
        center.delegate = self
        center.setNotificationCategories([UNNotificationCategory(
            identifier: Self.category, actions: [], intentIdentifiers: [], options: .customDismissAction
        )])
    }

    private func identifier(_ id: TrayIcon.ID) -> String { "\(connection)-\(id.window)-\(id.icon)" }
    private func identifier(windowsID id: UInt32) -> String { "\(connection)-\(id)" }

    override func show(_ balloon: TrayBalloon, token: Int, shown: @escaping () -> Void) {
        let identifier = identifier(balloon.id)
        let content = UNMutableNotificationContent()
        content.title = balloon.title
        content.body = balloon.text
        content.sound = balloon.isSilent ? nil : .default
        content.categoryIdentifier = Self.category
        content.threadIdentifier = identifier
        content.userInfo = [Self.connection: connection, Self.token: token,
                            Self.window: balloon.id.window, Self.icon: balloon.id.icon]
        add(content, as: identifier, token: token, added: shown)
    }

    override func show(_ notification: WindowsNotification) {
        let titles = [notification.title, notification.appName].filter { !$0.isEmpty }
        let content = UNMutableNotificationContent()
        content.title = titles.first ?? "Windows"
        if titles.count == 2, titles[0] != titles[1] { content.subtitle = titles[1] }
        content.body = notification.body
        content.sound = .default
        content.threadIdentifier = notification.appID
        content.userInfo = [Self.connection: connection, Self.app: notification.appID]
        let identifier = identifier(windowsID: notification.id)
        // From here on, macOS knows it, and so can `remove`.
        add(content, as: identifier, token: 0) { self.wanted[identifier] = nil }
    }

    private func add(_ content: UNNotificationContent, as identifier: String, token: Int, added: @escaping () -> Void) {
        wanted[identifier] = token
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        // macOS asks the user only the first time.
        center.requestAuthorization(options: [.alert, .sound]) { allowed, _ in
            DispatchQueue.main.async {
                guard allowed else {
                    self.wanted[identifier] = nil
                    return
                }
                guard self.wanted[identifier] == token else { return }
                self.center.add(request) { error in
                    if error == nil { DispatchQueue.main.async(execute: added) }
                }
            }
        }
    }

    override func remove(_ id: TrayIcon.ID) { remove(identifier(id)) }
    override func remove(windowsID id: UInt32) { remove(identifier(windowsID: id)) }

    private func remove(_ identifier: String) {
        wanted[identifier] = nil
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    override func expire(_ id: TrayIcon.ID) { wanted[identifier(id)] = nil }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let clicked = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        DispatchQueue.main.async {
            guard info[Self.connection] as? String == self.connection else { return completionHandler() }
            if let appID = info[Self.app] as? String {
                if clicked { self.onOpen?(appID) }
            } else if let token = info[Self.token] as? Int,
               let window = info[Self.window] as? UInt32, let icon = info[Self.icon] as? UInt32 {
                self.onAnswer?(.init(window: window, icon: icon), token, clicked ? KAFES_NOTIFY_BALLOON_CLICK : KAFES_NOTIFY_BALLOON_TIMEOUT)
            }
            completionHandler()
        }
    }
}
