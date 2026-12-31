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
    // Administration: a member's sheet, the name/description being edited, the delay picker.
    @State private var selectedMember: String?
    @State private var editing: String?
    @State private var showTtl = false
    @State private var showVoice = false
    @State private var showAll = false
    @State private var confirmDelete = false
    @State private var inviting = false
    private var amAdmin: Bool { groups.group(groupId)?.isAdmin(account.couraId ?? "") ?? false }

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
                        let isAdmin = amAdmin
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
                        // Administrators edit the name and the description (visible to every member).
                        Text(group?.name ?? "").font(roboto(20, .bold)).foregroundStyle(Palette.textWhite).padding(.top, 14)
                            .onTapGesture { if amAdmin { editing = "name" } }
                        let description = group?.description ?? ""
                        if amAdmin {
                            Text(description.isEmpty ? String(localized: "+ Add a description", bundle: AppLanguage.bundle) : description)
                                .font(roboto(13)).foregroundStyle(Palette.accentBlue).multilineTextAlignment(.center)
                                .padding(.horizontal, 24).padding(.top, 4)
                                .onTapGesture { editing = "description" }
                        } else if !description.isEmpty {
                            Text(description).font(roboto(13)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center)
                                .padding(.horizontal, 24).padding(.top, 4)
                        }
                        Text(createdLine(group, count: members.count)).font(roboto(13)).foregroundStyle(Palette.textMuted)
                            .padding(.top, 4)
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

                    // Members: the list (the first five, then "See all"), then the group's cards;
                    // Settings: the same cards on their own (Android GroupInfoTabs).
                    if tab == 0 {
                        (members.count == 1 ? Text("1 member") : Text("\(members.count) members"))
                            .font(roboto(12, .bold)).kerning(1).foregroundStyle(accent)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 20).padding(.vertical, 12)
                        ForEach(showAll ? members : Array(members.prefix(5)), id: \.self) { m in
                            let isMe = m == account.couraId
                            MemberRow(id: m, avatarName: isMe ? account.displayName : name(m), label: isMe ? "You" : name(m),
                                      isAdmin: group?.isAdmin(m) ?? false, accent: accent, photoKey: isMe ? ProfilePhotos.myKey : nil,
                                      pending: !isMe && (group?.pending ?? []).contains(m))
                                .contentShape(Rectangle())
                                .onTapGesture { if !isMe { selectedMember = m } }
                        }
                        if !showAll && members.count > 5 {
                            Text("See all (\(members.count - 5) more)").font(roboto(15, .medium)).foregroundStyle(Palette.accentBlue)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 20).padding(.vertical, 14)
                                .contentShape(Rectangle())
                                .onTapGesture { showAll = true }
                        }
                    }
                    if amAdmin {
                        InfoSectionTitle(text: "Invite")
                        InfoCard {
                            GroupActionRow(icon: "coura_person_add", label: "Add a member") { adding = true }
                                .accessibilityIdentifier("group-add-member")
                            Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 58)
                            GroupActionRow(icon: "ic_share_circles", label: "Invite via link or QR code") { inviting = true }
                        }
                    }
                    InfoSectionTitle(text: "Chat")
                    InfoCard {
                        if amAdmin {
                            HStack(spacing: 18) {
                                Image("coura_lock").renderingMode(.template).resizable().frame(width: 22, height: 22)
                                    .foregroundStyle(Palette.textMuted)
                                Text("Only the admin can send").font(roboto(16)).foregroundStyle(Palette.textWhite)
                                Spacer()
                                CouraSwitch(isOn: Binding(get: { group?.onlyAdmins ?? false }, set: { v in
                                    GroupAdmin.updateSettings(groupId, onlyAdmins: v, ttl: group?.ttl, groups: groups, account: account)
                                }))
                            }
                            .padding(.horizontal, 18).padding(.vertical, 12)
                            Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 58)
                            HStack(spacing: 18) {
                                Image("mo_timer").renderingMode(.template).resizable().frame(width: 22, height: 22)
                                    .foregroundStyle(Palette.textMuted)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Disappearing messages").font(roboto(16)).foregroundStyle(Palette.textWhite)
                                    Text(LocalizedStringKey(ChatPrefs.ttlLabel(group?.ttl ?? ChatPrefs.ttlNever))).font(roboto(13))
                                        .foregroundStyle(Palette.textMuted)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 18).padding(.vertical, 14).contentShape(Rectangle())
                            .onTapGesture { showTtl = true }
                            Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 58)
                            GroupActionRow(icon: "mo_record_voice_over", label: "Disguise my voice") { showVoice = true }
                            Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 58)
                        }
                        GroupActionRow(icon: muted ? "ic_bell_off" : "ic_bell", label: muted ? "Unmute" : "Mute") {
                            groups.setMuted(!muted, group: groupId)
                        }
                    }
                    InfoSectionTitle(text: "Sensitive actions")
                    InfoCard {
                        GroupActionRow(icon: "coura_trash_sweep", label: "Clear the chat", danger: true) { confirmClear = true }
                        Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 58)
                        GroupActionRow(icon: "mo_logout", label: "Leave the group", danger: true) { confirmLeave = true }
                        // The main administrator only (GROUPS.md §2).
                        if group?.adminId == account.couraId {
                            Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 58)
                            GroupActionRow(icon: "ic_delete_trash", label: "Delete the group", danger: true) { confirmDelete = true }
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
                else { Toast.shared.show("⛔ Loading error") }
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
                ProfilePhotoFullscreen(image: img, editable: groups.group(groupId)?.isAdmin(account.couraId ?? "") ?? false,
                                       onDismiss: { fullscreen = false }, onEdit: { fullscreen = false; picking = true }, onDelete: {
                    fullscreen = false
                    photos.deleteGroup(groupId, account: account, members: groups.group(groupId)?.members ?? [])
                    Toast.shared.show("✓ Group photo removed")
                })
            }
        }
        .navigationDestination(isPresented: $showTtl) { GroupTtlView(groupId: groupId) }
        .navigationDestination(isPresented: $showVoice) { VoiceDisguiseView(convId: groupId) }
        .sheet(isPresented: $adding) {
            AddMembersView(exclude: Set(members), onDone: { ids in adding = false; addMembers(ids) })
                .presentationDetents([.large])
        }
        .overlay {
            if confirmClear {
                GroupClearDialog(amIAdmin: group?.isAdmin(account.couraId ?? "") ?? false,
                                 onForEveryone: { confirmClear = false; clearForEveryone() },
                                 onForMe: { confirmClear = false; groups.clear(groupId) },
                                 onCancel: { confirmClear = false })
            }
            if inviting { GroupInviteSheet(groupId: groupId, onClose: { inviting = false }) }
            if let m = selectedMember {
                GroupMemberSheet(groupId: groupId, memberId: m, name: name(m), onMessage: { CallLinkSignals.shared.openChat = m },
                                 onClose: { selectedMember = nil })
            }
            if let field = editing, let g = groups.group(groupId) {
                GroupTextDialog(title: field == "name" ? "Group name" : "Group description",
                                hint: field == "name" ? "Group name…" : "Add a description…",
                                initial: field == "name" ? g.name : g.description, maxLength: field == "name" ? 50 : 200,
                                multiline: field != "name", onCancel: { editing = nil }) { value in
                    editing = nil
                    if field == "name" { if !value.isEmpty { GroupAdmin.updateInfo(groupId, name: value, groups: groups, account: account) } }
                    else { GroupAdmin.updateInfo(groupId, description: value, groups: groups, account: account) }
                }
            }
            if confirmDelete {
                DeleteConfirmDialog(title: "Delete this group?", message: "This cannot be undone, for all members.", confirmLabel: "Delete",
                                    onCancel: { confirmDelete = false }) {
                    confirmDelete = false
                    GroupAdmin.deleteForEveryone(groupId, groups: groups, account: account)
                    onLeft()
                }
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
        let n = count == 1 ? String(localized: "1 member", bundle: AppLanguage.bundle) : String(localized: "\(count) members", bundle: AppLanguage.bundle)
        guard let ms = g?.createdAt else { return n }
        let date = DateFormatter.localizedString(from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000), dateStyle: .long, timeStyle: .none)
        return String(format: String(localized: "Created on %@", bundle: AppLanguage.bundle), date) + " · " + n
    }

    private func addMembers(_ ids: [String]) { addGroupMembers(ids, groupId: groupId, groups: groups, chats: chats, account: account) }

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
    var photoKey: String? = nil
    var pending = false
    var body: some View {
        HStack(spacing: 14) {
            ProfileAvatar(id: id, name: avatarName, size: 40, fontSize: 14, photoKey: photoKey)
            VStack(alignment: .leading, spacing: 1) {
                Text(LocalizedStringKey(label)).font(roboto(16)).foregroundStyle(Palette.textWhite).lineLimit(1)
                if pending { Text("Pending").font(roboto(12)).foregroundStyle(Palette.textMuted) }
            }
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
        let saved = chats.conversations.filter { $0.name != $0.id }
        let contacts = saved.filter { !exclude.contains($0.id) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        VStack(spacing: 0) {
            HStack {
                Button { onDone([]) } label: { Text("Cancel").font(roboto(15)).foregroundStyle(Palette.textMuted) }
                Spacer()
                Text("Add a member").font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite)
                Spacer()
                // "Add (2)" once someone is ticked (Android add_with_count).
                if !picked.isEmpty {
                    Button { onDone(picked) } label: {
                        Text(String(format: String(localized: "Add (%lld)", bundle: AppLanguage.bundle), picked.count)).font(roboto(14, .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 16).padding(.vertical, 8).background(Capsule().fill(Palette.appAccent))
                    }
                } else {
                    Text("Add").font(roboto(15, .semibold)).foregroundStyle(Palette.textMuted)
                }
            }
            .padding(16)
            Rectangle().fill(Palette.border).frame(height: 1)
            if contacts.isEmpty {
                Text(LocalizedStringKey(saved.isEmpty ? "No saved contacts" : "All your contacts are already members")).font(roboto(14)).foregroundStyle(Palette.textMuted).frame(maxWidth: .infinity, maxHeight: .infinity)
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
                            .onTapGesture {
                                if on { picked.removeAll { $0 == c.id } }
                                // A COURA group has at most 1,000 members (Android).
                                else if exclude.count + picked.count < 1000 { picked.append(c.id) }
                                else { Toast.shared.show("⚠ A COURA group can have at most 1,000 members") }
                            }
                        }
                    }
                }
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
    }
}

// New members added by the administrator: in the list at once (pending until they have the key),
// a notice for each, then the invitation and the key sent (Android GroupManager.addMembers).
@MainActor
func addGroupMembers(_ ids: [String], groupId: String, groups: GroupStore, chats: ChatStore, account: Account) {
    guard !ids.isEmpty, let g = groups.group(groupId), let id = account.couraId, let pub = account.pubkeyHex,
          let sk = account.privateKey() else { return }
    let existing = g.members
    groups.addMembers(ids, group: groupId)
    groups.setPending(ids, true, group: groupId)
    for m in ids {
        let shown = chats.conversation(m).flatMap { $0.name != m ? $0.name : nil } ?? m
        groups.addNotice(String(localized: "\(shown) joined the group", bundle: AppLanguage.bundle), group: groupId)
    }
    let me = GroupMessenger.Identity(id: id, pubkeyHex: pub, privkey: sk, store: account.store)
    Task { await GroupMessenger.addMembers(ids, groupId: groupId, name: g.name, adminId: g.adminId, existing: existing,
                                           description: g.description, me: me, relays: RelayPool()) }
}
