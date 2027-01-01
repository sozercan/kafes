import Foundation
import UserNotifications

/// A notification of a Windows app, as Windows keeps it in its notification center.
struct WindowsNotification: Equatable {
    let id: UInt32
    /// Can be empty, as Windows does not know every app that sends one.
    var appName = ""
    var appID = ""
    var title = ""
    var body = ""

    var content: UNMutableNotificationContent {
        let titles = [title, appName].filter { !$0.isEmpty }
        let content = UNMutableNotificationContent()
        content.title = titles.first ?? "Windows"
        if titles.count == 2, titles[0] != titles[1] { content.subtitle = titles[1] }
        content.body = body
        content.sound = .default
        content.threadIdentifier = appID
        return content
    }
}

enum WindowsNotificationEvent: Equatable {
    case posted(WindowsNotification)
    /// Dismissed on the PC, or taken back by its app.
    case removed(UInt32)
    /// Windows does not let the helper see notifications.
    case denied
}

/// Notification IDs are local to one Windows connection. The OS can still be asking
/// for permission when an app replaces or withdraws a notification.
@MainActor
class Notifications: NSObject {
    let connection = UUID().uuidString
    var onOpen: ((_ appID: String) -> Void)?
    private var pending: [String: UNNotificationRequest] = [:]
    private var center: UNUserNotificationCenter { .current() }

    #if os(macOS)
    static let category = "tray"
    var onAnswer: ((TrayIcon.ID, _ token: Int, _ message: Int) -> Void)?

    private func identifier(_ id: TrayIcon.ID) -> String { "\(connection)-\(id.window)-\(id.icon)" }

    func show(_ balloon: TrayBalloon, token: Int, shown: @escaping @MainActor @Sendable () -> Void) {
        let content = UNMutableNotificationContent()
        content.title = balloon.title
        content.body = balloon.text
        content.sound = balloon.isSilent ? nil : .default
        content.categoryIdentifier = Self.category
        content.threadIdentifier = identifier(balloon.id)
        content.userInfo = ["connection": connection, "token": token, "window": balloon.id.window, "icon": balloon.id.icon]
        add(content, as: content.threadIdentifier, shown: shown)
    }

    func remove(_ id: TrayIcon.ID) { remove(identifier(id)) }
    /// Too late to show it. One already delivered stays in Notification Center.
    func expire(_ id: TrayIcon.ID) { pending[identifier(id)] = nil }
    #else
    private let pc: String

    init(pc: String) {
        self.pc = pc
        super.init()
        // The first notification can arrive while the app is in the background.
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }
    #endif

    func show(_ notification: WindowsNotification) {
        let content = notification.content
        #if os(macOS)
        content.userInfo = ["connection": connection, "app": notification.appID]
        #else
        // A tap can launch Kafes again. It belongs to this PC and account.
        content.userInfo = ["pc": pc, "app": notification.appID]
        #endif
        add(content, as: "\(connection)-\(notification.id)")
    }

    private func add(_ content: UNNotificationContent, as id: String, shown: (@MainActor @Sendable () -> Void)? = nil) {
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        pending[id] = request
        let deliver: @MainActor @Sendable (Bool) -> Void = { [self] allowed in
            guard pending[id] === request else { return }
            pending[id] = nil
            guard allowed else { return }
            center.add(request) { error in
                if error == nil, let shown { DispatchQueue.main.async(execute: shown) }
            }
        }
        center.requestAuthorization(options: [.alert, .sound]) { allowed, _ in
            DispatchQueue.main.async { deliver(allowed) }
        }
    }

    func close() {
        onOpen = nil
        #if os(iOS)
        // iOS opens apps by saved PC, even after Kafes quits. Only post while connected.
        pending.removeAll()
        #endif
    }

    func remove(windowsID id: UInt32) { remove("\(connection)-\(id)") }

    private func remove(_ id: String) {
        pending[id] = nil
        center.removePendingNotificationRequests(withIdentifiers: [id])
        center.removeDeliveredNotifications(withIdentifiers: [id])
    }
}

/// Has the helper on the PC tell of the notifications of all apps.
@MainActor
final class WindowsNotifications {
    static let timeout: TimeInterval = 60
    /// The launch takes 8000 characters. Windows keeps 20 for each app.
    static let mostShown = 400

    private let folder: URL?
    private let helper: PCHelper
    private let notifications: Notifications?
    private let onFailure: (String) -> Void
    /// A late result belongs only to the launch that used its file.
    private enum Status: Equatable { case idle, started(URL), failed }
    private var status = Status.idle
    /// Those on the Mac that are still on the PC, as far as Kafes knows.
    private var shown: Set<UInt32> = []
    private var hasReported = false

    init(
        folder: URL?, helper: PCHelper, notifications: Notifications?,
        onOpen: ((_ appID: String) -> Void)? = nil, onFailure: @escaping (String) -> Void
    ) {
        self.folder = folder
        self.helper = helper
        self.notifications = notifications
        self.onFailure = onFailure
        notifications?.onOpen = onOpen
    }

    /// Starts the helper once per connection. Call this only while a Windows app is open: Windows
    /// signs a session out soon after its last program ends, and the helper must not be that one.
    func start() {
        guard status == .idle, let folder else { return }
        // The helper cannot say whether the oldest of too many are gone, so they do not stay.
        for id in shown.sorted().dropLast(Self.mostShown) { handle(.removed(id)) }
        let file = PCHelper.file("notifications-", ".txt", in: folder)
        let ids = shown.sorted().map(String.init)
        let asked = helper.send("notifications", ids, file: file, timeout: Self.timeout) { [weak self] result in
            guard let self, self.status == .started(file) else { return }
            if case let .failure(error) = result { self.failed(error.localizedDescription) }
        }
        // Do not ask again for every window. A reconnect can try again.
        status = .started(file)
        if !asked { report("Could not ask the PC for them.") }
    }

    /// Once is enough: what stops the helper, such as a policy of the PC, stops the next one too.
    private func failed(_ reason: String) {
        status = .failed
        report(reason)
    }

    private func report(_ reason: String) {
        guard !hasReported else { return }
        hasReported = true
        onFailure(reason)
    }

    func handle(_ event: WindowsNotificationEvent) {
        switch event {
        case let .posted(notification):
            shown.insert(notification.id)
            notifications?.show(notification)
        case let .removed(id):
            shown.remove(id)
            notifications?.remove(windowsID: id)
        case .denied:
            // The helper keeps looking, as the user can allow it at any time.
            report("Windows does not let the helper see them. On the PC, open Settings → Privacy & security → "
                + "Notifications, and let apps and desktop apps access your notifications.")
        }
    }

    /// The helper ends with the connection. What it showed stays, as most of it is still unread.
    /// The next helper says which of those are gone.
    func connectionLost() {
        if case .started = status { status = .idle }
    }

    func close() {
        connectionLost()
        notifications?.close()
    }
}
