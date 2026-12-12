// NotificationApp.swift

import AppKit
import UserNotifications

@main
@MainActor
final class NotificationApp: NSObject, NSApplicationDelegate {
    static func main() {
        let delegate = NotificationApp()
        let app = NSApplication.shared
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            defer { NSApplication.shared.terminate(nil) }
            guard CommandLine.arguments.count == 2,
                  let notice = ReconnectNotice(CommandLine.arguments[1]) else { return }
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = notice.title
            content.body = notice.body
            try? await center.add(UNNotificationRequest(identifier: notice.role, content: content, trigger: nil))
        }
    }
}
