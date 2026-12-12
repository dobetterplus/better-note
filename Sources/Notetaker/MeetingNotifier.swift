import Foundation
import AppKit
import UserNotifications

/// The "your meeting is ready" notification — the thing Chris actually acts on.
/// Clicking it opens the Meeting folder in Finder.
final class MeetingNotifier: NSObject, UNUserNotificationCenterDelegate {

    static let shared = MeetingNotifier()

    private var askedForPermission = false

    /// Called once on launch so a click on a notification still lands somewhere.
    func install() {
        UNUserNotificationCenter.current().delegate = self
    }

    /// Ask the first time a Meeting finishes — not at launch, where it would be a mystery prompt.
    private func ensureAuthorization() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()

        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .denied:
            return false
        default:
            guard !askedForPermission else { return false }
            askedForPermission = true
            return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        }
    }

    func notify(title: String, body: String, folder: URL) async {
        guard Bundle.main.bundleIdentifier != nil else { return }
        guard await ensureAuthorization() else { return }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["folder": folder.path]

        let request = UNNotificationRequest(identifier: UUID().uuidString,
                                            content: content,
                                            trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }

    // MARK: - UNUserNotificationCenterDelegate

    /// Show the banner even when Notetaker happens to be the front app.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse) async {
        guard let path = response.notification.request.content.userInfo["folder"] as? String
        else { return }
        let url = URL(fileURLWithPath: path)
        await MainActor.run {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
}
