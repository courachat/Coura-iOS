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
    // The stores a reply or "Mark as read" from a notification acts on (registered by ContentView).
    private weak var account: Account?
    private weak var chats: ChatStore?
    private weak var groups: GroupStore?
    func register(account: Account, chats: ChatStore, groups: GroupStore) { self.account = account; self.chats = chats; self.groups = groups }

    // Android's notification buttons: Reply and Mark as read on a message, Call back on a missed call.
    private func categories() {
        let reply = UNTextInputNotificationAction(identifier: "reply", title: String(localized: "Reply", bundle: AppLanguage.bundle), options: [],
                                                  textInputButtonTitle: String(localized: "Send", bundle: AppLanguage.bundle),
                                                  textInputPlaceholder: String(localized: "Reply…", bundle: AppLanguage.bundle))
        let read = UNNotificationAction(identifier: "read", title: String(localized: "Mark as read", bundle: AppLanguage.bundle), options: [])
        let back = UNNotificationAction(identifier: "callback", title: String(localized: "Call back", bundle: AppLanguage.bundle), options: [.foreground])
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: "message", actions: [reply, read], intentIdentifiers: []),
            UNNotificationCategory(identifier: "missed", actions: [back], intentIdentifiers: []),
        ])
    }

    func requestPermission() {
        UNUserNotificationCenter.current().delegate = self
        categories()
        // The UI tests cannot answer the system question.
        guard !ProcessInfo.processInfo.arguments.contains("-uitestReset") else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    // An album's photos and videos counted as they arrive: "📷 3 photos", "📷 2 photos, 🎥 1 video"
    // in one notification (Android gridNotifText).
    private var albumCounts: [String: (Int, Int)] = [:]
    func fileText(_ f: Attachment) -> String {
        guard let g = f.gridId, (f.gridTotal ?? 1) > 1, f.viewOnce != true else { return f.notifText }
        var c = albumCounts[g] ?? (0, 0)
        if f.kind == "image" { c.0 += 1 } else { c.1 += 1 }
        albumCounts[g] = c
        let photoFmt = c.0 == 1 ? String(localized: "📷 %lld photo", bundle: AppLanguage.bundle) : String(localized: "📷 %lld photos", bundle: AppLanguage.bundle)
        let videoFmt = c.1 == 1 ? String(localized: "🎥 %lld video", bundle: AppLanguage.bundle) : String(localized: "🎥 %lld videos", bundle: AppLanguage.bundle)
        let photos = c.0 > 0 ? String(format: photoFmt, c.0) : nil
        let videos = c.1 > 0 ? String(format: videoFmt, c.1) : nil
        if let photos, let videos { return photos + ", " + videos }
        return photos ?? videos ?? f.notifText
    }

    func message(conversation: String, sender: String, text: String, groupName: String? = nil, muted: Bool) {
        let d = AccountSpace.current.defaults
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
        // Reply and Mark as read, except for a locked chat or when nothing of it shows.
        // Not for a channel: one does not reply to a channel from its notification.
        if !ChatLock.shared.isLocked(conversation) && mode != "none" && ChannelStore.shared.channel(conversation) == nil {
            content.categoryIdentifier = "message"
        }
        let req = UNNotificationRequest(identifier: conversation, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    // A call nobody answered (Android notif_call_missed), with Call back.
    func missedCall(peer: String, name: String, video: Bool) {
        guard AccountSpace.current.defaults.object(forKey: "coura.pref.notifCalls") as? Bool ?? true, !ChatLock.shared.isLocked(peer) else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Missed call", bundle: AppLanguage.bundle)
        content.body = name
        content.sound = .default
        content.categoryIdentifier = "missed"
        content.userInfo = ["conversation": peer, "callType": video ? "video" : "audio"]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "missed-" + peer, content: content, trigger: nil))
    }

    // A group call ringing (Android notif_group_call_incoming); its tap opens the group, where
    // Join and Decline are. A locked group never gets here.
    func groupCall(_ gid: String, name: String, video: Bool) {
        guard AccountSpace.current.defaults.object(forKey: "coura.pref.notifCalls") as? Bool ?? true else { return }
        let content = UNMutableNotificationContent()
        content.title = video ? String(localized: "Incoming group video call", bundle: AppLanguage.bundle)
            : String(localized: "Incoming group call", bundle: AppLanguage.bundle)
        content.body = AccountSpace.current.defaults.string(forKey: "coura.pref.notifContent") == "none" ? "" : name
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.userInfo = ["conversation": gid]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "gcall-" + gid, content: content, trigger: nil))
    }

    func cancelGroupCall(_ gid: String) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["gcall-" + gid])
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["gcall-" + gid])
    }

    // A locked chat's call: the bare line only (Android showLockedNotification).
    func lockedNotice(_ id: String) {
        guard AccountSpace.current.defaults.object(forKey: "coura.pref.notifCalls") as? Bool ?? true else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "New notification", bundle: AppLanguage.bundle)
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "locked-" + id, content: content, trigger: nil))
    }

    // Something new for the account put away (AccountVault.watchOthers): its name, nothing else.
    func otherAccount(id: String, name: String) {
        guard AccountSpace.current.defaults.object(forKey: "coura.pref.notifMessages") as? Bool ?? true else { return }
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
        let info = response.notification.request.content.userInfo
        let conv = info["conversation"] as? String
        let action = response.actionIdentifier
        let typed = (response as? UNTextInputNotificationResponse)?.userText
        let callType = info["callType"] as? String ?? "audio"
        Task { @MainActor in
            guard let conv else { completionHandler(); return }
            switch action {
            case "read": self.markRead(conv)
            case "reply": if let t = typed { await self.reply(conv, text: t) }
            case "callback": CallSession.shared.start(peer: conv, type: callType)
            default: CallLinkSignals.shared.openChat = conv
            }
            completionHandler()
        }
    }

    private func markRead(_ conv: String) {
        if conv.hasPrefix("GRP-") { groups?.markRead(conv) }
        else if ChannelStore.shared.channel(conv) != nil { ChannelStore.shared.markRead(conv) }
        else { chats?.markRead(conv) }
        clear(conv)
    }

    // A reply typed in the notification: sent like one typed in the conversation.
    private func reply(_ conv: String, text: String) async {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, let account, let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        let mid = UUID().uuidString.lowercased(), ts = Int64(Date().timeIntervalSince1970 * 1000)
        markRead(conv)
        if conv.hasPrefix("GRP-"), let groups, let g = groups.group(conv) {
            groups.add(.init(id: mid, senderId: id, text: t, ts: ts, sent: true, status: "sending", expiresAt: g.ttl.map { ts + $0 * 1000 }), group: conv)
            let ok = await GroupMessenger.sendText(t, groupId: conv, members: g.members, messageId: mid, ts: ts,
                                                   me: GroupMessenger.Identity(id: id, pubkeyHex: pub, privkey: sk, store: account.store),
                                                   relays: RelayPool(), ttl: g.ttl)
            groups.setStatus(ok ? "sent" : "error", message: mid, group: conv)
        } else if let chats {
            let ttl = chats.effectiveTtl(conv)
            _ = chats.add(.init(id: mid, text: t, ts: ts, sent: true, status: "sending", expiresAt: ttl.map { ts + $0 * 1000 }), peer: conv)
            do {
                _ = try await Messenger.sendText(t, to: conv, myId: id, myPubkeyHex: pub, privkey: sk, store: account.store,
                                                 relays: RelayPool(), messageId: mid, ts: ts, ttl: ttl)
                chats.setStatus("sent", message: mid, peer: conv)
            } catch { chats.setStatus("error", message: mid, peer: conv) }
        }
    }

    // The conversation was read: its notification and count go.
    func clear(_ conversation: String) {
        counts[conversation] = nil
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [conversation])
    }
}
