import SwiftUI
import PhotosUI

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
    @State private var adding = false
    // Group photo (administrator): picker, crop, fullscreen.
    @ObservedObject private var photos = ProfilePhotos.shared
    @State private var picking = false
    @State private var picked: PhotosPickerItem?
    @State private var cropSource: UIImage?
    @State private var fullscreen = false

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
                        let isAdmin = group?.adminId == account.couraId
                        let photo = photos.image(groupId)
                        ZStack(alignment: .bottomTrailing) {
                            ZStack {
                                Circle().fill(AvatarColors.background(groupId, dark: scheme == .dark))
                                if let photo {
                                    Image(uiImage: photo).resizable().scaledToFill().frame(width: 96, height: 96).clipShape(Circle())
                                } else {
                                    Image("mo_group").renderingMode(.template).resizable().frame(width: 44, height: 44)
                                        .foregroundStyle(AvatarColors.text(groupId, dark: scheme == .dark))
                                }
                            }
                            .frame(width: 96, height: 96)
                            .contentShape(Circle())
                            .onTapGesture { if photo != nil { fullscreen = true } else if isAdmin { picking = true } }
                            if isAdmin {
                                ZStack {
                                    Circle().fill(Palette.accentBlue)
                                    Image(systemName: "camera.fill").font(.system(size: 13)).foregroundStyle(.white)
                                }
                                .frame(width: 28, height: 28)
                                .onTapGesture { picking = true }
                            }
                        }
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
                        // The administrator adds members (Android "Add a member").
                        if group?.adminId == account.couraId {
                            GroupActionRow(icon: "coura_person_add", label: "Add a member") { adding = true }
                                .accessibilityIdentifier("group-add-member")
                        }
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
        .photosPicker(isPresented: $picking, selection: $picked, matching: .images)
        .onChange(of: picked) { _, item in
            guard let item else { return }
            picked = nil
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let img = UIImage(data: data) { cropSource = img }
                else { Toast.shared.show("⛔ Could not load the photo") }
            }
        }
        .fullScreenCover(isPresented: Binding(get: { cropSource != nil }, set: { if !$0 { cropSource = nil } })) {
            if let src = cropSource {
                ProfilePhotoCropView(source: src, onCancel: { cropSource = nil }) { cropped in
                    cropSource = nil
                    photos.setGroup(groupId, image: cropped, account: account, members: groups.group(groupId)?.members ?? [])
                    Toast.shared.show("✓ Group photo updated")
                }
            }
        }
        .fullScreenCover(isPresented: $fullscreen) {
            if let img = photos.image(groupId) {
                ProfilePhotoFullscreen(image: img, editable: groups.group(groupId)?.adminId == account.couraId,
                                       onDismiss: { fullscreen = false }, onEdit: { fullscreen = false; picking = true }, onDelete: {
                    fullscreen = false
                    photos.deleteGroup(groupId, account: account, members: groups.group(groupId)?.members ?? [])
                    Toast.shared.show("✓ Group photo removed")
                })
            }
        }
        .sheet(isPresented: $adding) {
            AddMembersView(exclude: Set(members), onDone: { ids in adding = false; addMembers(ids) })
                .presentationDetents([.large])
        }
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

    private func addMembers(_ ids: [String]) {
        guard !ids.isEmpty, let g = groups.group(groupId), let id = account.couraId, let pub = account.pubkeyHex,
              let sk = account.privateKey() else { return }
        let existing = g.members
        groups.addMembers(ids, group: groupId)
        for m in ids { groups.addNotice(String(localized: "\(name(m)) joined the group", bundle: AppLanguage.bundle), group: groupId) }
        let me = GroupMessenger.Identity(id: id, pubkeyHex: pub, privkey: sk, store: account.store)
        let gid = groupId
        Task { await GroupMessenger.addMembers(ids, groupId: gid, name: g.name, adminId: g.adminId, existing: existing,
                                               description: g.description, me: me, relays: RelayPool()) }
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

// Saved contacts not in the group yet, ticked then added (Android "Add a member" picker).
struct AddMembersView: View {
    let exclude: Set<String>
    let onDone: ([String]) -> Void
    @EnvironmentObject var chats: ChatStore
    @State private var picked: [String] = []
    var body: some View {
        let contacts = chats.conversations.filter { $0.name != $0.id && !exclude.contains($0.id) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        VStack(spacing: 0) {
            HStack {
                Button { onDone([]) } label: { Text("Cancel").font(roboto(15)).foregroundStyle(Palette.textMuted) }
                Spacer()
                Text("Add a member").font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite)
                Spacer()
                Button { onDone(picked) } label: { Text("Add").font(roboto(15, .semibold)).foregroundStyle(picked.isEmpty ? Palette.textMuted : Palette.accentBlue) }
                    .disabled(picked.isEmpty)
            }
            .padding(16)
            Rectangle().fill(Palette.border).frame(height: 1)
            if contacts.isEmpty {
                Text("No contacts").font(roboto(14)).foregroundStyle(Palette.textMuted).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(contacts) { c in
                            let on = picked.contains(c.id)
                            HStack(spacing: 14) {
                                ProfileAvatar(id: c.id, name: c.name, size: 44)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(c.name).font(roboto(16, .medium)).foregroundStyle(Palette.textWhite)
                                    Text(c.id).font(mono(12)).foregroundStyle(Palette.textMuted)
                                }
                                Spacer()
                                ZStack {
                                    Circle().fill(on ? Palette.accentBlue : Palette.border).frame(width: 24, height: 24)
                                    if on { Image("mi_check").renderingMode(.template).resizable().frame(width: 14, height: 14).foregroundStyle(.white) }
                                }
                            }
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .contentShape(Rectangle())
                            .onTapGesture { if on { picked.removeAll { $0 == c.id } } else { picked.append(c.id) } }
                        }
                    }
                }
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
    }
}
