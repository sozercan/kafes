import UserNotifications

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
