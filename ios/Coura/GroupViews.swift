import SwiftUI

// A group conversation, as Android's GroupChatScreen: the header (group avatar, name, member count),
// COURA's wallpaper, the bubbles with the sender's name in their color, the writing bar.
struct GroupChatView: View {
    let groupId: String
    var onInfo: () -> Void = {}
    @EnvironmentObject var account: Account
    @EnvironmentObject var groups: GroupStore
    @EnvironmentObject var chats: ChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""

    // A member shows under the name this phone gave them, else their ID.
    private func displayName(_ id: String) -> String {
        if let c = chats.conversation(id), c.name != id { return c.name }
        return id
    }

    var body: some View {
        let group = groups.group(groupId)
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                // Avatar, name and size open the group info, as on Android.
                HStack(spacing: 0) {
                    ProfileAvatar(id: groupId, name: group?.name ?? "", size: 40, isGroup: true)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(group?.name ?? "").font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite).lineLimit(1)
                        let n = group?.members.count ?? 0
                        Text(n == 1 ? "1 member" : "\(n) members").font(roboto(12)).foregroundStyle(Palette.textMuted)
                    }
                    .padding(.leading, 12)
                    Spacer()
                }
                .contentShape(Rectangle())
                .onTapGesture(perform: onInfo)
                .accessibilityIdentifier("groupTitle")
                Image("ic_calls").renderingMode(.template).resizable().frame(width: 24, height: 24)
                    .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                Image(systemName: "ellipsis").rotationEffect(.degrees(90)).font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
            }
            .padding(.horizontal, 4).padding(.vertical, 4)
            .background(Palette.bgDark2.ignoresSafeArea(edges: .top))
            Divider().overlay(Palette.border)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 4) {
                        EncryptionBanner().padding(.top, 8)
                        let msgs = group?.messages ?? []
                        ForEach(msgs.indices, id: \.self) { i in
                            row(msgs, i).id(msgs[i].id)
                        }
                    }
                    .padding(.bottom, 8)
                }
                .onChange(of: group?.messages.count ?? 0) { _ in
                    if let last = groups.group(groupId)?.messages.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }
            InputBar(text: $draft, onSend: send)
        }
        .background(ChatBackground().ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { groups.markRead(groupId) }
    }

    // One line of the group: a system line (small, centered, no bubble, as Android's group system
    // messages) or a bubble, the member's name and avatar once per run of their messages.
    @ViewBuilder private func row(_ msgs: [GroupStore.Message], _ i: Int) -> some View {
        let m = msgs[i]
        if m.senderId.isEmpty {
            Text(m.text).font(roboto(13, .semibold)).foregroundStyle(.white)
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(Capsule().fill(Palette.appAccent.opacity(0.25)))
                .padding(.vertical, 4)
        } else {
            let first: Bool = i == 0 || msgs[i - 1].senderId != m.senderId || msgs[i - 1].sent
            MessageBubble(message: ChatStore.Message(id: m.id, text: m.text, ts: m.ts, sent: m.sent, status: m.status),
                          senderName: displayName(m.senderId), senderColor: AvatarColors.brightColor(m.senderId),
                          avatarId: m.senderId, showSender: first)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier(m.sent ? "groupBubbleSent" : "groupBubbleReceived")
        }
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let group = groups.group(groupId), let id = account.couraId, let pub = account.pubkeyHex,
              let sk = account.privateKey() else { return }
        draft = ""
        let msgId = UUID().uuidString.lowercased()
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        groups.add(.init(id: msgId, senderId: id, text: text, ts: ts, sent: true, status: "sending"), group: groupId)
        let me = GroupMessenger.Identity(id: id, pubkeyHex: pub, privkey: sk, store: account.store)
        let members = group.members
        Task {
            let ok = await GroupMessenger.sendText(text, groupId: groupId, members: members, messageId: msgId, ts: ts,
                                                   me: me, relays: RelayPool())
            groups.setStatus(ok ? "sent" : "error", message: msgId, group: groupId)
        }
    }
}

// "New group", as Android's NewGroupScreen: close, title and Create; the group avatar and name
// (30 characters), the description, then the contacts to pick.
struct NewGroupView: View {
    let onCreated: (String) -> Void
    @EnvironmentObject var account: Account
    @EnvironmentObject var chats: ChatStore
    @EnvironmentObject var groups: GroupStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var name = ""
    @State private var description = ""
    @State private var search = ""
    @State private var selected: [String] = []
    @State private var creating = false

    private var canCreate: Bool { !name.trimmingCharacters(in: .whitespaces).isEmpty && !selected.isEmpty && !creating }

    var body: some View {
        VStack(spacing: 0) {
            Capsule().fill(Palette.border).frame(width: 36, height: 4).padding(.top, 10)
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 18, weight: .medium)).foregroundStyle(Palette.textWhite)
                        .frame(width: 32, height: 32)
                }
                Text("New group").font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite).padding(.leading, 12)
                Spacer()
                Button(action: create) {
                    Text(creating ? "..." : "Create →").font(roboto(14, .semibold))
                        .foregroundStyle(canCreate ? .white : Palette.textMuted)
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 20).fill(canCreate ? Palette.appAccent : Palette.border))
                }
                .disabled(!canCreate)
                .accessibilityIdentifier("createGroup")
            }
            .padding(.horizontal, 20).padding(.vertical, 16)

            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(Palette.border)
                    Image(systemName: "person.2").font(.system(size: 16)).foregroundStyle(.white)
                }
                .frame(width: 44, height: 44)
                TextField("", text: $name, prompt: Text("Group name").foregroundColor(Palette.textMuted))
                    .font(roboto(16)).foregroundStyle(Palette.textWhite)
                    .onChange(of: name) { _, v in if v.count > 30 { name = String(v.prefix(30)) } }
                    .accessibilityIdentifier("groupName")
                Text("\(30 - name.count)").font(roboto(12)).foregroundStyle(Palette.textMuted)
            }
            .padding(.horizontal, 20).padding(.vertical, 8)

            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "text.alignleft").font(.system(size: 16)).foregroundStyle(Palette.textMuted).padding(.top, 2)
                TextField("", text: $description, prompt: Text("Description (optional)").foregroundColor(Palette.textMuted), axis: .vertical)
                    .font(roboto(15)).foregroundStyle(Palette.textWhite).lineLimit(1...4)
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 12).fill(Palette.surfaceBg))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Palette.border, lineWidth: 1))
            .padding(.horizontal, 20).padding(.top, 4).padding(.bottom, 12)

            Rectangle().fill(Palette.border).frame(height: 1)
            Text("Add members…").font(roboto(13)).foregroundStyle(Palette.textMuted)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.vertical, 14)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.system(size: 15)).foregroundStyle(Palette.textMuted)
                TextField("", text: $search, prompt: Text("Search contacts").foregroundColor(Palette.textMuted))
                    .font(roboto(14)).foregroundStyle(Palette.textWhite)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Palette.border, lineWidth: 1))
            .padding(.horizontal, 16).padding(.vertical, 4)

            ScrollView {
                LazyVStack(spacing: 0) {
                    let contacts = chats.conversations.filter { !ChatLock.shared.isLocked($0.id) }
                        .filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.id.contains(search.uppercased()) }
                        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                    ForEach(contacts) { c in
                        let isOn = selected.contains(c.id)
                        Button {
                            if isOn { selected.removeAll { $0 == c.id } } else { selected.append(c.id) }
                        } label: {
                            HStack(spacing: 12) {
                                ProfileAvatar(id: c.id, name: c.name, size: 44, fontSize: 15)
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(c.name).font(roboto(15, .medium)).foregroundStyle(Palette.textWhite).lineLimit(1)
                                    Text(c.id).font(mono(12)).foregroundStyle(Palette.textMuted)
                                }
                                Spacer()
                                ZStack {
                                    Circle().fill(isOn ? Palette.appAccent : Palette.border)
                                    if isOn { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.white) }
                                }
                                .frame(width: 22, height: 22)
                            }
                            .padding(.horizontal, 20).padding(.vertical, 12).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("member-" + c.id)
                    }
                }
                .padding(.top, 4)
            }
        }
        .background(Palette.bgDark2.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }

    private func create() {
        guard canCreate, let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        creating = true
        let gid = GroupMessenger.newGroupId()
        let groupName = name.trimmingCharacters(in: .whitespaces)
        let members = [id] + selected
        groups.upsert(id: gid, name: groupName, adminId: id, members: members, description: description)
        let me = GroupMessenger.Identity(id: id, pubkeyHex: pub, privkey: sk, store: account.store)
        let desc = description
        Task {
            _ = await GroupMessenger.announce(groupId: gid, name: groupName, adminId: id, members: members,
                                              description: desc, me: me, relays: RelayPool())
            creating = false
            onCreated(gid)
        }
    }
}
