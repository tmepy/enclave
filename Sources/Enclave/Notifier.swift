import AppKit
import Foundation
import UserNotifications
import EnclaveCore

/// macOS notifications (Notification Center). Only works when running from
/// the Enclave.app bundle; silently does nothing for a bare debug binary.
enum Notifier {
    static var available: Bool { Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app" }

    /// System Settings → Notifications, on Enclave's entry when possible.
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(Bundle.main.bundleIdentifier ?? "dev.enclave.Enclave")")!

    static func setup() {
        guard available else { return }
        UNUserNotificationCenter.current().delegate = Delegate.shared
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            // Ad-hoc signed apps can be refused silently, so leave a trace.
            let line = "\(Date()) notifications authorization: granted=\(granted) error=\(error.map { "\($0)" } ?? "none")\n"
            let url = Paths.logs.appendingPathComponent("notifications.log")
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
            else { try? line.write(to: url, atomically: true, encoding: .utf8) }
            refreshAuthorization()
        }
    }

    /// Updates AppModel.notificationsAllowed from the current system setting.
    static func refreshAuthorization() {
        guard available else { return }
        UNUserNotificationCenter.current().getNotificationSettings { s in
            let ok = s.authorizationStatus == .authorized || s.authorizationStatus == .provisional
            Task { @MainActor in AppModel.shared.notificationsAllowed = ok }
        }
    }

    /// `section`: the page to open when the notification is clicked.
    static func post(_ title: String, _ body: String, section: Section? = nil) {
        guard available else { return }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        if let section { c.userInfo = ["section": section.rawValue] }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    final class Delegate: NSObject, UNUserNotificationCenterDelegate {
        static let shared = Delegate()
        /// Show banners even while Enclave is the frontmost app.
        func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
            completionHandler([.banner, .list])
        }
        /// Clicking a notification opens Enclave on the relevant page.
        func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                    withCompletionHandler completionHandler: @escaping () -> Void) {
            let raw = response.notification.request.content.userInfo["section"] as? String
            Task { @MainActor in
                if let raw, let s = Section(rawValue: raw) { AppModel.shared.section = s }
                AppModel.shared.showMainWindow()
                completionHandler()
            }
        }
    }
}
