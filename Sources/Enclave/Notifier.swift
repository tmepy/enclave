import Foundation
import UserNotifications
import EnclaveCore

/// macOS notifications (Notification Center). Only works when running from
/// the Enclave.app bundle; silently does nothing for a bare debug binary.
enum Notifier {
    static var available: Bool { Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app" }

    static func setup() {
        guard available else { return }
        UNUserNotificationCenter.current().delegate = Delegate.shared
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            // Ad-hoc signed apps can be refused silently, so leave a trace.
            let line = "\(Date()) notifications authorization: granted=\(granted) error=\(error.map { "\($0)" } ?? "none")\n"
            let url = Paths.logs.appendingPathComponent("notifications.log")
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
            else { try? line.write(to: url, atomically: true, encoding: .utf8) }
        }
    }

    static func post(_ title: String, _ body: String) {
        guard available else { return }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    /// Show banners even while Enclave is the frontmost app.
    final class Delegate: NSObject, UNUserNotificationCenterDelegate {
        static let shared = Delegate()
        func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
            completionHandler([.banner, .list])
        }
    }
}
