import Foundation
@preconcurrency import UserNotifications

/// Only the explicitly enabled local quota feature calls this adapter.
@MainActor
enum QuotaAlertCenter {
    static func requestPermission() async throws -> Bool {
        try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
    }

    static func allowsScheduling() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
    }

    static func existingRequestIDs() async -> Set<String> {
        let center = UNUserNotificationCenter.current()
        let pending: [String] = await withCheckedContinuation { continuation in
            center.getPendingNotificationRequests { requests in
                continuation.resume(returning: requests.map(\.identifier))
            }
        }
        let delivered: [String] = await withCheckedContinuation { continuation in
            center.getDeliveredNotifications { notifications in
                continuation.resume(returning: notifications.map { $0.request.identifier })
            }
        }
        return Set(pending + delivered)
    }

    static func enqueue(id: String, title: String, body: String) async throws {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        // No badge or sound; presentation follows macOS and Focus settings.
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        try await UNUserNotificationCenter.current().add(request)
    }
}
