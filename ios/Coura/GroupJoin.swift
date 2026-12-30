import SwiftUI

// Group invitation links, as Android's GroupManager (generatePrivateGroupInviteLink,
// decodeInviteCode, joinGroupDirectly, sendJoinRequest, acceptJoinRequest): "join/<code>", the code
// being "<inviter>|<group>|<1 if approval>|<anchor>|<created ms>" in URL-safe base64. The anchor
// (24 h) carries the preview: name, member count, creation date, administrator. Without approval
// the administrator's app adds whoever asks; with it, the administrator accepts or declines.
struct DecodedGroupJoin {
    let inviter: String
    let groupId: String
    let requiresApproval: Bool
    let anchorId: String?
    let createdAt: Int64
    var isExpired: Bool { createdAt > 0 && Int64(TrustedClock.now * 1000) - createdAt > 86_400_000 }

    init?(_ raw: String) {
        let code = (CouraLink.strip(raw, type: "join") ?? raw).trimmingCharacters(in: .whitespacesAndNewlines)
        var b64 = code.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64), let text = String(data: data, encoding: .utf8) else { return nil }
        let p = text.components(separatedBy: "|")
        guard p.count >= 2, !p[0].isEmpty, !p[1].isEmpty else { return nil }
        inviter = p[0].uppercased()
        groupId = p[1]
        requiresApproval = p.count > 2 && p[2] == "1"
        anchorId = p.count > 3 && !p[3].isEmpty ? p[3] : nil
        createdAt = p.count > 4 ? Int64(p[4]) ?? 0 : 0
    }

    static func code(inviter: String, groupId: String, approval: Bool, anchor: String?, createdAt: Int64) -> String {
        let raw = "\(inviter)|\(groupId)|\(approval ? "1" : "0")|\(anchor ?? "")|\(createdAt)"
        return Data(raw.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

@MainActor
final class GroupJoin: ObservableObject {
    // This account's own (AccountSpace).
    static var shared: GroupJoin { AccountSpace.current.object(GroupJoin.self) { GroupJoin() } }
    let space = AccountSpace.current
    struct Preview { let decoded: DecodedGroupJoin; let name: String; let memberCount: Int; let adminId: String }
    @Published var preview: Preview?
    @Published var waiting: (host: String, groupId: String)?
    @Published var incoming: (from: String, groupId: String)?
    // Set by the session: the groups, and who I am.
    weak var groups: GroupStore?
    var account: Account?
    private let pendingKey = "coura.groupJoin.pending"

    // Groups I asked to join: their info is taken whatever Privacy → Groups says.
    var pending: Set<String> { Set(space.defaults.stringArray(forKey: pendingKey) ?? []) }
    func donePending(_ gid: String) { space.defaults.set(Array(pending.subtracting([gid])), forKey: pendingKey) }
    private func addPending(_ gid: String) { space.defaults.set(Array(pending.union([gid])), forKey: pendingKey) }

    func open(_ raw: String) {
        guard let d = DecodedGroupJoin(raw) else { Toast.shared.show("Invalid invitation link"); return }
        let me = account?.couraId ?? ""
        if d.inviter == me { Toast.shared.show("This is your own link"); return }
        if let g = groups?.group(d.groupId), g.members.contains(me), g.removedMe != true {
            CallLinkSignals.shared.openChat = d.groupId; return
        }
        if d.isExpired { Toast.shared.show("⚠ This invitation link has expired"); return }
        Task {
            var name = d.groupId, count = 1, admin = d.inviter
            if let anchor = d.anchorId {
                let events = await RelayPool().query(["ids": [anchor], "kinds": [CallLinks.kindAnchor]])
                if let content = events.first?["content"] as? String,
                   let o = try? JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any] {
                    if let n = o["name"] as? String, !n.isEmpty { name = n }
                    count = (o["memberCount"] as? NSNumber)?.intValue ?? 1
                    if let a = o["adminId"] as? String, !a.isEmpty { admin = a }
                }
            }
            preview = Preview(decoded: d, name: name, memberCount: count, adminId: admin)
        }
    }

    // "Join" on the preview.
    func join(_ p: Preview) {
        preview = nil
        guard let me = account?.couraId, let groups else { return }
        let d = p.decoded
        addPending(d.groupId)
        if d.requiresApproval {
            waiting = (d.inviter, d.groupId)
        } else if groups.group(d.groupId) == nil {
            // A placeholder until the group's info arrives (Android joinGroupDirectly).
            groups.upsert(id: d.groupId, name: p.name, adminId: d.inviter, members: [me, d.inviter], description: "")
            CallLinkSignals.shared.openChat = d.groupId
        }
        Task { await send(d.inviter, ["type": "group-join-request", "groupId": d.groupId, "requiresApproval": d.requiresApproval]) }
    }

    func cancelWaiting() {
        guard let w = waiting else { return }
        waiting = nil
        donePending(w.groupId)
        Task { await send(w.host, ["type": "group-join-cancel", "groupId": w.groupId]) }
    }

    // Requests, answers and cancellations (handleIncomingJoinSignal).
    func handle(_ type: String, from: String, payload: [String: Any]) {
        guard let gid = payload["groupId"] as? String, !gid.isEmpty else { return }
        let ts = (payload["ts"] as? NSNumber)?.int64Value ?? Int64(TrustedClock.now * 1000)
        let tooOld = Int64(TrustedClock.now * 1000) - ts > 30_000
        let me = account?.couraId ?? ""
        switch type {
        case "group-join-request":
            guard !tooOld, let g = groups?.group(gid), g.isAdmin(me) else { return }
            if payload["requiresApproval"] as? Bool == true { incoming = (from, gid) } else { accept(from, gid) }
        case "group-join-approved":
            if waiting?.groupId == gid { waiting = nil }
        case "group-join-denied":
            guard !tooOld, waiting?.groupId == gid else { return }
            waiting = nil
            donePending(gid)
            Toast.shared.show("⚠ Request declined by the admin")
        case "group-join-cancel":
            if incoming?.groupId == gid && incoming?.from == from { incoming = nil }
        default: break
        }
    }

    // The newcomer gets the group with its whole list and my key; the others a "joined" line.
    func accept(_ from: String, _ gid: String) {
        if incoming?.groupId == gid && incoming?.from == from { incoming = nil }
        guard let groups, let g = groups.group(gid), let account, let id = account.couraId, let pub = account.pubkeyHex,
              let sk = account.privateKey(), g.isAdmin(id) else { return }
        let me = GroupMessenger.Identity(id: id, pubkeyHex: pub, privkey: sk, store: account.store)
        if !g.members.contains(from) {
            groups.addMembers([from], group: gid)
            Task {
                await GroupMessenger.addMembers([from], groupId: gid, name: g.name, adminId: g.adminId, existing: g.members,
                                                description: g.description, me: me, relays: RelayPool())
            }
        }
        Task { await send(from, ["type": "group-join-approved", "groupId": gid]) }
    }

    func decline(_ from: String, _ gid: String) {
        incoming = nil
        Task { await send(from, ["type": "group-join-denied", "groupId": gid]) }
    }

    private func send(_ to: String, _ body: [String: Any]) async {
        guard let account, let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        var p = body
        p["from"] = id; p["to"] = to
        p["ts"] = Int64(TrustedClock.now * 1000); p["id"] = UUID().uuidString.lowercased()
        _ = try? await Messenger.sendPayload(p, to: to, myPubkeyHex: pub, privkey: sk, relays: RelayPool())
    }
}

// The join dialogs: the group's preview, waiting for the administrator, a request to accept.
struct GroupJoinOverlays: View {
    @ObservedObject var join = GroupJoin.shared
    @EnvironmentObject var chats: ChatStore
    var body: some View {
        ZStack {
            if let p = join.preview {
                MaterialAlert(title: LocalizedStringKey(p.name), confirm: "Join", titleSize: 18, onDismiss: { join.preview = nil },
                              onConfirm: { join.join(p) }) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(localized: "Created by \(chats.conversation(p.adminId)?.name ?? p.adminId)", bundle: AppLanguage.bundle))
                        Text(p.memberCount == 1 ? String(localized: "1 member", bundle: AppLanguage.bundle)
                             : String(localized: "\(p.memberCount) members", bundle: AppLanguage.bundle))
                    }
                    .font(roboto(13)).foregroundStyle(Palette.textMuted)
                }
            }
            if join.waiting != nil {
                MaterialAlert(title: "Waiting for approval…", titleSize: 15, onDismiss: { join.cancelWaiting() }) {
                    ProgressView().tint(Palette.appAccent).frame(maxWidth: .infinity)
                }
            }
            if let r = join.incoming {
                MaterialAlert(title: LocalizedStringKey(chats.conversation(r.from)?.name ?? r.from), confirm: "Accept", dismiss: "Decline",
                              titleSize: 15, onDismiss: { join.decline(r.from, r.groupId) }, onConfirm: { join.accept(r.from, r.groupId) }) {
                    Text("wants to join your group").font(roboto(13)).foregroundStyle(Palette.textMuted)
                }
            }
        }
    }
}

// Group info → "Invite via link or QR code" (Android's invite dialog): the QR code, the link, and
// whether the administrator approves each newcomer. A new code (new 24 h anchor) at each change.
struct GroupInviteSheet: View {
    let groupId: String
    let onClose: () -> Void
    @EnvironmentObject var groups: GroupStore
    @EnvironmentObject var account: Account
    @State private var approval = false
    @State private var link: String?
    @State private var shareItems: [Any]?

    var body: some View {
        ZStack {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture(perform: onClose)
            ScrollView {
                VStack(spacing: 0) {
                    Text("Invite to the group").font(roboto(17, .bold)).foregroundStyle(Palette.textWhite)
                    // "… to join <the group> — valid for 24h", its name in bold (Android).
                    (Text("Share this link or QR code to invite people to join") + Text(" ")
                        + Text(groups.group(groupId)?.name ?? "").foregroundColor(Palette.textWhite).bold()
                        + Text(" — ") + Text("valid for 24h"))
                        .font(roboto(12)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center).padding(.top, 6)
                    QrBox(link: link).scaleEffect(0.9).padding(.top, 4)
                    HStack(spacing: 10) {
                        // The QR as an image in Photos (Android: saved to the gallery).
                        Button { if let link, let img = renderQr(link) { PhotoSaver.save(img) } } label: {
                            Label("Download", systemImage: "arrow.down.to.line").font(roboto(13)).foregroundStyle(Palette.textWhite)
                                .padding(.horizontal, 14).frame(height: 36)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Palette.surfaceBg2))
                        }
                        .disabled(link == nil)
                        Button { if let link, let img = renderQr(link) { shareItems = [img] } } label: {
                            Label("Share QR", systemImage: "square.and.arrow.up").font(roboto(13)).foregroundStyle(Palette.textWhite)
                                .padding(.horizontal, 14).frame(height: 36)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Palette.surfaceBg2))
                        }
                        .disabled(link == nil)
                    }
                    HStack {
                        Text("Require admin approval").font(roboto(14)).foregroundStyle(Palette.textWhite)
                        Spacer()
                        CouraSwitch(isOn: $approval)
                    }
                    .padding(.top, 16)
                    HStack(spacing: 8) {
                        Text(link ?? String(localized: "Loading…", bundle: AppLanguage.bundle)).font(roboto(11)).foregroundStyle(Palette.textMuted)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button {
                            if let link { UIPasteboard.general.string = link; Toast.shared.show("Link copied!") }
                        } label: {
                            Text("Copy").font(roboto(13, .semibold)).foregroundStyle(.white).padding(.horizontal, 12).frame(height: 30)
                                .background(RoundedRectangle(cornerRadius: 8).fill(Palette.accentBlue))
                        }
                        .disabled(link == nil)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Palette.surfaceBg))
                    .padding(.top, 12)
                    Button { if let link { shareItems = [link] } } label: {
                        Text("Share link").font(roboto(14, .semibold)).foregroundStyle(Palette.textWhite)
                            .frame(maxWidth: .infinity).frame(height: 44)
                            .background(RoundedRectangle(cornerRadius: 12).stroke(Palette.border, lineWidth: 1))
                    }
                    .disabled(link == nil)
                    .padding(.top, 10)
                    Button(action: onClose) {
                        Text("Close").font(roboto(14)).foregroundStyle(Palette.textMuted).frame(maxWidth: .infinity).frame(height: 40)
                    }
                    .padding(.top, 4)
                }
                .padding(20)
                .background(RoundedRectangle(cornerRadius: 20).fill(Palette.bgDark2))
                .padding(.horizontal, 20).padding(.vertical, 40)
            }
        }
        .task(id: approval) { await makeLink() }
        .sheet(isPresented: Binding(get: { shareItems != nil }, set: { if !$0 { shareItems = nil } })) {
            ActivityView(items: shareItems ?? []).presentationDetents([.medium, .large])
        }
    }

    private func makeLink() async {
        link = nil
        guard let g = groups.group(groupId) else { return }
        let l = await Self.inviteLink(g, approval: approval, account: account)
        guard !Task.isCancelled else { return }
        link = l
    }

    // A group's invitation link (Android generatePrivateGroupInviteLink). It carries the preview
    // only once its anchor is published: shared only after that.
    static func inviteLink(_ g: GroupStore.Group, approval: Bool, account: Account) async -> String? {
        guard let me = account.couraId else { return nil }
        let createdAt = Int64(TrustedClock.now * 1000)
        let content = jsonString(["name": g.name, "memberCount": g.members.count, "createdAt": g.createdAt ?? 0, "adminId": g.adminId])
        var anchor = await CallLinks.publishAnchor(account: account, content: content)
        if anchor == nil {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            anchor = await CallLinks.publishAnchor(account: account, content: content)
        }
        let code = DecodedGroupJoin.code(inviter: me, groupId: g.id, approval: approval, anchor: anchor, createdAt: createdAt)
        return "https://link.courachat.org/join/" + code
    }
}

// "Couldn't add X — You can invite them to join this group privately." (Android MainActivity
// groupAddRejectedInfo): Invite sends the group's link to them in their conversation, as a card
// ("GROUP_INVITE::id::name::link" on the wire), then opens it.
struct GroupAddRefusedView: View {
    let refused: GroupRecovery.Refused
    @EnvironmentObject var account: Account
    @EnvironmentObject var chats: ChatStore
    @EnvironmentObject var groups: GroupStore
    @State private var working = false
    var body: some View {
        let label = chats.conversation(refused.member).map { $0.name } ?? refused.member
        ZStack {
            Color.black.opacity(0.7).ignoresSafeArea()
            VStack(spacing: 0) {
                Text(String(format: String(localized: "Couldn't add %@", bundle: AppLanguage.bundle), label))
                    .font(roboto(15, .semibold)).foregroundStyle(Palette.textWhite).multilineTextAlignment(.center).padding(.bottom, 6)
                Text("You can invite them to join this group privately.").font(roboto(13)).foregroundStyle(Palette.textMuted)
                    .multilineTextAlignment(.center).padding(.bottom, 20)
                HStack(spacing: 10) {
                    Button { GroupRecovery.shared.refused = nil } label: {
                        Text("Cancel").font(roboto(13, .medium)).foregroundStyle(Palette.textWhite)
                            .frame(maxWidth: .infinity).frame(height: 44).background(RoundedRectangle(cornerRadius: 12).fill(Palette.surfaceBg2))
                    }
                    Button(action: invite) {
                        Group { if working { ProgressView().tint(.white) } else { Text("Invite") } }
                            .font(roboto(13, .medium)).foregroundStyle(.white)
                            .frame(maxWidth: .infinity).frame(height: 44).background(RoundedRectangle(cornerRadius: 12).fill(Palette.accentBlue))
                    }
                    .disabled(working)
                }
                .buttonStyle(.plain)
            }
            .padding(24)
            .background(RoundedRectangle(cornerRadius: 20).fill(Palette.dialogBg))
            .padding(.horizontal, 32)
        }
    }

    private func invite() {
        guard let g = groups.group(refused.groupId), let myId = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        working = true
        let member = refused.member, store = account.store
        Task {
            guard let link = await GroupInviteSheet.inviteLink(g, approval: false, account: account) else {
                working = false
                Toast.shared.show(String(localized: "⚠ Unstable connection — the link couldn't be generated, try again later", bundle: AppLanguage.bundle))
                return
            }
            let local = g.id + "::" + g.name + "::" + link
            let mid = UUID().uuidString.lowercased()
            let ts = Int64(TrustedClock.now * 1000)
            chats.add(.init(id: mid, text: local, ts: ts, sent: true, status: "sending"), peer: member)
            let ok = (try? await Messenger.sendText("GROUP_INVITE::" + local, to: member, myId: myId, myPubkeyHex: pub, privkey: sk, store: store,
                                                    relays: RelayPool(), messageId: mid, ts: ts)) != nil
            chats.setStatus(ok ? "sent" : "error", message: mid, peer: member)
            GroupRecovery.shared.refused = nil
            // Open the conversation; the invitation shows there like any sent message.
            CallLinkSignals.shared.openChat = member
        }
    }
}

// An image added to Photos, "✓ File saved" once there (Android saveNormal to the gallery).
@MainActor
enum PhotoSaver {
    private final class Done: NSObject {
        @objc func image(_ image: UIImage, didFinishSavingWithError error: Error?, contextInfo: UnsafeMutableRawPointer?) {
            Task { @MainActor in Toast.shared.show(error == nil ? "✓ File saved" : "Error while saving") }
        }
    }
    private static let done = Done()
    static func save(_ image: UIImage) {
        UIImageWriteToSavedPhotosAlbum(image, done, #selector(Done.image(_:didFinishSavingWithError:contextInfo:)), nil)
    }
}
