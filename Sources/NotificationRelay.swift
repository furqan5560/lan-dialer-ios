import Foundation
import UserNotifications
import UIKit
import Combine

@MainActor
final class NotificationRelay: NSObject, ObservableObject {
    @Published private(set) var authorizationStatus = "Not determined"

    private let center = UNUserNotificationCenter.current()
    private let categoryIdentifier = "OTP_RECEIVED"
    private let codeKey = "otpCode"

    func configure() {
        center.delegate = self
        let copyAction = UNNotificationAction(
            identifier: "COPY_OTP_CODE",
            title: "Copy Code",
            options: []
        )
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: categoryIdentifier,
                actions: [copyAction],
                intentIdentifiers: [],
                options: []
            )
        ])
        Task { await refreshAuthorizationStatus() }
    }

    func requestPermission() async {
        do {
            _ = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            await refreshAuthorizationStatus()
        } catch {
            AppLog.error("Notification permission request failed: \(error)")
        }
    }

    func schedule(for item: SyncedSmsItem) {
        Task {
            let settings = await center.notificationSettings()
            guard settings.authorizationStatus == .authorized
                    || settings.authorizationStatus == .provisional
                    || settings.authorizationStatus == .ephemeral else {
                return
            }

            let content = UNMutableNotificationContent()
            content.title = "SMS from \(item.sender)"
            content.body = item.body.isEmpty
                ? (item.extractedCode.map { "Verification code: \($0)" } ?? "A new message arrived.")
                : item.body
            if item.extractedCode != nil {
                content.categoryIdentifier = categoryIdentifier
            }
            if let code = item.extractedCode {
                content.userInfo[codeKey] = code
            }

            let request = UNNotificationRequest(
                identifier: "sms-\(item.id)",
                content: content,
                trigger: nil
            )
            do {
                try await center.add(request)
            } catch {
                AppLog.error("Unable to schedule OTP notification: \(error)")
            }
        }
    }

    private func refreshAuthorizationStatus() async {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            authorizationStatus = "Allowed"
        case .denied:
            authorizationStatus = "Denied"
        case .notDetermined:
            authorizationStatus = "Not determined"
        @unknown default:
            authorizationStatus = "Unknown"
        }
    }
}

extension NotificationRelay: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .badge])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if response.actionIdentifier == "COPY_OTP_CODE",
           let code = response.notification.request.content.userInfo["otpCode"] as? String {
            DispatchQueue.main.async {
                UIPasteboard.general.string = code
                completionHandler()
            }
        } else {
            completionHandler()
        }
    }
}
