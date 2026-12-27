import SwiftUI

// "Group info", as Android's GroupInfoScreen: the group avatar, name, creation date and size, the
// Members / Settings tabs, the members (the administrator marked), then Mute, and the sensitive
// actions (clear the chat, leave the group).
struct GroupInfoView: View {
    let groupId: String
    let onLeft: () -> Void
    @EnvironmentObject var account: Account
    @EnvironmentObject var groups: GroupStore
    @EnvironmentObject var chats: ChatStore
    @Environment(\.colorScheme) private var scheme
    @State private var tab = 0
    @State private var confirmLeave = false
    @State private var confirmClear = false

    private func name(_ id: String) -> String {
        if let c = chats.conversation(id), c.name != id { return c.name }
        return id
    }

    var body: some View {
        let group = groups.group(groupId)
        let members = group?.members ?? []
        let muted = group?.isMuted ?? false
        let accent = scheme == .dark ? Palette.teal : Palette.accentBlue
        VStack(spacing: 0) {
            PageHeader(title: "Group info")
            ScrollView {
                VStack(spacing: 0) {
                    VStack(spacing: 0) {
                        ZStack {
                            Circle().fill(AvatarColors.background(groupId, dark: scheme == .dark))
                            Image("mo_group").renderingMode(.template).resizable().frame(width: 44, height: 44)
                                .foregroundStyle(AvatarColors.text(groupId, dark: scheme == .dark))
                        }
                        .frame(width: 96, height: 96)
                        Text(group?.name ?? "").font(roboto(20, .bold)).foregroundStyle(Palette.textWhite).padding(.top, 12)
                        Text(createdLine(group, count: members.count)).font(roboto(13)).foregroundStyle(Palette.textMuted)
                            .padding(.top, 6)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 32)
                    Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 1)

                    HStack(spacing: 0) {
                        ForEach([(0, "Members"), (1, "Settings")], id: \.0) { i, label in
                            VStack(spacing: 10) {
                                Text(LocalizedStringKey(label)).font(roboto(15, i == tab ? .semibold : .regular))
                                    .foregroundStyle(i == tab ? Palette.textWhite : Palette.textMuted)
                                Capsule().fill(i == tab ? Palette.accentBlue : .clear).frame(width: 99, height: 3)
                            }
                            .padding(.top, 12).frame(maxWidth: .infinity).contentShape(Rectangle())
                            .onTapGesture { tab = i }
                        }
                    }
                    .padding(.horizontal, 16)
                    Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 1)

                    if tab == 0 {
                        Text(members.count == 1 ? "1 member" : "\(members.count) members")
                            .font(roboto(12, .bold)).kerning(1).foregroundStyle(accent)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 20).padding(.vertical, 12)
                        ForEach(members, id: \.self) { m in
                            let isMe = m == account.couraId
                            MemberRow(id: m, avatarName: isMe ? account.displayName : name(m), label: isMe ? "You" : name(m),
                                      isAdmin: m == group?.adminId, accent: accent)
                        }
                        InfoSectionTitle(text: "Chat")
                        InfoCard {
                            GroupActionRow(icon: muted ? "ic_bell_off" : "ic_bell", label: muted ? "Unmute" : "Mute") {
                                groups.setMuted(!muted, group: groupId)
                            }
                        }
                        InfoSectionTitle(text: "Sensitive actions")
                        InfoCard {
                            GroupActionRow(icon: "coura_trash_sweep", label: "Clear the chat", danger: true) { confirmClear = true }
                            Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 58)
                            GroupActionRow(icon: "mo_logout", label: "Leave the group", danger: true) { confirmLeave = true }
                        }
                    }
                }
                .padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .overlay {
            if confirmClear {
                GroupClearDialog(amIAdmin: group?.adminId == account.couraId,
                                 onForEveryone: { confirmClear = false; clearForEveryone() },
                                 onForMe: { confirmClear = false; groups.clear(groupId) },
                                 onCancel: { confirmClear = false })
            }
            if confirmLeave {
                DeleteConfirmDialog(title: "Leave this group?", confirmLabel: "Leave", onCancel: { confirmLeave = false }) {
                    confirmLeave = false
                    leave()
                }
            }
        }
    }

    private func createdLine(_ g: GroupStore.Group?, count: Int) -> String {
        let n = count == 1 ? "1 member" : "\(count) members"
        guard let ms = g?.createdAt else { return n }
        let date = DateFormatter.localizedString(from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000), dateStyle: .long, timeStyle: .none)
        return "Created on \(date) · \(n)"
    }

    private func leave() {
        leaveGroup(groups: groups, account: account, groupId: groupId)
        onLeft()
    }

    // The administrator clears it on every member's phone too, one instruction each.
    private func clearForEveryone() {
        groups.clear(groupId)
        guard let g = groups.group(groupId), let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        let text = jsonString(["type": "group_clear_discussion", "groupId": groupId])
        let store = account.store
        for member in g.members where member != id {
            Task { _ = try? await Messenger.sendText(text, to: member, myId: id, myPubkeyHex: pub, privkey: sk, store: store, relays: RelayPool()) }
        }
    }
}

// Leaving: the members are told, the group leaves this phone (Android leaveGroup).
@MainActor
func leaveGroup(groups: GroupStore, account: Account, groupId: String) {
    guard let group = groups.group(groupId), let id = account.couraId, let pub = account.pubkeyHex,
          let sk = account.privateKey() else { return }
    let me = GroupMessenger.Identity(id: id, pubkeyHex: pub, privkey: sk, store: account.store)
    let members = group.members
    Task { await GroupMessenger.notifyLeft(groupId: groupId, members: members, me: me, relays: RelayPool()) }
    groups.delete(groupId)
}


private struct GroupActionRow: View {
    let icon: String
    let label: String
    var danger = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 18) {
                Image(icon).renderingMode(.template).resizable().frame(width: 22, height: 22)
                    .foregroundStyle(danger ? Palette.danger : Palette.textMuted)
                Text(LocalizedStringKey(label)).font(roboto(16)).foregroundStyle(danger ? Palette.danger : Palette.textWhite)
                Spacer()
            }
            .padding(.horizontal, 18).padding(.vertical, 16).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct MemberRow: View {
    let id: String
    let avatarName: String
    let label: String
    let isAdmin: Bool
    let accent: Color
    var body: some View {
        HStack(spacing: 14) {
            ProfileAvatar(id: id, name: avatarName, size: 40, fontSize: 14)
            Text(LocalizedStringKey(label)).font(roboto(16)).foregroundStyle(Palette.textWhite).lineLimit(1)
            Spacer()
            if isAdmin {
                Text("Admin").font(roboto(12, .semibold)).foregroundStyle(accent)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 8).fill(accent.opacity(0.12)))
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
    }
}
