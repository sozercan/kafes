import UserNotifications

/// Shows the notifications of Windows apps as those of Kafes. `WindowsNotifications`, which the
/// Mac app has too, decides which.
final class Notifications: NSObject, UNUserNotificationCenterDelegate {
    /// The user tapped one that a Windows app with this ID sent.
    var onOpen: ((_ appID: String) -> Void)?

    private let center = UNUserNotificationCenter.current()
    /// Tells these from any left by an earlier connection, which can have the same IDs.
    private let connection = UUID().uuidString
    /// Those not taken back yet. The user can take a while to allow them.
    private var wanted: Set<UInt32> = []

    /// New for each connection, whose apps are the only ones to hear about its notifications.
    static func system() -> Notifications {
        let notifications = Notifications()
        // iOS asks the user only once. Do so now, as the first notification can come while
        // Kafes is not on the screen.
        notifications.center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        return notifications
    }

    private override init() {
        super.init()
        center.delegate = self
    }

    private func identifier(_ id: UInt32) -> String { "\(connection)-\(id)" }

    func show(_ notification: WindowsNotification) {
        let titles = [notification.title, notification.appName].filter { !$0.isEmpty }
        let content = UNMutableNotificationContent()
        content.title = titles.first ?? "Windows"
        if titles.count == 2, titles[0] != titles[1] { content.subtitle = titles[1] }
        content.body = notification.body
        content.sound = .default
        content.threadIdentifier = notification.appID
        content.userInfo = ["connection": connection, "app": notification.appID]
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

    // MARK: UNUserNotificationCenterDelegate

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void) {
        completion([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completion: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let app = info["app"] as? String
        let isCurrent = info["connection"] as? String == connection
        DispatchQueue.main.async { [weak self] in
            if isCurrent, response.actionIdentifier == UNNotificationDefaultActionIdentifier, let app { self?.onOpen?(app) }
            completion()
        }
    }
}
