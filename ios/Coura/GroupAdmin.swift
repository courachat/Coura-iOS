import SwiftUI

// Group administration, as Android's GroupManager (GROUPS.md §1–2): administrators named by the
// main one, "only admins send", the group's disappearing delay, removing a member, deleting the
// group for everyone, and the name and description. Every instruction is a plain payload to each
// member, checked on arrival against who may give it.
extension GroupStore {
    func setAdmins(_ admins: [String], group id: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[i].admins = admins
        save()
    }

    func setSettings(onlyAdmins: Bool, ttl: Int64?, group id: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[i].onlyAdmins = onlyAdmins
        groups[i].ttl = ttl
        save()
    }

    func setRemovedMe(_ removed: Bool, group id: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[i].removedMe = removed
        save()
    }

    // Disappearing messages past their end leave every group.
    func sweepExpired(now: Int64 = Int64(TrustedClock.now * 1000)) {
        var changed = false
        for i in groups.indices where groups[i].messages.contains(where: { ($0.expiresAt ?? .max) <= now }) {
            let gone = groups[i].messages.filter { ($0.expiresAt ?? .max) <= now }
            dropRemote(gone); FileTransfer.dropFiles(gone.map { $0.file })
            // Only those still unread come off the badge; the group keeps its place (Android).
            let received = groups[i].messages.filter { !$0.sent && $0.senderId != "" }
            let unreadIds = Set(received.suffix(max(0, groups[i].unread)).map { $0.id })
            let goneUnread = gone.filter { unreadIds.contains($0.id) }.count
            let place = groups[i].listTs
            groups[i].unread = max(0, groups[i].unread - goneUnread)
            groups[i].messages.removeAll { ($0.expiresAt ?? .max) <= now }
            groups[i].keptTs = max(groups[i].keptTs ?? 0, place)
            changed = true
        }
        if changed { save(); Notifier.shared.expire() }
    }
}

@MainActor
enum GroupAdmin {
    private static func nowMs() -> Int64 { Int64(TrustedClock.now * 1000) }

    private static func identity(_ account: Account) -> GroupMessenger.Identity? {
        guard let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return nil }
        return GroupMessenger.Identity(id: id, pubkeyHex: pub, privkey: sk, store: account.store)
    }

    // One payload to each of these members, all at once.
    private static func send(_ fields: [String: Any], to members: [String], me: GroupMessenger.Identity) async {
        await withTaskGroup(of: Void.self) { group in
            for m in members where m != me.id {
                group.addTask {
                    var p = fields
                    p["from"] = me.id; p["to"] = m
                    p["ts"] = Int64(TrustedClock.now * 1000); p["id"] = UUID().uuidString.lowercased()
                    _ = try? await Messenger.sendPayload(p, to: m, myPubkeyHex: me.pubkeyHex, privkey: me.privkey, relays: RelayPool())
                }
            }
        }
    }

    // Name or description, by an administrator.
    static func updateInfo(_ gid: String, name: String? = nil, description: String? = nil, groups: GroupStore, account: Account) {
        guard let g = groups.group(gid), let me = identity(account) else { return }
        groups.setInfo(name: name, description: description, group: gid)
        var fields: [String: Any] = ["type": "group_updated", "groupId": gid, "nokey": true]
        if let name { fields["name"] = name }
        if let description { fields["description"] = description }
        Task { await send(fields, to: g.members, me: me) }
    }

    // "Only admins send" and the disappearing delay, for every member.
    static func updateSettings(_ gid: String, onlyAdmins: Bool, ttl: Int64?, groups: GroupStore, account: Account) {
        guard let g = groups.group(gid), let me = identity(account) else { return }
        let before = g.ttl
        groups.setSettings(onlyAdmins: onlyAdmins, ttl: ttl, group: gid)
        if ttl != before { groups.addNotice(ConversationTtl.notice(ttl ?? ChatPrefs.ttlNever), group: gid, preview: false) }
        Task {
            await send(["type": "group-settings-update", "groupId": gid, "onlyAdminCanSend": onlyAdmins, "messageTtl": ttl ?? -1],
                       to: g.members, me: me)
        }
    }

    // The group's info with its administrators, from the main administrator to every member.
    static func setAdmin(_ member: String, admin: Bool, group gid: String, groups: GroupStore, chats: ChatStore, account: Account) {
        guard let g = groups.group(gid), let me = identity(account), g.adminId == me.id, member != me.id, g.members.contains(member) else { return }
        var admins = g.admins ?? []
        if admins.contains(member) == admin { return }
        if admin { admins.append(member) } else { admins.removeAll { $0 == member } }
        groups.setAdmins(admins, group: gid)
        let name = chats.conversation(member).map { $0.name } ?? member
        groups.addNotice(admin ? String(localized: "\(name) is now an admin", bundle: AppLanguage.bundle)
                               : String(localized: "\(name) is no longer an admin", bundle: AppLanguage.bundle), group: gid)
        Task {
            await send(["type": "group_created", "groupId": gid, "groupName": g.name, "members": g.members, "adminId": g.adminId,
                        "admins": admins, "relays": g.relays ?? GroupStore.ownRelays, "description": g.description], to: g.members, me: me)
        }
    }

    // Removed by an administrator (never the main one; an administrator only by the main one).
    static func remove(_ member: String, group gid: String, groups: GroupStore, chats: ChatStore, account: Account) {
        guard let g = groups.group(gid), let me = identity(account), g.isAdmin(me.id), member != g.adminId,
              !((g.admins ?? []).contains(member) && g.adminId != me.id) else { return }
        let remaining = g.members.filter { $0 != member }
        groups.removeMember(member, group: gid)
        groups.setAdmins((g.admins ?? []).filter { $0 != member }, group: gid)
        let name = chats.conversation(member).map { $0.name } ?? member
        groups.addNotice(String(localized: "\(name) was removed from the group", bundle: AppLanguage.bundle), group: gid)
        Task {
            await send(["type": "group-kicked", "groupId": gid], to: [member], me: me)
            await send(["type": "group-member-removed", "groupId": gid, "removed": member, "members": remaining], to: remaining, me: me)
            await rotate(gid, members: remaining, me: me)
        }
    }

    // A new sender key, so whoever left cannot read what follows.
    static func rotate(_ gid: String, members: [String], me: GroupMessenger.Identity) async {
        guard let dist = try? couraLsGroupRotate(store: me.store, ns: Publisher.ns, me: me.id, groupId: gid) else { return }
        await withTaskGroup(of: Void.self) { group in
            for m in members where m != me.id {
                group.addTask { _ = await GroupMessenger.sendKey(dist, groupId: gid, to: m, me: me, relays: RelayPool()) }
            }
        }
    }

    // The main administrator only: gone for every member.
    static func deleteForEveryone(_ gid: String, groups: GroupStore, account: Account) {
        guard let g = groups.group(gid), let me = identity(account), g.adminId == me.id else { return }
        let members = g.members
        groups.delete(gid)
        Task { await send(["type": "group-deleted", "groupId": gid], to: members, me: me) }
    }

    // An administrator's instruction, applied only when its sender may give it.
    static func apply(_ type: String, from: String, payload: [String: Any], groups: GroupStore, chats: ChatStore, account: Account) {
        if type.hasPrefix("group-join-") { GroupJoin.shared.handle(type, from: from, payload: payload); return }
        guard let gid = payload["groupId"] as? String, let g = groups.group(gid) else { return }
        let myId = account.couraId ?? ""
        switch type {
        case "group-settings-update":
            guard g.isAdmin(from) else { return }
            let only = payload["onlyAdminCanSend"] as? Bool ?? (g.onlyAdmins ?? false)
            let received = (payload["messageTtl"] as? NSNumber)?.int64Value ?? (g.ttl ?? -1)
            let ttl: Int64? = received < 0 ? nil : received
            groups.setSettings(onlyAdmins: only, ttl: ttl, group: gid)
            if ttl != g.ttl {
                let by = chats.conversation(from).map { $0.name } ?? from
                groups.addNotice(ConversationTtl.notice(ttl ?? ChatPrefs.ttlNever, by: by), group: gid, preview: false)
            }
        case "group-deleted":
            guard from == g.adminId else { return }
            groups.delete(gid)
            Toast.shared.show("This group was deleted by the admin")
        case "group-kicked":
            guard g.isAdmin(from), myId != g.adminId, !((g.admins ?? []).contains(myId) && from != g.adminId), g.removedMe != true else { return }
            groups.setRemovedMe(true, group: gid)
            groups.addNotice(String(localized: "You are no longer part of this group.", bundle: AppLanguage.bundle), group: gid)
        case "group-member-removed":
            guard let removed = payload["removed"] as? String, removed != myId, g.isAdmin(from), removed != g.adminId,
                  !((g.admins ?? []).contains(removed) && from != g.adminId), g.members.contains(removed) else { return }
            let members = payload["members"] as? [String] ?? g.members.filter { $0 != removed }
            groups.upsert(id: gid, name: g.name, adminId: g.adminId, members: members, description: g.description)
            groups.setAdmins((g.admins ?? []).filter { $0 != removed }, group: gid)
            let name = chats.conversation(removed).map { $0.name } ?? removed
            groups.addNotice(String(localized: "\(name) was removed from the group", bundle: AppLanguage.bundle), group: gid)
            if let me = identity(account) { Task { await rotate(gid, members: members, me: me) } }
        default: break
        }
    }
}

// The group's disappearing delay (Android group TTL picker), for administrators.
struct GroupTtlView: View {
    let groupId: String
    @EnvironmentObject var groups: GroupStore
    @EnvironmentObject var account: Account
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let g = groups.group(groupId)
        let current = g?.ttl ?? ChatPrefs.ttlNever
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                Text("Self-destruct").font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite)
                Spacer()
            }
            .padding(.horizontal, 4).padding(.vertical, 8)
            .background(Palette.bgDark2)
            Rectangle().fill(Palette.border).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Set how long before messages disappear from this group.")
                        .font(roboto(13)).foregroundStyle(Palette.textMuted).lineSpacing(3).padding(.vertical, 16)
                    ForEach(ChatPrefs.ttlOptions, id: \.0) { value, label in
                        HStack(spacing: 16) {
                            ZStack {
                                if current == value {
                                    Circle().fill(Palette.appAccent)
                                    Circle().fill(.white).frame(width: 10, height: 10)
                                } else {
                                    Circle().stroke(Color(hex: 0x8b949e), lineWidth: 2)
                                }
                            }
                            .frame(width: 22, height: 22)
                            Text(LocalizedStringKey(label)).font(roboto(15)).foregroundStyle(Palette.textWhite)
                            Spacer()
                        }
                        .padding(.vertical, 14).contentShape(Rectangle())
                        .onTapGesture {
                            GroupAdmin.updateSettings(groupId, onlyAdmins: g?.onlyAdmins ?? false,
                                                      ttl: value >= ChatPrefs.ttlNever ? nil : value, groups: groups, account: account)
                            dismiss()
                        }
                    }
                }
                .padding(.horizontal, 24)
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }
}

// Name or description of the group (Android's two edit dialogs): visible to every member.
struct GroupTextDialog: View {
    let title: LocalizedStringKey
    let hint: LocalizedStringKey
    let initial: String
    let maxLength: Int
    var multiline = false
    // The line under the title (a group's name and description are seen by every member).
    var note: LocalizedStringKey = "Visible to all members"
    var saveLabel: LocalizedStringKey = "Save"
    let onCancel: () -> Void
    let onSave: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture(perform: onCancel)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(roboto(17, .bold)).foregroundStyle(Palette.textWhite)
                Text(note).font(roboto(12)).foregroundStyle(Palette.textMuted).padding(.top, 4)
                ZStack(alignment: .topLeading) {
                    if text.isEmpty { Text(hint).font(roboto(14)).foregroundStyle(Palette.textMuted).padding(.top, multiline ? 8 : 0) }
                    if multiline {
                        TextEditor(text: $text).font(roboto(14)).foregroundStyle(Palette.textWhite)
                            .scrollContentBackground(.hidden).frame(height: 90).focused($focused)
                    } else {
                        TextField("", text: $text).font(roboto(14)).foregroundStyle(Palette.textWhite).focused($focused)
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Palette.surfaceBg))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Palette.border, lineWidth: 1))
                .padding(.top, 14)
                .onChange(of: text) { _, v in if v.count > maxLength { text = String(v.prefix(maxLength)) } }
                if multiline {
                    Text(String(localized: "\(maxLength - text.count) left", bundle: AppLanguage.bundle))
                        .font(roboto(11)).foregroundStyle(Palette.textMuted).frame(maxWidth: .infinity, alignment: .trailing).padding(.top, 4)
                }
                HStack(spacing: 10) {
                    Button(action: onCancel) {
                        Text("Cancel").font(roboto(14)).foregroundStyle(Palette.textMuted)
                            .frame(maxWidth: .infinity).frame(height: 42)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Palette.surfaceBg2))
                    }
                    Button { onSave(text.trimmingCharacters(in: .whitespacesAndNewlines)) } label: {
                        Text(saveLabel).font(roboto(14, .semibold)).foregroundStyle(.white)
                            .frame(maxWidth: .infinity).frame(height: 42)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Palette.accentBlue))
                    }
                    .disabled(!multiline && text.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(.top, 14)
            }
            .padding(20)
            .background(RoundedRectangle(cornerRadius: 20).fill(Palette.bgDark2))
            .padding(.horizontal, 24)
        }
        .onAppear { text = initial; focused = true }
    }
}

// A member's sheet (Android selectedMember): message, call, and for administrators the rights.
struct GroupMemberSheet: View {
    let groupId: String
    let memberId: String
    let name: String
    let onMessage: () -> Void
    let onClose: () -> Void
    @EnvironmentObject var groups: GroupStore
    @EnvironmentObject var chats: ChatStore
    @EnvironmentObject var account: Account

    var body: some View {
        let g = groups.group(groupId)
        let me = account.couraId ?? ""
        let iAmMain = g?.adminId == me
        let iAmAdmin = g?.isAdmin(me) ?? false
        let isSecondary = g?.admins?.contains(memberId) ?? false
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture(perform: onClose)
            VStack(spacing: 0) {
                ProfileAvatar(id: memberId, name: name, size: 64, fontSize: 22).padding(.top, 24)
                Text(name).font(roboto(17, .bold)).foregroundStyle(Palette.textWhite).padding(.top, 10)
                HStack(spacing: 24) {
                    action("ic_chats", "Message") { onClose(); onMessage() }
                    action("ic_calls", "Audio") { onClose(); CallSession.shared.start(peer: memberId, type: "audio") }
                    action("ic_videocam", "Video") { onClose(); CallSession.shared.start(peer: memberId, type: "video") }
                }
                .padding(.top, 20)
                VStack(spacing: 0) {
                    if iAmMain {
                        row(systemName: "shield", label: isSecondary ? "Remove as admin" : "Make admin", danger: false) {
                            GroupAdmin.setAdmin(memberId, admin: !isSecondary, group: groupId, groups: groups, chats: chats, account: account)
                            onClose()
                        }
                    }
                    if iAmAdmin && memberId != g?.adminId && !(isSecondary && !iAmMain) {
                        row(systemName: "minus.circle", label: "Remove from group", danger: true) {
                            GroupAdmin.remove(memberId, group: groupId, groups: groups, chats: chats, account: account)
                            onClose()
                        }
                    }
                }
                .padding(.top, 16)
                Button(action: onClose) {
                    Text("Cancel").font(roboto(15, .medium)).foregroundStyle(Palette.textMuted).frame(maxWidth: .infinity).frame(height: 48)
                }
                .padding(.bottom, 12)
            }
            .frame(maxWidth: .infinity)
            .background(UnevenRoundedRectangle(topLeadingRadius: 20, topTrailingRadius: 20).fill(Palette.bgDark2).ignoresSafeArea(edges: .bottom))
        }
    }

    private func action(_ icon: String, _ label: LocalizedStringKey, _ perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            VStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16).fill(Palette.accentBlue.opacity(0.15))
                    Image(icon).renderingMode(.template).resizable().frame(width: 24, height: 24).foregroundStyle(Palette.accentBlue)
                }
                .frame(width: 52, height: 52)
                Text(label).font(roboto(12)).foregroundStyle(Palette.textMuted)
            }
        }
        .buttonStyle(.plain)
    }

    private func row(systemName: String, label: LocalizedStringKey, danger: Bool, _ perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 16) {
                Image(systemName: systemName).font(.system(size: 18)).frame(width: 24)
                Text(label).font(roboto(15))
                Spacer()
            }
            .foregroundStyle(danger ? Palette.danger : Palette.textWhite)
            .padding(.horizontal, 24).padding(.vertical, 14).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
