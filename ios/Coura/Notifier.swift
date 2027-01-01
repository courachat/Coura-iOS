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
    // With two accounts, which one a notification is for: its name after the title (Android
    // accountLabel), and the account a tap opens.
    private var accountTag: String { Accounts.shared.hasMultiple ? " · " + Accounts.shared.label(AccountSpace.current.id) : "" }
    private func withSpace(_ info: [String: Any]) -> [String: Any] { info.merging(["space": AccountSpace.current.id]) { a, _ in a } }

    // Android's notification buttons: Reply and Mark as read on a message, Call back on a missed call.
    private func categories() {
        let reply = UNTextInputNotificationAction(identifier: "reply", title: String(localized: "Reply", bundle: AppLanguage.bundle), options: [],
                                                  textInputButtonTitle: String(localized: "Send", bundle: AppLanguage.bundle),
                                                  textInputPlaceholder: String(localized: "Reply…", bundle: AppLanguage.bundle))
        let read = UNNotificationAction(identifier: "read", title: String(localized: "Mark as read", bundle: AppLanguage.bundle), options: [])
        let back = UNNotificationAction(identifier: "callback", title: String(localized: "Call back", bundle: AppLanguage.bundle), options: [.foreground])
        // A missed call: Call back, or a message typed right there (Android quick_message).
        let message = UNTextInputNotificationAction(identifier: "reply", title: String(localized: "Message", bundle: AppLanguage.bundle), options: [],
                                                    textInputButtonTitle: String(localized: "Send", bundle: AppLanguage.bundle),
                                                    textInputPlaceholder: String(localized: "Message…", bundle: AppLanguage.bundle))
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: "message", actions: [reply, read], intentIdentifiers: []),
            UNNotificationCategory(identifier: "missed", actions: [back, message], intentIdentifiers: []),
            // A group call ringing: Decline or Join (Android action_decline / action_join).
            UNNotificationCategory(identifier: "gcall", actions: [
                UNNotificationAction(identifier: "gdecline", title: String(localized: "Decline", bundle: AppLanguage.bundle), options: [.destructive]),
                UNNotificationAction(identifier: "gjoin", title: String(localized: "Join", bundle: AppLanguage.bundle), options: [.foreground])
            ], intentIdentifiers: []),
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

    // One conversation's notification holds its messages one per line (Android pendingMessages),
    // newest last; each line keeps its message id and its end for a disappearing message, also inside
    // the notification (userInfo), so a line can leave it after a relaunch too.
    // key: an album's id, whose line is updated in place ("📷 5 photos" becoming "📷 20 photos").
    private struct Line { let id: String; let text: String; let end: Int64?; var key: String? = nil }
    private var lines: [String: [Line]] = [:]
    private static let maxLines = 7
    private func nid(_ conversation: String, space: String? = nil) -> String { (space ?? AccountSpace.current.id) + "|" + conversation }

    func message(conversation: String, sender: String, text: String, groupName: String? = nil, muted: Bool,
                 messageId: String? = nil, expiresAt: Int64? = nil, lineKey: String? = nil) {
        let d = AccountSpace.current.defaults
        guard !Disguise.shared.silencesAlerts, d.object(forKey: "coura.pref.notifMessages") as? Bool ?? true, !muted,
              !(appActive && AccountSpace.current.isDisplayed && openConversation == conversation) else { return }
        let key = nid(conversation)
        let content = UNMutableNotificationContent()
        content.threadIdentifier = key
        content.sound = .default
        counts[key, default: 0] += 1
        let mode = d.string(forKey: "coura.pref.notifContent") ?? "full"
        let shownMode = ChatLock.shared.isLocked(conversation) ? "none" : mode
        var ls = lines[key] ?? []
        let line = Line(id: messageId ?? UUID().uuidString, text: groupName != nil ? "\(sender): \(text)" : text, end: expiresAt, key: lineKey)
        if let k = lineKey, let i = ls.firstIndex(where: { $0.key == k }) { ls[i] = line } else { ls.append(line) }
        if ls.count > Self.maxLines { ls.removeFirst(ls.count - Self.maxLines) }
        lines[key] = ls
        if shownMode == "none" {
            // A locked chat, or "neither name nor content": the bare line.
            content.title = String(localized: "New notification", bundle: AppLanguage.bundle)
        } else {
            content.title = groupName ?? sender
        }
        content.body = Self.body(mode: shownMode, lines: ls.map(\.text), count: counts[key] ?? ls.count)
        content.userInfo = withSpace(["conversation": conversation, "mode": shownMode, "count": counts[key] ?? ls.count,
                                      "ids": ls.map(\.id), "lines": shownMode == "full" ? ls.map(\.text) : [], "ends": ls.map { $0.end ?? -1 }])
        // Reply and Mark as read, except for a locked chat or when nothing of it shows.
        // Not for a channel: one does not reply to a channel from its notification.
        if shownMode != "none" && ChannelStore.shared.channel(conversation) == nil {
            content.categoryIdentifier = "message"
        }
        content.title += accountTag
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [conversation])
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: key, content: content, trigger: nil))
    }

    nonisolated private static func body(mode: String, lines: [String], count: Int) -> String {
        switch mode {
        case "none": return ""
        case "name_only":
            return count == 1 ? String(localized: "New message", bundle: AppLanguage.bundle)
                : String(format: String(localized: "%lld new messages", bundle: AppLanguage.bundle), count)
        default: return lines.joined(separator: "\n")
        }
    }

    // Messages gone from a conversation (deleted for everyone, deleted here): their lines leave its
    // notification, which goes once none is left (Android clearMessagesOf / expireLines).
    func forget(_ conversation: String, ids: Set<String>, space: String? = nil) {
        guard !ids.isEmpty else { return }
        rewrite(only: nid(conversation, space: space)) { id, _ in !ids.contains(id) }
    }

    // Disappearing messages past their end: their lines go, from every account's notifications.
    func expire() {
        let now = Int64(TrustedClock.now * 1000)
        rewrite(only: nil) { _, end in end == nil || end! > now }
    }

    // An account destroyed: nothing of it stays in the notification center.
    func removeAccount(_ space: String) {
        for k in lines.keys where k.hasPrefix(space + "|") { lines[k] = nil; counts[k] = nil }
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { ds in
            let ids = ds.filter { $0.request.content.userInfo["space"] as? String == space }.map(\.request.identifier)
            center.removeDeliveredNotifications(withIdentifiers: ids)
        }
        center.getPendingNotificationRequests { rs in
            center.removePendingNotificationRequests(withIdentifiers: rs.filter { $0.content.userInfo["space"] as? String == space }.map(\.identifier))
        }
    }

    // Keeps the lines that pass, posted again without a sound; a notification with none left goes.
    private func rewrite(only key: String?, keep: @escaping (String, Int64?) -> Bool) {
        for (k, ls) in lines where key == nil || k == key {
            let kept = ls.filter { keep($0.id, $0.end) }
            if kept.count != ls.count { lines[k] = kept.isEmpty ? nil : kept; if kept.isEmpty { counts[k] = nil } }
        }
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { ds in
            var gone: [String] = []
            var again: [UNNotificationRequest] = []
            for n in ds where key == nil || n.request.identifier == key {
                let info = n.request.content.userInfo
                guard let ids = info["ids"] as? [String] else { continue }
                let ends = (info["ends"] as? [NSNumber])?.map(\.int64Value) ?? Array(repeating: -1, count: ids.count)
                let texts = info["lines"] as? [String] ?? []
                let keepIdx = ids.indices.filter { i in keep(ids[i], i < ends.count && ends[i] >= 0 ? ends[i] : nil) }
                if keepIdx.count == ids.count { continue }
                if keepIdx.isEmpty { gone.append(n.request.identifier); continue }
                guard let content = n.request.content.mutableCopy() as? UNMutableNotificationContent else { continue }
                let mode = info["mode"] as? String ?? "full"
                let keptTexts = keepIdx.compactMap { $0 < texts.count ? texts[$0] : nil }
                content.body = Self.body(mode: mode, lines: keptTexts, count: keepIdx.count)
                var newInfo = info
                newInfo["ids"] = keepIdx.map { ids[$0] }
                newInfo["ends"] = keepIdx.map { $0 < ends.count ? ends[$0] : -1 }
                newInfo["lines"] = keptTexts
                newInfo["count"] = keepIdx.count
                content.userInfo = newInfo
                content.sound = nil
                again.append(UNNotificationRequest(identifier: n.request.identifier, content: content, trigger: nil))
            }
            center.removeDeliveredNotifications(withIdentifiers: gone)
            for r in again { center.add(r) }
        }
    }

    // A call nobody answered (Android notif_call_missed), with Call back.
    func missedCall(peer: String, name: String, video: Bool) {
        guard !Disguise.shared.silencesAlerts, AccountSpace.current.defaults.object(forKey: "coura.pref.notifCalls") as? Bool ?? true, !ChatLock.shared.isLocked(peer) else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Missed call", bundle: AppLanguage.bundle)
        content.body = name
        content.sound = .default
        content.categoryIdentifier = "missed"
        content.userInfo = withSpace(["conversation": peer, "callType": video ? "video" : "audio"])
        content.title += accountTag
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "missed-" + peer, content: content, trigger: nil))
    }

    // Privacy → Ask for my approval: someone used my QR code or link (Android link_request_notif_body,
    // shown even with message notifications off). Its tap opens COURA, where the request waits.
    func linkRequest(name: String) {
        guard !Disguise.shared.silencesAlerts else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Connection request", bundle: AppLanguage.bundle) + accountTag
        let who = name.isEmpty ? String(localized: "Link contact", bundle: AppLanguage.bundle) : name
        content.body = AccountSpace.current.defaults.string(forKey: "coura.pref.notifContent") == "none" ? ""
            : String(format: String(localized: "“%@” wants to connect with you", bundle: AppLanguage.bundle), who)
        content.sound = .default
        content.userInfo = withSpace([:])
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "linkreq-" + UUID().uuidString, content: content, trigger: nil))
    }

    // A notice about a group for its administrator while COURA is closed (Android
    // onGroupAddRejectedUnseen): titled with the group, its tap opens it.
    func groupNotice(_ gid: String, group name: String, text: String) {
        guard !Disguise.shared.silencesAlerts, AccountSpace.current.defaults.object(forKey: "coura.pref.notifMessages") as? Bool ?? true else { return }
        let content = UNMutableNotificationContent()
        content.title = name + accountTag
        content.body = AccountSpace.current.defaults.string(forKey: "coura.pref.notifContent") == "none" ? "" : text
        content.sound = .default
        content.userInfo = withSpace(["conversation": gid])
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "refused-" + gid, content: content, trigger: nil))
    }

    // A group call ringing (Android notif_group_call_incoming); its tap opens the group, where
    // Join and Decline are. A locked group never gets here.
    func groupCall(_ gid: String, name: String, video: Bool) {
        guard !Disguise.shared.silencesAlerts, AccountSpace.current.defaults.object(forKey: "coura.pref.notifCalls") as? Bool ?? true else { return }
        let content = UNMutableNotificationContent()
        content.title = video ? String(localized: "Incoming group video call", bundle: AppLanguage.bundle)
            : String(localized: "Incoming group call", bundle: AppLanguage.bundle)
        content.body = AccountSpace.current.defaults.string(forKey: "coura.pref.notifContent") == "none" ? "" : name
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.categoryIdentifier = "gcall"
        content.userInfo = withSpace(["conversation": gid, "callType": video ? "video" : "audio", "groupName": name])
        content.title += accountTag
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "gcall-" + gid, content: content, trigger: nil))
    }

    func cancelGroupCall(_ gid: String) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["gcall-" + gid])
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["gcall-" + gid])
    }

    // A locked chat's call: the bare line only (Android showLockedNotification).
    func lockedNotice(_ id: String) {
        guard !Disguise.shared.silencesAlerts, AccountSpace.current.defaults.object(forKey: "coura.pref.notifCalls") as? Bool ?? true else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "New notification", bundle: AppLanguage.bundle) + accountTag
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "locked-" + id, content: content, trigger: nil))
    }

    // A call for the account not on screen (Android rings for every account): its tap shows that
    // account, whose call screen then takes the call.
    func incomingCallOther(peer: String, name: String, video: Bool) {
        guard !Disguise.shared.silencesAlerts, AccountSpace.current.defaults.object(forKey: "coura.pref.notifCalls") as? Bool ?? true else { return }
        let content = UNMutableNotificationContent()
        content.title = (video ? String(localized: "Incoming video call", bundle: AppLanguage.bundle)
            : String(localized: "Incoming voice call", bundle: AppLanguage.bundle)) + accountTag
        content.body = AccountSpace.current.defaults.string(forKey: "coura.pref.notifContent") == "none" ? "" : name
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.userInfo = withSpace(["conversation": peer, "call": true])
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "call-" + peer, content: content, trigger: nil))
    }

    // Shown as a banner while COURA is open too (another conversation than the one on screen).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // UI tests: no banner over the screen (it covered the header buttons the tests tap), the
        // notification still goes to the list.
        if ProcessInfo.processInfo.arguments.contains("-uitestReset") { completionHandler([.list]); return }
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
        let spaceId = info["space"] as? String
        let isCall = info["call"] != nil
        let groupName = info["groupName"] as? String ?? ""
        Task { @MainActor in
            guard let conv else { completionHandler(); return }
            let s = Accounts.shared.session(spaceId ?? Accounts.shared.shown.id)
            switch action {
            case "read": s.space.run { self.markRead(conv, s) }
            case "reply": if let t = typed { await s.space.perform { await self.reply(conv, text: t, s) } }
            case "gdecline": s.space.run { GroupCallEngine.shared.dismissBanner(conv) }; self.cancelGroupCall(conv)
            case "gjoin":
                if s.id != Accounts.shared.shown.id { Accounts.shared.switchTo(s.id); try? await Task.sleep(nanoseconds: 400_000_000) }
                GroupCallEngine.shared.join(conv, type: callType, title: groupName)
            default:
                // Another account's notification: that account first.
                if s.id != Accounts.shared.shown.id { Accounts.shared.switchTo(s.id); try? await Task.sleep(nanoseconds: 400_000_000) }
                if action == "callback" { CallSession.shared.start(peer: conv, type: callType) }
                else if !isCall { CallLinkSignals.shared.openChat = conv }
            }
            completionHandler()
        }
    }

    private func markRead(_ conv: String, _ s: AccountSession) {
        if conv.hasPrefix("GRP-") { s.groups.markRead(conv) }
        else if ChannelStore.shared.channel(conv) != nil { ChannelStore.shared.markRead(conv) }
        else { s.chats.markRead(conv) }
        clear(conv)
    }

    // A reply typed in the notification: sent like one typed in the conversation.
    private func reply(_ conv: String, text: String, _ s: AccountSession) async {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = s.account, groups = s.groups, chats = s.chats
        guard !t.isEmpty, let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        let mid = UUID().uuidString.lowercased(), ts = Int64(TrustedClock.now * 1000)
        markRead(conv, s)
        if conv.hasPrefix("GRP-"), let g = groups.group(conv) {
            groups.add(.init(id: mid, senderId: id, text: t, ts: ts, sent: true, status: "sending", expiresAt: g.ttl.map { ts + $0 * 1000 }), group: conv)
            let ok = await GroupMessenger.sendText(t, groupId: conv, members: g.members, messageId: mid, ts: ts,
                                                   me: GroupMessenger.Identity(id: id, pubkeyHex: pub, privkey: sk, store: account.store),
                                                   relays: RelayPool(), ttl: g.ttl)
            groups.setStatus(ok ? "sent" : "error", message: mid, group: conv)
        } else {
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
    func clear(_ conversation: String, space: String? = nil) {
        let key = nid(conversation, space: space)
        counts[key] = nil
        lines[key] = nil
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [conversation, key])
    }
}
