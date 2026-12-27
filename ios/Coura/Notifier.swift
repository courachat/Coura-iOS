import Foundation
import UserNotifications
import UIKit

// Message notifications (Android NotificationHelper.showMessageNotification), shown while the app
// runs: never for the conversation on screen, a muted one or a locked chat; one thread per
// conversation; the content as Settings → Notifications says ("full", "name_only", "none").
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    // The conversation (peer or group id) on screen, set by the chat screens.
    var openConversation: String?
    var appActive = true
    private var counts: [String: Int] = [:]

    func requestPermission() {
        UNUserNotificationCenter.current().delegate = self
        // The UI tests cannot answer the system question.
        guard !ProcessInfo.processInfo.arguments.contains("-uitestReset") else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func message(conversation: String, sender: String, text: String, groupName: String? = nil, muted: Bool) {
        let d = UserDefaults.standard
        guard d.object(forKey: "coura.pref.notifMessages") as? Bool ?? true, !muted,
              !(appActive && openConversation == conversation) else { return }
        let content = UNMutableNotificationContent()
        content.threadIdentifier = conversation
        content.sound = .default
        content.userInfo = ["conversation": conversation]
        counts[conversation, default: 0] += 1
        let mode = d.string(forKey: "coura.pref.notifContent") ?? "full"
        if ChatLock.shared.isLocked(conversation) || mode == "none" {
            // A locked chat, or "neither name nor content": the bare line.
            content.title = String(localized: "New notification", bundle: AppLanguage.bundle)
        } else if mode == "name_only" {
            content.title = groupName ?? sender
            let n = counts[conversation] ?? 1
            content.body = n == 1 ? String(localized: "New message", bundle: AppLanguage.bundle)
                : String(format: String(localized: "%lld new messages", bundle: AppLanguage.bundle), n)
        } else {
            content.title = groupName ?? sender
            content.body = groupName != nil ? "\(sender): \(text)" : text
        }
        let req = UNNotificationRequest(identifier: conversation, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    // Something new for the account put away (AccountVault.watchOthers): its name, nothing else.
    func otherAccount(id: String, name: String) {
        guard UserDefaults.standard.object(forKey: "coura.pref.notifMessages") as? Bool ?? true else { return }
        let content = UNMutableNotificationContent()
        content.threadIdentifier = "account-" + id
        content.sound = .default
        content.title = name
        content.body = String(localized: "New notification", bundle: AppLanguage.bundle)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "account-" + id, content: content, trigger: nil))
    }

    // Shown as a banner while COURA is open too (another conversation than the one on screen).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }

    // A tap opens its conversation.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let conv = response.notification.request.content.userInfo["conversation"] as? String
        Task { @MainActor in if let conv { CallLinkSignals.shared.openChat = conv } }
        completionHandler()
    }

    // The conversation was read: its notification and count go.
    func clear(_ conversation: String) {
        counts[conversation] = nil
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [conversation])
    }
}
