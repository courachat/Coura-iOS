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
    var status: String     // sending, sent, failed; received
    // On the creator's side: the member this message is with.
    var member: String? = nil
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
    static func save(_ id: String, _ l: [ChannelDm]) {
        if let d = try? JSONEncoder().encode(l) { AccountSpace.current.defaults.set(d, forKey: key(id)) }
        NotificationCenter.default.post(name: .channelDmsChanged, object: id)
    }
    static func add(_ id: String, _ dm: ChannelDm) {
        var l = list(id)
        guard !l.contains(where: { $0.id == dm.id }) else { return }
        l.append(dm); l.sort { $0.ts < $1.ts }
        save(id, l)
    }

    private static func inboxTag(_ tagKey: Data, epoch: UInt64) -> String {
        var data = Data("COURA-CHANNEL-INBOX-V1".utf8)
        withUnsafeBytes(of: epoch.bigEndian) { data.append(contentsOf: $0) }
        return HMACHex.of(key: tagKey, data: data)
    }

    // Member → creator: wrapped with the pseudonym and the hybrid key, sealed to the channel from a
    // throwaway key, under the week's inbox tag.
    // files: file references (type, url, key, name, mime, size) sent with the message (§5.8).
    static func send(_ id: String, text: String, files: [[String: Any]] = []) async -> Bool {
        guard let c = ChannelStore.shared.channel(id), c.joinState == "member",
              let pq = AccountSpace.current.defaults.data(forKey: "coura.channelPq." + id),
              let key = c.keys.max(by: { $0.g < $1.g }), let ck = try? couraChannelContentKeys(contentKey: key.key) else { return false }
        let body = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4000))
        let t = UInt64(ChannelEngine.now())
        var item: [String: Any] = ["t": "dm"]
        if !body.isEmpty || files.isEmpty { item["text"] = body }
        if !files.isEmpty { item["files"] = files }
        let names = files.compactMap { $0["name"] as? String }.joined(separator: ", ")
        let shown = files.isEmpty ? body : (["📎 " + names] + (body.isEmpty ? [] : [body])).joined(separator: "\n")
        guard let w = try? couraChannelWrap(signingSk: c.memberSk, content: jsonString(item), createdAt: t, publishedAt: t,
                                            convKey: pq, tag: "dm", expiration: nil, kemCt: nil, staffTagKey: nil, powBits: 0) else { return false }
        add(id, ChannelDm(id: w.inner.id, text: shown, fromCreator: false, ts: Int64(t), status: "sending"))
        let throwaway = couraChannelRandomKeypair()
        let envelope = jsonString(["m": c.memberPk, "w": Publisher.eventJson(w.outer)])
        guard let sealed = try? couraNip44Encrypt(plaintext: envelope, senderPrivkeyHex: throwaway.secret.map { String(format: "%02x", $0) }.joined(),
                                                  recipientPubkeyHex: id),
              let ev = try? couraSignEvent(pubkeyHex: throwaway.publicHex, createdAt: t, kind: 1059,
                                           tags: [["h", inboxTag(ck.tagKey, epoch: couraChannelEpoch(timeSecs: t))], ["expiration", String(t + UInt64(ChannelEngine.metaTtl))]],
                                           content: sealed, privkey: throwaway.secret) else { setStatus(id, w.inner.id, "failed"); return false }
        let ok = await RelayPool(relays: c.relays.isEmpty ? RelayPool.defaultRelays : c.relays).publish(Publisher.eventJson(ev)) > 0
        setStatus(id, w.inner.id, ok ? "sent" : "failed")
        return ok
    }

    static func setStatus(_ id: String, _ dm: String, _ status: String) {
        var l = list(id)
        if let i = l.firstIndex(where: { $0.id == dm }) { l[i].status = status; save(id, l) }
    }
}

enum HMACHex {
    static func of(key: Data, data: Data) -> String {
        HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)).map { String(format: "%02x", $0) }.joined()
    }
}

extension Notification.Name { static let channelDmsChanged = Notification.Name("coura.channelDmsChanged") }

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
                        Text(c.name).font(roboto(17, .bold)).foregroundStyle(Palette.textWhite).lineLimit(1)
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
            .padding(.horizontal, 4).padding(.vertical, 4)
            .background(Palette.bgDark2.ignoresSafeArea(edges: .top))
            Divider().overlay(Palette.border)
            ScrollView {
                VStack(spacing: 6) {
                    Text(LocalizedStringKey(isChannelDm ? "The channel's creator only sees your pseudonym for this channel, never your ID." : "The team only sees your pseudonym for this channel, never your ID."))
                        .font(roboto(13)).foregroundStyle(.white).multilineTextAlignment(.center)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Palette.appAccent.opacity(0.25)))
                        .padding(.horizontal, 32).padding(.vertical, 8)
                    if state == "failed" {
                        Text("Can't reach the team right now. Check your connection and try again.").font(roboto(14))
                            .foregroundStyle(Palette.textMuted).multilineTextAlignment(.center).padding(24)
                    }
                    ForEach(dms) { d in
                        HStack {
                            if !d.fromCreator { Spacer(minLength: 60) }
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(d.text).font(roboto(16)).foregroundStyle(d.fromCreator ? Palette.textWhite : .white)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                HStack(spacing: 4) {
                                    Text(formatTimestamp(d.ts * 1000)).font(roboto(11))
                                    if !d.fromCreator { Tick(status: d.status == "failed" ? "error" : d.status == "sending" ? "sending" : "sent") }
                                }
                                .foregroundStyle((d.fromCreator ? Palette.textWhite : .white).opacity(0.6))
                            }
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 12).fill(d.fromCreator ? Palette.bubbleReceived : Palette.bubbleSent))
                            .fixedSize(horizontal: false, vertical: true)
                            if d.fromCreator { Spacer(minLength: 60) }
                        }
                        .padding(.horizontal, 12)
                    }
                }
            }
            .background(ChatBackground().ignoresSafeArea())
            if state == "loading" { ProgressView().tint(Palette.accentBlue).padding(8) }
            // The creator stopped taking subscribers' messages: closed, as on Android.
            if isChannelDm && channel?.allowDm == false {
                Text("Private messages are closed.").font(roboto(13)).foregroundStyle(Palette.textMuted)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(14).background(Palette.bgDark2)
            } else {
                InputBar(text: $draft, onSend: send)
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
        if let prefill, draft.isEmpty { draft = prefill }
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

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let id = resolved else { return }
        draft = ""
        Task {
            if !(await ChannelDms.send(id, text: text)) {
                Toast.shared.show(String(localized: "Can't reach the team right now. Check your connection and try again.", bundle: AppLanguage.bundle))
            }
            dms = ChannelDms.list(id)
        }
    }
}
