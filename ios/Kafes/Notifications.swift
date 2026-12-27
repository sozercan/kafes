import UserNotifications

/// Shows the notifications of Windows apps as those of Kafes. `WindowsNotifications`, which the
/// Mac app has too, decides which.
final class Notifications {
    /// `NotificationTaps` hears of taps here, also after iOS ended the app.
    var onOpen: ((_ appID: String) -> Void)?

    private let pc: String
    private let center = UNUserNotificationCenter.current()
    /// Tells these from any left by an earlier connection, which can have the same IDs.
    private let connection = UUID().uuidString
    /// Those not taken back yet. The user can take a while to allow them.
    private var wanted: Set<UInt32> = []

    /// For a connection to the PC with this account.
    static func system(pc: String) -> Notifications {
        let notifications = Notifications(pc: pc)
        // iOS asks the user only once. Do so now, as the first notification can come while
        // Kafes is not on the screen.
        notifications.center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        return notifications
    }

    private init(pc: String) { self.pc = pc }

    private func identifier(_ id: UInt32) -> String { "\(connection)-\(id)" }

    func show(_ notification: WindowsNotification) {
        let titles = [notification.title, notification.appName].filter { !$0.isEmpty }
        let content = UNMutableNotificationContent()
        content.title = titles.first ?? "Windows"
        if titles.count == 2, titles[0] != titles[1] { content.subtitle = titles[1] }
        content.body = notification.body
        content.sound = .default
        content.threadIdentifier = notification.appID
        content.userInfo = ["pc": pc, "app": notification.appID]
        let id = notification.id
        wanted.insert(id)
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] allowed, _ in
            DispatchQueue.main.async {
                guard let self, allowed, self.wanted.contains(id) else { return }
                self.center.add(UNNotificationRequest(identifier: self.identifier(id), content: content, trigger: nil))
            }
        }
    }

    func remove(windowsID id: UInt32) {
        wanted.remove(id)
        // iOS can still be about to show it.
        center.removePendingNotificationRequests(withIdentifiers: [identifier(id)])
        center.removeDeliveredNotifications(withIdentifiers: [identifier(id)])
    }
}

/// Opens the app of a notification that the user tapped. iOS can have started Kafes for that.
final class NotificationTaps: NSObject, UNUserNotificationCenterDelegate {
    private static let shared = NotificationTaps()

    /// iOS tells of the tap right after the app started, and only once.
    static func register() { UNUserNotificationCenter.current().delegate = shared }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void) {
        completion([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completion: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let (app, pc) = (info["app"] as? String, info["pc"] as? String)
        DispatchQueue.main.async {
            if response.actionIdentifier == UNNotificationDefaultActionIdentifier, let app, let pc {
                MainActor.assumeIsolated { Connection.shared.openApp(id: app, on: pc) }
            }
            completion()
        }
    }
}
