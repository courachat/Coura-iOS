import SwiftUI

// A channel's creator side of private messages (CHANNELS.md §5.8, Android processInbox /
// applyInbox / publishDmToMember / processLeaves): members' messages arrive under the weekly inbox
// tags, sealed to the channel from a throwaway key; each is opened with that member's hybrid key and
// must be signed by it. Replies go on the creator–member channel. Leave packets drop the member.
@MainActor
enum ChannelInbox {
    private static func pool(_ c: ChannelRec) -> RelayPool { RelayPool(relays: c.relays.isEmpty ? RelayPool.defaultRelays : Array(c.relays.prefix(5))) }
    private static func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    private static func weeklyTag(_ tagKey: Data, _ label: String, _ epoch: UInt64) -> String {
        var data = Data(label.utf8)
        withUnsafeBytes(of: epoch.bigEndian) { data.append(contentsOf: $0) }
        return HMACHex.of(key: tagKey, data: data)
    }

    static func sync(_ id: String) async {
        guard let c = ChannelStore.shared.channel(id), let o = ChannelCreator.own(id) else { return }
        let epochNow = couraChannelEpoch(timeSecs: UInt64(ChannelEngine.now()))
        var inboxTags: [String] = [], leaveTags: [String] = []
        for k in c.keys {
            guard let ck = try? couraChannelContentKeys(contentKey: k.key) else { continue }
            for e in (epochNow > 5 ? epochNow - 5 : 0)...(epochNow + 1) {
                inboxTags.append(weeklyTag(ck.tagKey, "COURA-CHANNEL-INBOX-V1", e))
                leaveTags.append(weeklyTag(ck.tagKey, "COURA-CHANNEL-LEAVE-V1", e))
            }
        }
        // Leave packets first: whoever left writes no more.
        var leftAny = false
        var own = o
        for e in await pool(c).query(["kinds": [1059], "#h": leaveTags, "limit": 500]) {
            guard let content = e["content"] as? String, content.hasPrefix("1."),
                  let j = try? couraChannelOpenJoin(inviteSk: o.channelSk, sealed: content), Int64(j.ts) <= ChannelEngine.now() + ChannelEngine.day,
                  let m = own.members.firstIndex(where: { $0.pk == j.memberPkHex }), Int64(j.ts) >= own.members[m].joinedAt else { continue }
            own.noteLeft(j.memberPkHex, at: Int64(j.ts)); own.members.remove(at: m); leftAny = true
        }
        if leftAny { ChannelCreator.save(id, own) }
        var arrived: Set<String> = []
        for e in await pool(c).query(["kinds": [1059], "#h": inboxTags, "limit": 500]) {
            guard let content = e["content"] as? String, let from = e["pubkey"] as? String,
                  let opened = try? couraNip44Decrypt(ciphertextB64: content, recipientPrivkeyHex: hex(own.channelSk), senderPubkeyHex: from),
                  let o2 = try? JSONSerialization.jsonObject(with: Data(opened.utf8)) as? [String: Any],
                  let memberPk = o2["m"] as? String, let w = o2["w"] as? [String: Any],
                  let member = own.members.first(where: { $0.pk == memberPk }),
                  let ev = try? couraEventFromJson(json: jsonString(w)), let inner = try? couraChannelUnwrap(outer: ev, convKey: member.pq),
                  inner.pubkey == memberPk,
                  let item = try? JSONSerialization.jsonObject(with: Data(inner.content.utf8)) as? [String: Any],
                  let t = item["t"] as? String, ["dm", "dm_ack", "dm_delete", "dm_edit", "dm_pin"].contains(t),
                  !(own.dmBlocked ?? []).contains(memberPk) else { continue }
            if ChannelDmKit.apply(id, member: memberPk, fromCreator: false, innerId: inner.id, createdAt: Int64(inner.createdAt), item: item) {
                arrived.insert(memberPk)
            }
        }
        // What arrived gets its "recv" receipt.
        for m in arrived { await ChannelDmKit.sendReceipts(id, member: m) }
    }

    // The creator's answer to one member.
    static func reply(_ id: String, member: String, text: String) async -> Bool {
        await ChannelDmKit.send(id, member: member, text: text)
    }
}

// The creator's private messages: one line per member who wrote, newest first.
struct ChannelInboxView: View {
    let channelId: String
    @Environment(\.dismiss) private var dismiss
    @State private var dms: [ChannelDm] = []
    @State private var open: String?
    @State private var selected: Set<String> = []
    @State private var confirmDelete = false

    var body: some View {
        let byMember = Dictionary(grouping: dms.filter { $0.member != nil && $0.deleted != true && $0.isSystem != true }, by: { $0.member! })
        let members = byMember.keys.sorted { (byMember[$0]?.map(\.ts).max() ?? 0) > (byMember[$1]?.map(\.ts).max() ?? 0) }
        let nicks = ChannelNicknames.all(channelId)
        VStack(spacing: 0) {
            if !selected.isEmpty {
                // Selection (Android): back, the count, select all (or none), delete.
                HStack(spacing: 0) {
                    Button { selected = [] } label: {
                        Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                    }
                    Text("\(selected.count)").font(roboto(18, .semibold)).foregroundStyle(Palette.textWhite).padding(.leading, 4)
                    Spacer()
                    Button { selected = selected.count == members.count ? [] : Set(members) } label: {
                        Image(systemName: "checklist").font(.system(size: 19)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                    }
                    Button { confirmDelete = true } label: {
                        Image("ic_delete_trash").renderingMode(.template).resizable().frame(width: 22, height: 22).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                    }
                }
                .padding(8)
            } else {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                Text("Messages from subscribers").font(roboto(17, .bold)).foregroundStyle(Palette.textWhite)
                Spacer()
            }
            .padding(8)
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    if members.isEmpty {
                        Text(LocalizedStringKey(ChannelStore.shared.channel(channelId)?.allowDm ?? true ? "No messages yet." : "Allow subscribers’ messages in the channel settings to receive them."))
                            .font(roboto(14)).foregroundStyle(Palette.textMuted).lineSpacing(3.6)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(20)
                    }
                    ForEach(members, id: \.self) { m in
                        let last = byMember[m]?.max(by: { $0.ts < $1.ts })
                        HStack(spacing: 12) {
                            // The pseudonym's initial, even for a member the creator renamed (Android).
                            MemberAvatar(pk: m, name: channelPseudonymRaw(m, channelId: channelId), size: 48)
                                .overlay(alignment: .bottomTrailing) {
                                    if selected.contains(m) {
                                        Image("mi_check").renderingMode(.template).resizable().frame(width: 11, height: 11).foregroundStyle(.white)
                                            .frame(width: 18, height: 18).background(Circle().fill(Color(hex: 0x2563eb)))
                                    }
                                }
                            VStack(alignment: .leading, spacing: 0) {
                                Text(nicks[m] ?? channelPseudonym(m, channelId: channelId)).font(roboto(16, .semibold)).foregroundStyle(Palette.textWhite)
                                Text(last.map { $0.trace == true ? String(localized: "This message was deleted", bundle: AppLanguage.bundle) : $0.text.isEmpty ? ($0.files?.first.map { Notifier.shared.fileText($0) } ?? "") : $0.text } ?? "").font(roboto(14)).foregroundStyle(Palette.textMuted).lineLimit(1)
                            }
                            Spacer()
                            // The unread count only, no time (Android ChannelDmInbox).
                            let unread = (byMember[m] ?? []).filter { !$0.fromCreator && $0.read == false }.count
                            if unread > 0 {
                                Text("\(unread)").font(roboto(11, .bold)).foregroundStyle(.white).padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Capsule().fill(Palette.accentBlue))
                            }
                        }
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .background(selected.contains(m) ? Color(hex: 0x2563eb).opacity(0.2) : .clear)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if selected.isEmpty { open = m } else if selected.contains(m) { selected.remove(m) } else { selected.insert(m) }
                        }
                        .onLongPressGesture(minimumDuration: 0.4) {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            if selected.contains(m) { selected.remove(m) } else { selected.insert(m) }
                        }
                    }
                }
            }
        }
        .background(Palette.bgDark2.ignoresSafeArea())
        .overlay {
            if confirmDelete {
                DeleteConfirmDialog(title: selected.count > 1 ? "Delete \(selected.count) chats?" : "Delete this chat?",
                                    message: "Messages are erased from this device only.",
                                    onCancel: { confirmDelete = false }) {
                    confirmDelete = false
                    let gone = selected
                    selected = []
                    ChannelDms.save(channelId, ChannelDms.list(channelId).filter { !gone.contains($0.member ?? "") })
                    dms = ChannelDms.list(channelId)
                }
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(item: $open) { m in CreatorDmView(channelId: channelId, member: m) }
        .onReceive(NotificationCenter.default.publisher(for: .channelDmsChanged)) { n in
            if let id = n.object as? String, id == channelId { dms = ChannelDms.list(channelId) }
        }
        .task { dms = ChannelDms.list(channelId); await ChannelInbox.sync(channelId); dms = ChannelDms.list(channelId) }
    }
}

// One member's conversation, from the creator's side.
struct CreatorDmView: View {
    let channelId: String
    let member: String
    @Environment(\.dismiss) private var dismiss
    @State private var dms: [ChannelDm] = []
    @State private var draft = ""
    @State private var menu = false
    @State private var blockAsk = false
    @State private var confirmClear = false
    @State private var renaming = false
    private var dmBlocked: Bool { (ChannelCreator.own(channelId)?.dmBlocked ?? []).contains(member) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                MemberAvatar(pk: member, name: channelPseudonym(member, channelId: channelId), size: 40)
                VStack(alignment: .leading, spacing: 0) {
                    Text(channelPseudonym(member, channelId: channelId)).font(roboto(17, .bold)).foregroundStyle(Palette.textWhite).lineLimit(1)
                    // A renamed member keeps its own name in view under the nickname (Android).
                    Text(ChannelNicknames.all(channelId)[member] != nil ? channelPseudonymRaw(member, channelId: channelId)
                         : String(localized: "Private conversation", bundle: AppLanguage.bundle)).font(roboto(13)).foregroundStyle(Palette.textMuted)
                }
                .padding(.leading, 10)
                Spacer()
                // Block this subscriber's private messages (Android ChannelDmScreens): it stays subscribed.
                Button { menu = true } label: {
                    Image(systemName: "ellipsis").rotationEffect(.degrees(90)).font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 10)
            .background(Palette.bgDark2.ignoresSafeArea(edges: .top))
            ChannelDmChat(channelId: channelId, member: member)
        }
        .toolbar(.hidden, for: .navigationBar)
        .overlay {
            if menu {
                DropdownMenuView(items: [("clear", "Delete the conversation"), ("rename", "Rename"), ("block", dmBlocked ? "Unblock" : "Block")],
                                 danger: dmBlocked ? [] : ["block"], onClose: { menu = false }) { id in
                    menu = false
                    if id == "clear" { confirmClear = true; return }
                    if id == "rename" { renaming = true; return }
                    if dmBlocked { ChannelCreator.setDmBlocked(channelId, memberPk: member, blocked: false) } else { blockAsk = true }
                }
            }
            if renaming {
                GroupTextDialog(title: "Rename", hint: LocalizedStringKey(channelPseudonymRaw(member, channelId: channelId)), initial: ChannelNicknames.all(channelId)[member] ?? "",
                                maxLength: 32, note: "Only you can see this nickname. It is just a personal reminder.", onCancel: { renaming = false }) { value in
                    renaming = false
                    ChannelNicknames.set(channelId, member: member, name: value)
                    load()
                }
            }
            if confirmClear {
                DeleteConfirmDialog(title: "Delete this chat?", message: "Messages are erased from this device only.",
                                    confirmLabel: "Delete", onCancel: { confirmClear = false }) {
                    confirmClear = false
                    ChannelDms.save(channelId, ChannelDms.list(channelId).filter { $0.member != member })
                    dismiss()
                }
            }
            if blockAsk {
                DeleteConfirmDialog(title: "Block this subscriber?", message: "They stay subscribed to the channel but won't be able to write to you privately anymore.",
                                    confirmLabel: "Block", onCancel: { blockAsk = false }) {
                    blockAsk = false
                    ChannelCreator.setDmBlocked(channelId, memberPk: member, blocked: true)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .channelDmsChanged)) { n in
            if let id = n.object as? String, id == channelId { load() }
        }
        .task { load() }
    }

    private func load() { dms = ChannelDms.list(channelId).filter { $0.member == member } }
}

// The creator's waiting requests (approval, §6): a banner over the posts, opening the list.
struct ChannelRequestsBanner: View {
    let channelId: String
    @State private var showList = false
    var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { _ in
            let n = ChannelCreator.own(channelId)?.pending?.count ?? 0
            if n > 0 {
                Button { showList = true } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "person.badge.plus").font(.system(size: 15))
                        Text(String(format: String(localized: "Requests to join: %lld", bundle: AppLanguage.bundle), n)).font(roboto(14, .semibold))
                        Spacer()
                        Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(.white).padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Palette.accentBlue)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("channelRequests")
            }
        }
        .sheet(isPresented: $showList) { ChannelRequestsView(channelId: channelId).presentationDetents([.medium, .large]) }
    }
}

struct ChannelRequestsView: View {
    let channelId: String
    @State private var pending: [OwnMember] = []
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Requests").font(roboto(17, .bold)).foregroundStyle(Palette.textWhite).padding(20)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(pending, id: \.pk) { m in
                        HStack(spacing: 12) {
                            MemberAvatar(pk: m.pk, name: channelPseudonym(m.pk, channelId: channelId), size: 40)
                            Text(channelPseudonym(m.pk, channelId: channelId)).font(roboto(15, .medium)).foregroundStyle(Palette.textWhite)
                            Spacer()
                            Button { act(m.pk, accept: false) } label: {
                                Text("Decline").font(roboto(13, .medium)).foregroundStyle(Palette.textWhite)
                                    .padding(.horizontal, 12).frame(height: 32).background(Capsule().fill(Palette.surfaceBg2))
                            }
                            Button { act(m.pk, accept: true) } label: {
                                Text("Accept").font(roboto(13, .semibold)).foregroundStyle(.white)
                                    .padding(.horizontal, 12).frame(height: 32).background(Capsule().fill(Palette.appAccent))
                            }
                        }
                        .padding(.horizontal, 20).padding(.vertical, 8)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Palette.bgDark2.ignoresSafeArea())
        .onAppear { pending = ChannelCreator.own(channelId)?.pending ?? [] }
    }

    private func act(_ pk: String, accept: Bool) {
        pending.removeAll { $0.pk == pk }
        Task {
            if accept { await ChannelCreator.approve(channelId, memberPk: pk) } else { await ChannelCreator.decline(channelId, memberPk: pk) }
        }
    }
}

// The creator's member list (§7.1), as Android ChannelMembersPage: join requests on top, then the
// members (blocked ones only on their own page), each with its ⋮ menu; five first, then "See more";
// the newcomers' bulk removal and the blocked people's page below.
struct ChannelMembersView: View {
    let channelId: String
    @ObservedObject var store = ChannelStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var members: [OwnMember] = []
    @State private var requests: [OwnMember] = []
    @State private var selected: String?
    @State private var naming: String?
    @State private var removing: String?
    @State private var makingAdmin: String?
    @State private var showAll = false
    @State private var showBlocked = false

    private func reload() {
        let o = ChannelCreator.own(channelId)
        members = o?.members ?? []
        requests = (o?.pending ?? []).sorted { $0.joinedAt < $1.joinedAt }
    }

    var body: some View {
        let c = store.channel(channelId)
        let room = c?.isRoom == true
        let blockedList = c?.blocked ?? []
        let active = members.filter { !blockedList.contains($0.pk) }
        let nicks = ChannelNicknames.all(channelId)
        let membersTitle = (room ? String(localized: "Participants", bundle: AppLanguage.bundle) : String(localized: "Subscribers", bundle: AppLanguage.bundle))
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                Text(membersTitle + " (\(active.count))").font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite).padding(.leading, 4)
                Spacer()
            }
            .padding(.horizontal, 4).padding(.vertical, 8)
            .background(Palette.bgDark2)
            Divider().overlay(Palette.border)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    // Join requests (a channel that approves new members, §6).
                    if !requests.isEmpty {
                        InfoSectionTitle(text: String(localized: "Requests", bundle: AppLanguage.bundle) + " (\(requests.count))")
                        ForEach(requests, id: \.pk) { r in
                            HStack(spacing: 12) {
                                MemberAvatar(pk: r.pk, name: channelPseudonymRaw(r.pk, channelId: channelId), size: 40)
                                Text(channelPseudonym(r.pk, channelId: channelId)).font(roboto(15)).foregroundStyle(Palette.textWhite)
                                Spacer()
                                Button { act(r.pk, accept: false) } label: {
                                    Text("Decline").font(roboto(14, .medium)).foregroundStyle(Palette.danger).padding(.horizontal, 8).frame(height: 36)
                                }
                                Button { act(r.pk, accept: true) } label: {
                                    Text("Accept").font(roboto(14, .medium)).foregroundStyle(Palette.appAccent).padding(.horizontal, 8).frame(height: 36)
                                }
                            }
                            .padding(.horizontal, 20).padding(.vertical, 6)
                        }
                        InfoSectionTitle(text: membersTitle)
                    }
                    ForEach(showAll ? active : Array(active.prefix(5)), id: \.pk) { m in
                        let admin = (c?.admins ?? []).contains { $0.pk == m.pk && $0.until == nil }
                        HStack(spacing: 12) {
                            MemberAvatar(pk: m.pk, name: channelPseudonymRaw(m.pk, channelId: channelId), size: 40)
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 6) {
                                    Text(channelPseudonym(m.pk, channelId: channelId)).font(roboto(15)).foregroundStyle(Palette.textWhite)
                                    if admin {
                                        Text("Admin").font(roboto(11)).foregroundStyle(Palette.accentBlue)
                                            .padding(.horizontal, 6).padding(.vertical, 1)
                                            .background(RoundedRectangle(cornerRadius: 6).fill(Palette.accentBlue.opacity(0.12)))
                                    }
                                }
                                // A renamed member keeps its own name in view next to the date (Android).
                                Text((nicks[m.pk] != nil ? channelPseudonymRaw(m.pk, channelId: channelId) + " · " : "")
                                     + Date(timeIntervalSince1970: TimeInterval(m.joinedAt)).formatted(date: .numeric, time: .omitted))
                                    .font(roboto(12)).foregroundStyle(Palette.textMuted)
                            }
                            Spacer()
                            Button { selected = m.pk } label: {
                                Image(systemName: "ellipsis").rotationEffect(.degrees(90)).font(.system(size: 18)).foregroundStyle(Palette.textMuted)
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("memberMenu")
                        }
                        .padding(.leading, 20).padding(.trailing, 8).padding(.vertical, 6)
                    }
                    // Five at first, the rest on demand (Android SeeMoreRow).
                    if !showAll && active.count > 5 { ChannelSeeMoreRow(hidden: active.count - 5) { showAll = true } }
                    // A wave of newcomers, out at once (Android removeMembersSince).
                    Button {
                        Task {
                            await ChannelCreator.removeMembersSince(channelId, since: ChannelEngine.now() - 24 * 3600)
                            reload()
                        }
                    } label: {
                        Text("Remove everyone who joined in the last 24 h").font(roboto(14, .medium)).foregroundStyle(Palette.danger)
                            .padding(.horizontal, 24).padding(.vertical, 16)
                    }
                    .buttonStyle(.plain)
                    // Blocked people, with their own page to unblock them.
                    Divider().overlay(Palette.border).padding(.vertical, 6)
                    Button { showBlocked = true } label: {
                        // Android ChannelActionRow: grey icon, 16 pt label.
                        HStack(spacing: 18) {
                            Image("mo_block").renderingMode(.template).resizable().frame(width: 22, height: 22).foregroundStyle(Palette.textMuted)
                            Text((room ? String(localized: "Blocked participants", bundle: AppLanguage.bundle) : String(localized: "Blocked subscribers", bundle: AppLanguage.bundle)) + " (\(blockedList.count))")
                                .font(roboto(16)).foregroundStyle(Palette.textWhite)
                            Spacer()
                        }
                        .padding(.horizontal, 18).padding(.vertical, 16).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(isPresented: $showBlocked) { ChannelBlockedView(channelId: channelId) }
        .onAppear { reload() }
        .onChange(of: store.channel(channelId)?.blocked ?? []) { _ in reload() }
        .overlay {
            if let pk = selected {
                let admin = (c?.admins ?? []).contains { $0.pk == pk && $0.until == nil }
                let dmBlocked = (ChannelCreator.own(channelId)?.dmBlocked ?? []).contains(pk)
                // Android's menus: a room, removing or blocking only; a channel, its nickname, private
                // messages unblocked, administrator, then removing and blocking (not an administrator).
                let items: [(String, String)] = room
                    ? [("remove", "Remove from room"), ("block", "Block")]
                    : [("rename", "Rename")] + (dmBlocked ? [("dmunblock", "Unblock private messages")] : [])
                        + (admin ? [("admin", "Remove administrator")]
                                 : [("admin", "Make administrator"), ("remove", "Remove from channel"), ("block", "Block")])
                DropdownMenuView(items: items,
                                 danger: ["block", "remove"],
                                 onClose: { selected = nil }) { id in
                    selected = nil
                    if id == "admin" {
                        if !admin && (c?.admins ?? []).filter({ $0.until == nil }).count >= 20 { Toast.shared.show("20 administrators at most") }
                        else if admin { Task { await ChannelCreator.setAdmin(channelId, member: pk, admin: false) } }
                        else { makingAdmin = pk }
                    }
                    if id == "block" { Task { await ChannelCreator.block(channelId, member: pk); reload() } }
                    if id == "remove" { removing = pk }
                    if id == "rename" { naming = pk }
                    if id == "dmunblock" { ChannelCreator.setDmBlocked(channelId, memberPk: pk, blocked: false) }
                }
            }
            if let pk = removing {
                DeleteConfirmDialog(title: "Remove \(channelPseudonym(pk, channelId: channelId))?",
                                    message: room ? "The room will disappear from their app and the room's current links will refuse them."
                                                  : "The channel will disappear from their app and the channel's current links will refuse them.",
                                    confirmLabel: "Remove", onCancel: { removing = nil }) {
                    removing = nil
                    Task { await ChannelCreator.removeMember(channelId, memberPk: pk); reload() }
                }
            }
            if let pk = makingAdmin {
                // The name its posts may be signed with, its pseudonym to start with (Android).
                GroupTextDialog(title: "Make administrator", hint: "Administrator name", initial: channelPseudonymRaw(pk, channelId: channelId), maxLength: 32,
                                note: "This name appears under their posts when signing is on.", saveLabel: "Confirm", onCancel: { makingAdmin = nil }) { value in
                    makingAdmin = nil
                    Task {
                        await ChannelCreator.setAdmin(channelId, member: pk, admin: true)
                        if !value.isEmpty {
                            await ChannelCreator.update(channelId) { ch in
                                if var a = ch.admins, let i = a.firstIndex(where: { $0.pk == pk && $0.until == nil }) { a[i].name = value; ch.admins = a }
                            }
                        }
                    }
                }
            }
            if let pk = naming {
                // A nickname only the creator sees (Android MemberRenameDialog); empty removes it.
                GroupTextDialog(title: "Rename", hint: LocalizedStringKey(channelPseudonymRaw(pk, channelId: channelId)), initial: ChannelNicknames.all(channelId)[pk] ?? "",
                                maxLength: 32, note: "Only you can see this nickname. It is just a personal reminder.", onCancel: { naming = nil }) { value in
                    naming = nil
                    ChannelNicknames.set(channelId, member: pk, name: value)
                    reload()
                }
            }
        }
    }

    private func act(_ pk: String, accept: Bool) {
        requests.removeAll { $0.pk == pk }
        Task {
            if accept { await ChannelCreator.approve(channelId, memberPk: pk) } else { await ChannelCreator.decline(channelId, memberPk: pk) }
            reload()
        }
    }
}

// Android SeeMoreRow: "See more (12)".
struct ChannelSeeMoreRow: View {
    let hidden: Int
    let onTap: () -> Void
    var body: some View {
        Button(action: onTap) {
            Text(String(format: String(localized: "See more (%lld)", bundle: AppLanguage.bundle), hidden))
                .font(roboto(14, .semibold)).foregroundStyle(Palette.appAccent)
                .padding(.horizontal, 20).padding(.vertical, 10)
        }
        .buttonStyle(.plain)
    }
}

// Links made by an administrator (§5.7): the administrator publishes the link item signed with its
// pseudonym, then tells the creator ("invite"), whose app adopts the link: it admits its readers and
// signs its state from then on.
@MainActor
enum AdminLinks {
    static func create(_ id: String, kind: String, expiresAt: Int64) async -> String? {
        guard let c = ChannelStore.shared.channel(id), c.iAmAdmin, let pq = Sealed.fromDefaults(AccountSpace.current.defaults.data(forKey: "coura.channelPq." + id)),
              let linkKeyMaterial = Optional(couraChannelRandomKeypair()) else { return nil }
        let invite = linkKeyMaterial
        let t = UInt64(ChannelEngine.now())
        var item: [String: Any] = ["t": "link", "closed": false, "blocked": c.blocked ?? [],
                                   "keys": c.keys.map { ["g": $0.g, "key": $0.key.map { String(format: "%02x", $0) }.joined(), "from": $0.from] },
                                   "relays": c.relays, "preview": adminPreview(c)]
        if kind == "single" { item["single"] = true; item["used"] = false }
        let exp = expiresAt > 0 ? UInt64(expiresAt) : t + UInt64(ChannelCreator.keepLongest)
        let pool = RelayPool(relays: c.relays.isEmpty ? RelayPool.defaultRelays : c.relays)
        guard let linkKey = try? couraChannelLinkKey(invitePkHex: invite.publicHex), let joinTag = try? couraChannelJoinTag(invitePkHex: invite.publicHex),
              let w = try? couraChannelWrap(signingSk: c.memberSk, content: jsonString(item), createdAt: t, publishedAt: t, convKey: linkKey,
                                            tag: joinTag, expiration: exp, kemCt: nil, staffTagKey: nil, powBits: 0) else { return nil }
        _ = await pool.publish(Publisher.eventJson(w.outer))
        // To the creator, on our private channel.
        if let conv = try? couraChannelMemberConv(ownSk: c.memberSk, otherPkHex: id),
           let tag = try? couraChannelMemberTag(memberConv: conv, epoch: couraChannelEpoch(timeSecs: t)),
           let w2 = try? couraChannelWrap(signingSk: c.memberSk,
                                          content: jsonString(["t": "invite", "invite_sk": invite.secret.map { String(format: "%02x", $0) }.joined(),
                                                               "kind": kind, "expires_at": expiresAt, "relays": Array(c.relays.prefix(3))]),
                                          createdAt: t, publishedAt: t, convKey: pq, tag: tag, expiration: nil, kemCt: nil, staffTagKey: nil, powBits: 0) {
            _ = await pool.publish(Publisher.eventJson(w2.outer))
        }
        return try? couraChannelLinkEncode(link: ChannelLinkFfi(channelPkHex: id, invitePkHex: invite.publicHex, expiresAt: UInt64(max(0, expiresAt)),
                                                                 name: c.name, wakeId: Data(), relays: Array(c.relays.prefix(3))))
    }

    // Creator side: administrators' "invite" items on their private channels.
    static func adopt(_ id: String) async {
        guard let c = ChannelStore.shared.channel(id), var o = ChannelCreator.own(id) else { return }
        let epochNow = couraChannelEpoch(timeSecs: UInt64(ChannelEngine.now()))
        let pool = RelayPool(relays: c.relays.isEmpty ? RelayPool.defaultRelays : c.relays)
        var changed = false
        for a in (c.admins ?? []).filter({ $0.until == nil }) {
            guard let m = o.members.first(where: { $0.pk == a.pk }), let conv = try? couraChannelMemberConv(ownSk: o.channelSk, otherPkHex: a.pk) else { continue }
            let from = max(couraChannelEpoch(timeSecs: UInt64(max(0, a.from))), epochNow > 8 ? epochNow - 8 : 0)
            let tags = (from...(epochNow + 1)).compactMap { try? couraChannelMemberTag(memberConv: conv, epoch: $0) }
            for e in await pool.query(["kinds": [1059], "#h": tags, "limit": 100]) {
                guard let ev = try? couraEventFromJson(json: jsonString(e)), let inner = try? couraChannelUnwrap(outer: ev, convKey: m.pq),
                      inner.pubkey == a.pk, c.adminAt(a.pk, Int64(inner.createdAt)),
                      let item = try? JSONSerialization.jsonObject(with: Data(inner.content.utf8)) as? [String: Any],
                      item["t"] as? String == "invite", let skHex = item["invite_sk"] as? String, skHex.count == 64,
                      let sk = Data(hexString: skHex), let pk = try? couraChannelPublicKey(secret: sk),
                      !o.links.contains(where: { $0.invitePk == pk }),
                      let kind = item["kind"] as? String, kind == "timed" || kind == "single" else { continue }
                o.links.append(OwnLink(inviteSk: sk, invitePk: pk, kind: kind, expiresAt: (item["expires_at"] as? NSNumber)?.int64Value ?? 0, closed: false, createdAt: ChannelEngine.now(), madeBy: a.pk))
                changed = true
            }
        }
        if changed {
            ChannelCreator.save(id, o)
            for l in o.links where !l.closed { await ChannelCreator.publishLinkItem(id, invitePk: l.invitePk, closed: false) }
        }
    }
}

// What an administrator's link shows before joining (Android link item preview): name, description,
// picture, and the count from meta when the creator shows it.
@MainActor func adminPreview(_ c: ChannelRec) -> [String: Any] {
    var p: [String: Any] = ["name": c.name, "about": c.about]
    if c.multiLang == true, let l = c.aboutLangs, !l.isEmpty { p["about_langs"] = l }
    if let pic = c.picture, pic.url != nil { p["picture"] = ChannelCreator.fileRef(pic) }
    if c.showSubs == true, let n = c.subscribers { p["subscribers"] = n }
    return p
}
