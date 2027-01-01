import SwiftUI
import CryptoKit

// Private messages with a channel's creator (CHANNELS.md §5.8) and the official COURA channel
// (Android OfficialChannel / TeamChatScreen): "Write to the team" joins the official channel in the
// background and writes to its creator, who only sees this channel's pseudonym.
struct ChannelDm: Codable, Identifiable, Equatable {
    let id: String
    var text: String
    let fromCreator: Bool
    let ts: Int64
    var status: String     // sending, sent, delivered, seen, failed (mine); received
    // On the creator's side: the member this message is with.
    var member: String? = nil
    // One file per message (§5.8), voice messages too.
    var files: [Attachment]? = nil
    // The message this one answers (its id).
    var replyTo: String? = nil
    var editedAt: Int64? = nil
    // Deleted (here, or by its author before it arrived): kept empty so a sync does not bring it back.
    var deleted: Bool? = nil
    // Deleted for everyone by its author, shown as a trace (Chats → Keep a trace).
    var trace: Bool? = nil
    // A neutral line ("You pinned a message").
    var isSystem: Bool? = nil
    // Received: shown on screen; its receipts sent.
    var read: Bool? = nil
    var ackedRecv: Bool? = nil
    var ackedSeen: Bool? = nil
    // When it arrived here (ms): the edit window is also counted from it.
    var receivedAt: Int64? = nil
}

enum OfficialChannel {
    static let link = "https://link.courachat.org/channel#Ack-vS86PeALlOM52RUdTDcRm6EVIGBMq4DJZnJZ8qPQnJSX9za8lJFg4ktRH8NdVew4W5benyandd8lYiaf3y8AAAAAAAAAAA5Db3VyYSBPZmZpY2lhbCDHjsg4G4y0YnHby3EDK0WttfWxuP2F6SqWFWpIqEJlqg"
    static var channelId: String? { (try? couraChannelLinkParse(linkOrToken: link))?.channelPkHex }
}

@MainActor
enum ChannelDms {
    private static func key(_ id: String) -> String { "coura.channelDms." + id }
    static func list(_ id: String) -> [ChannelDm] {
        guard let d = AccountSpace.current.defaults.data(forKey: key(id)) else { return [] }
        return (try? JSONDecoder().decode([ChannelDm].self, from: d)) ?? []
    }
    // Private messages not read yet on my side (Android channelDmUnread): a member's for the creator,
    // the creator's for a member.
    // Kept until this channel's private messages change: the chats list asks for it at every redraw,
    // and reading them means opening sealed data.
    private static var unreadCache: [String: Int] = [:]
    static func unread(_ id: String) -> Int {
        let k = AccountSpace.current.id + "|" + id
        if let n = unreadCache[k] { return n }
        let creator = ChannelCreator.isMine(id)
        let n = list(id).filter { $0.read == false && $0.isSystem != true && $0.deleted != true && $0.fromCreator != creator }.count
        unreadCache[k] = n
        return n
    }
    static func save(_ id: String, _ l: [ChannelDm]) {
        unreadCache[AccountSpace.current.id + "|" + id] = nil
        if let d = try? JSONEncoder().encode(l) { AccountSpace.current.defaults.set(d, forKey: key(id)) }
        NotificationCenter.default.post(name: .channelDmsChanged, object: id)
    }
    static func forget(_ id: String) {
        unreadCache[AccountSpace.current.id + "|" + id] = nil
        AccountSpace.current.defaults.removeObject(forKey: key(id))
    }
    static func add(_ id: String, _ dm: ChannelDm) {
        var l = list(id)
        guard !l.contains(where: { $0.id == dm.id }) else { return }
        l.append(dm); l.sort { $0.ts < $1.ts }
        save(id, l)
    }


    // Member → creator: wrapped with the pseudonym and the hybrid key, sealed to the channel from a
    // throwaway key, under the week's inbox tag.
    // files: file references (type, url, key, name, mime, size) sent with the message (§5.8).
    static func send(_ id: String, text: String, files: [[String: Any]] = []) async -> Bool {
        guard let c = ChannelStore.shared.channel(id), c.joinState == "member" else { return false }
        let body = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4000))
        let t = UInt64(ChannelEngine.now())
        var item: [String: Any] = ["t": "dm"]
        if !body.isEmpty || files.isEmpty { item["text"] = body }
        if !files.isEmpty { item["files"] = files }
        let local = "local-" + UUID().uuidString.lowercased()
        var dm = ChannelDm(id: local, text: body, fromCreator: false, ts: Int64(t), status: "sending")
        dm.files = files.compactMap(ChannelEngine.attachment).nilIfEmpty
        dm.read = true
        add(id, dm)
        guard let r = await ChannelDmKit.publish(id, member: c.memberPk, item: item, t: t), r.1 else { setStatus(id, local, "failed"); return false }
        replace(id, local) { d in
            var n = ChannelDm(id: r.0, text: d.text, fromCreator: false, ts: d.ts, status: "sent")
            n.files = d.files; n.read = true
            return n
        }
        return true
    }

    static func setStatus(_ id: String, _ dm: String, _ status: String) {
        var l = list(id)
        if let i = l.firstIndex(where: { $0.id == dm }) { l[i].status = status; save(id, l) }
    }

    static func update(_ id: String, _ dm: String, _ change: (inout ChannelDm) -> Void) {
        var l = list(id)
        guard let i = l.firstIndex(where: { $0.id == dm }) else { return }
        change(&l[i])
        save(id, l)
    }

    // The local copy becomes the sent one in one write (never shown twice or missing).
    static func replace(_ id: String, _ dm: String, _ make: (ChannelDm) -> ChannelDm) {
        var l = list(id)
        guard let i = l.firstIndex(where: { $0.id == dm }) else { return }
        let n = make(l[i])
        l.remove(at: i)
        if !l.contains(where: { $0.id == n.id }) { l.append(n); l.sort { $0.ts < $1.ts } }
        save(id, l)
    }
}

enum HMACHex {
    static func of(key: Data, data: Data) -> String {
        HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)).map { String(format: "%02x", $0) }.joined()
    }
}

extension Notification.Name {
    static let channelDmsChanged = Notification.Name("coura.channelDmsChanged")
    // A link conversation just got established (Android LinkHandshakeManager.established).
    static let linkEstablished = Notification.Name("coura.linkEstablished")
}

// "Write to the team" (Android TeamChatScreen): the official channel joined in the background, then
// the private conversation with its creator.
struct TeamChatView: View {
    var channelId: String? = nil
    // Text already in the field when it opens (a certification request, Android teamChatDraft).
    var prefill: String? = nil
    @EnvironmentObject var account: Account
    @Environment(\.dismiss) private var dismiss
    @State private var resolved: String?
    @State private var dms: [ChannelDm] = []
    @State private var draft = ""
    @State private var state = "loading"   // loading / ready / failed
    @State private var menu = false
    @State private var confirmClear = false
    // A channel's private conversation (not the team's): its name, "Private conversation" under it.
    private var isChannelDm: Bool { channelId != nil && channelId != OfficialChannel.channelId }
    private var channel: ChannelRec? { resolved.flatMap { ChannelStore.shared.channel($0) } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                if channelId != nil, let c = channel {
                    ChannelAvatarView(channel: c, name: c.name, size: 40).padding(.trailing, 10)
                    VStack(alignment: .leading, spacing: 0) {
                        // With the certified badge, as in the channel (Android ChannelTitle).
                        ChannelTitle(id: c.id, name: c.name)
                        Text("Private conversation").font(roboto(13)).foregroundStyle(Palette.textMuted)
                    }
                } else {
                    Text(channelId == nil ? "Write to the team" : (channel?.name ?? ""))
                        .font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite)
                }
                Spacer()
                if resolved != nil {
                    Button { menu = true } label: {
                        Image(systemName: "ellipsis").rotationEffect(.degrees(90)).font(.system(size: 20, weight: .medium))
                            .foregroundStyle(Palette.textWhite).frame(width: 44, height: 48)
                    }
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 10)
            .background(Palette.bgDark2.ignoresSafeArea(edges: .top))
            // Who sees what, at the top (Android's line in place of the empty-conversation text).
            Text(LocalizedStringKey(isChannelDm ? "The channel's creator only sees your pseudonym for this channel, never your ID." : "The team only sees your pseudonym for this channel, never your ID."))
                // Android DmIntroLine: a quiet centered note.
                .font(roboto(12.5)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center).lineSpacing(2)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 10).fill(Palette.bgDark2.opacity(0.85)))
                .padding(.horizontal, 32).padding(.vertical, 6)
                .frame(maxWidth: .infinity)
            if state == "failed" {
                Text("Can't reach the team right now. Check your connection and try again.").font(roboto(14))
                    .foregroundStyle(Palette.textMuted).multilineTextAlignment(.center).padding(24)
                Spacer()
            } else if let id = resolved, let c = channel {
                // The creator stopped taking subscribers' messages: closed, as on Android.
                ChannelDmChat(channelId: id, member: c.memberPk, closed: isChannelDm && c.allowDm == false, prefill: prefill)
            } else {
                Spacer()
                ProgressView().tint(Palette.accentBlue).padding(8)
                Spacer()
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .overlay {
            if menu {
                DropdownMenuView(items: [("clear", "Delete the conversation")], danger: [], onClose: { menu = false }) { _ in
                    menu = false; confirmClear = true
                }
            }
            if confirmClear {
                DeleteConfirmDialog(title: "Delete this chat?", message: "Messages are erased from this device only.",
                                    confirmLabel: "Delete", onCancel: { confirmClear = false }) {
                    confirmClear = false
                    if let id = resolved { ChannelDms.save(id, []); dms = [] }
                    dismiss()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .channelDmsChanged)) { n in
            if let id = n.object as? String, id == resolved { dms = ChannelDms.list(id) }
        }
        .task { await setUp() }
    }

    private func setUp() async {
        if let channelId { resolved = channelId; dms = ChannelDms.list(channelId); state = "ready"; await ChannelEngine.sync(channelId); return }
        guard let id = OfficialChannel.channelId, let sk = account.privateKey() else { state = "failed"; return }
        if ChannelStore.shared.channel(id) == nil {
            if await ChannelEngine.join(OfficialChannel.link, accountSk: sk) != nil { state = "failed"; return }
        }
        resolved = id
        dms = ChannelDms.list(id)
        state = "ready"
        await ChannelEngine.sync(id)
        dms = ChannelDms.list(id)
    }
}

extension Array {
    var nilIfEmpty: [Element]? { isEmpty ? nil : self }
}
