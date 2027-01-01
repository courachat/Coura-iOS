import SwiftUI

// What brings a group back when one of its pieces is missing here (Android GroupManager): a
// member's sender key not received ("group-sk-request" to that member), a group's messages arrived
// before its info ("group-info-request"), and after an account recovery, a group its members still
// count me in (the rejoin offer). Also the answers to these requests from the other side.
@MainActor
final class GroupRecovery: ObservableObject {
    // This account's own (AccountSpace).
    static var shared: GroupRecovery { AccountSpace.current.object(GroupRecovery.self) { GroupRecovery() } }
    let space = AccountSpace.current
    nonisolated static let restoredAtKey = "coura.restoredAt"

    // A group I asked the info of, still counted in it after a recovery: join it again?
    struct Offer: Identifiable { let invite: Inbox.GroupInvite; var id: String { invite.id } }
    @Published var offer: Offer?
    // Someone whose setting refused my group: offered a private invitation (Android groupAddRejectedInfo).
    struct Refused: Identifiable { let member: String; let groupId: String; var id: String { member + groupId } }
    @Published var refused: Refused?
    private var offers: [String: Inbox.GroupInvite] = [:]

    // Group messages whose group is not known here yet, replayed once its info arrives.
    private var early: [Inbox.GroupMessage] = []
    // Groups whose info I asked for myself: their info is not an invitation.
    private(set) var requested = Set<String>()
    private var lastAsked: [String: Date] = [:]
    private var infoTries: [String: Int] = [:]
    private static let maxInfoTries = 10

    static func identity(_ account: Account) -> GroupMessenger.Identity? {
        guard let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return nil }
        return GroupMessenger.Identity(id: id, pubkeyHex: pub, privkey: sk, store: account.store)
    }

    // A recovered account (or an imported backup): for 30 days a group's info can be an old group.
    nonisolated static func markRestored() { AccountSpace.current.defaults.set(TrustedClock.now, forKey: restoredAtKey) }
    nonisolated static var recentlyRestored: Bool {
        let at = AccountSpace.current.defaults.double(forKey: restoredAtKey)
        return at > 0 && TrustedClock.now - at < 30 * 24 * 3600
    }

    private static func send(_ fields: [String: Any], to: String, me: GroupMessenger.Identity) async -> Bool {
        var p = fields
        p["from"] = me.id; p["to"] = to
        p["ts"] = Int64(TrustedClock.now * 1000); p["id"] = UUID().uuidString.lowercased()
        return (try? await Messenger.sendPayload(p, to: to, myPubkeyHex: me.pubkeyHex, privkey: me.privkey, relays: RelayPool())) != nil
    }

    // An answer that needs going out only once (a refusal, an acceptance, "not a member"): the app
    // reads the last days of envelopes again at each start, and answered each old invitation again
    // every time — thousands of sends at launch on an account invited often, until every relay timed
    // out. Kept per account; one that could not go out is tried at a later start.
    private static let answeredKey = "coura.groupAnswered"
    private static func answerOnce(_ fields: [String: Any], to: String, me: GroupMessenger.Identity) {
        let k = (fields["type"] as? String ?? "") + "|" + (fields["groupId"] as? String ?? "") + "|" + to
        let d = AccountSpace.current.defaults
        var done = d.stringArray(forKey: answeredKey) ?? []
        guard !done.contains(k) else { return }
        done.append(k)
        d.set(Array(done.suffix(3000)), forKey: answeredKey)
        let space = AccountSpace.current
        Task {
            if !(await send(fields, to: to, me: me)) {
                space.defaults.set((space.defaults.stringArray(forKey: answeredKey) ?? []).filter { $0 != k }, forKey: answeredKey)
            }
        }
    }

    // At most once a minute per request; only one that went out counts.
    private func ask(_ key: String, _ fields: [String: Any], to: String, me: GroupMessenger.Identity) {
        if let last = lastAsked[key], Date().timeIntervalSince(last) < 60 { return }
        lastAsked[key] = Date()
        Task {
            let ok = await Self.send(fields, to: to, me: me)
            clog("GROUP", (fields["type"] as? String ?? "?") + (ok ? " sent" : " not sent"))
            if !ok { self.lastAsked[key] = nil }
        }
    }

    func park(_ m: Inbox.GroupMessage) {
        guard !early.contains(where: { $0.id == m.id && $0.groupId == m.groupId }) else { return }
        early.append(m)
        if early.count > 500 { early.removeFirst() }
    }

    // The early messages of the groups now known, in arrival order.
    func takeReady(_ groups: GroupStore) -> [Inbox.GroupMessage] {
        let ready = early.filter { groups.group($0.groupId) != nil }
        early.removeAll { groups.group($0.groupId) != nil }
        return ready
    }

    func requestInfo(_ gid: String, from: String, me: GroupMessenger.Identity) {
        requested.insert(gid)
        guard offers[gid] == nil else { return }
        let key = "info:" + gid + "|" + from
        let tries = (infoTries[key] ?? 0) + 1
        guard tries <= Self.maxInfoTries else { return }
        infoTries[key] = tries
        ask(key, ["type": "group-info-request", "groupId": gid], to: from, me: me)
    }

    // Periodic: a key still missing for parked messages, a group still unknown for early ones.
    func tick(inbox: Inbox, groups: GroupStore, me: GroupMessenger.Identity) {
        for (gid, sender) in inbox.parkedKeys() {
            if groups.group(gid) != nil {
                ask("sk:" + gid + "|" + sender, ["type": "group-sk-request", "groupId": gid], to: sender, me: me)
            } else {
                requestInfo(gid, from: sender, me: me)
            }
        }
        for m in early where groups.group(m.groupId) == nil { requestInfo(m.groupId, from: m.senderId, me: me) }
    }

    // A group's info refused by Privacy → Groups. One I asked for after a recovery is offered;
    // otherwise its sender and administrator are told (they undo the add).
    func refused(_ g: Inbox.GroupInvite, me: GroupMessenger.Identity) {
        // UI tests that are not about this offer launch with -uitestNoOffers: declined at once.
        if requested.contains(g.id) && Self.recentlyRestored && ProcessInfo.processInfo.arguments.contains("-uitestNoOffers") { return }
        if requested.contains(g.id) && Self.recentlyRestored {
            guard offers[g.id] == nil else { return }
            offers[g.id] = g
            if offer == nil { offer = Offer(invite: g) }
            return
        }
        requested.remove(g.id)
        for to in Set([g.adminId, g.from]) where !to.isEmpty && to != me.id {
            Self.answerOnce(["type": "group-add-rejected", "groupId": g.id], to: to, me: me)
        }
    }

    // Join it again: its info taken on the next round, past the setting.
    private var joined: [Inbox.GroupInvite] = []
    func join(_ gid: String) {
        if let g = offers.removeValue(forKey: gid) { joined.append(g) }
        offer = offers.values.first.map { Offer(invite: $0) }
    }
    func takeJoined() -> [Inbox.GroupInvite] { defer { joined = [] }; return joined }

    func decline(_ gid: String) {
        offers[gid] = nil
        requested.remove(gid)
        offer = offers.values.first.map { Offer(invite: $0) }
    }

    // The new member tells the administrator the group was taken.
    static func accepted(_ g: Inbox.GroupInvite, me: GroupMessenger.Identity) {
        guard !g.adminId.isEmpty, g.adminId != me.id else { return }
        Self.answerOnce(["type": "group-accepted", "groupId": g.id], to: g.adminId, me: me)
    }

    // A member left (Android handleMemberLeftNotif): off the roster, their key for this group
    // erased, the line in the group; the main administrator gone, every app picks the same
    // successor on its own (the first administrator, else the first remaining member); then a new
    // sender key of mine for those who stay, once (a replayed notice finds them already gone).
    static func memberLeft(_ member: String, group gid: String, groups: GroupStore, chats: ChatStore, account: Account) {
        guard let g = groups.group(gid), let me = identity(account) else { return }
        let wasMember = g.members.contains(member)
        let members = g.members.filter { $0 != member }
        let admins = (g.admins ?? []).filter { $0 != member }
        let successor: String? = member == g.adminId ? (admins.first ?? members.first) : nil
        groups.upsert(id: gid, name: g.name, adminId: successor ?? g.adminId, members: members, description: g.description)
        groups.setAdmins(admins.filter { $0 != successor }, group: gid)
        groups.setPending([member], false, group: gid)
        try? couraLsGroupForgetSenders(store: me.store, ns: Publisher.ns, groupId: gid, senders: [member])
        guard wasMember else { return }
        let name = chats.conversation(member).map { $0.name } ?? member
        groups.addNotice(String(format: String(localized: "%@ left the group", bundle: AppLanguage.bundle), name), group: gid)
        if let s = successor {
            groups.addNotice(s == me.id ? String(localized: "You are now the main admin", bundle: AppLanguage.bundle)
                : String(format: String(localized: "%@ is now the main admin", bundle: AppLanguage.bundle), chats.conversation(s).map { $0.name } ?? s), group: gid)
        }
        if members.contains(me.id) { Task { await GroupAdmin.rotate(gid, members: members, me: me) } }
    }

    // The other side's requests and answers. False: not one of them.
    static func handle(_ type: String, from: String, payload: [String: Any], groups: GroupStore, chats: ChatStore, account: Account) -> Bool {
        guard ["group-sk-request", "group-info-request", "group-not-member", "group-add-rejected", "group-accepted", "group-cleared",
               "group-left-rejected"].contains(type)
        else { return false }
        guard let gid = payload["groupId"] as? String, let g = groups.group(gid), let me = identity(account) else { return true }
        switch type {
        // My sender key again, to the authenticated sender only, while we are both members (a
        // removed member must not get the key rotated away from them).
        case "group-sk-request":
            guard payload["dist"] == nil, payload["chainKey"] == nil, g.removedMe != true,
                  g.members.contains(from), g.members.contains(me.id) else { return true }
            Task { await GroupMessenger.resendKey(groupId: gid, to: from, me: me) }
        // The group's info, only to someone already in my copy of it; an administrator tells an
        // outsider they are out.
        case "group-info-request":
            if g.members.contains(from) {
                Task { await GroupMessenger.sendInfo(g, to: from, me: me) }
            } else if g.isAdmin(me.id) {
                answerOnce(["type": "group-not-member", "groupId": gid], to: from, me: me)
            }
        case "group-not-member":
            guard g.isAdmin(from) else { return true }
            groups.setRemovedMe(true, group: gid)
        // Their setting refused the group: the add undone.
        case "group-add-rejected":
            guard g.isAdmin(me.id), g.members.contains(from) else { return true }
            groups.upsert(id: gid, name: g.name, adminId: g.adminId, members: g.members.filter { $0 != from }, description: g.description)
            groups.setPending([from], false, group: gid)
            shared.refused = Refused(member: from, groupId: gid)
            // Nobody on screen to see the proposal: a notification says it (Android onGroupAddRejectedUnseen).
            if !Notifier.shared.appActive {
                let name = chats.conversation(from).map { $0.name } ?? from
                Notifier.shared.groupNotice(gid, group: g.name, text: String(format: String(localized: "%@ could not be added: their setting only accepts groups from their contacts. You can invite them privately.", bundle: AppLanguage.bundle), name))
            }
        case "group-accepted":
            groups.setPending([from], false, group: gid)
        // Someone I added back had left this group: their phone refuses it (Android
        // TYPE_LEFT_GROUP_REJECTED); off the roster, and an invitation link is the way back.
        case "group-left-rejected":
            // A fresh answer only (Android isTooOld, 30 s): a replayed one must not take off someone
            // who came back since.
            let sentAt = (payload["ts"] as? NSNumber)?.int64Value ?? 0
            guard g.members.contains(from), Int64(TrustedClock.now * 1000) - sentAt <= 30_000 else { return true }
            groups.upsert(id: gid, name: g.name, adminId: g.adminId, members: g.members.filter { $0 != from }, description: g.description)
            groups.setPending([from], false, group: gid)
            let name = chats.conversation(from).map { $0.name } ?? from
            Toast.shared.show(String(format: String(localized: "⚠ %@ left this group — send them an invitation link so they can rejoin themselves", bundle: AppLanguage.bundle), name))
        // "Clear for everyone" from the group info, administrators only.
        case "group-cleared":
            guard g.isAdmin(from) else { return true }
            groups.clear(gid)
        default: break
        }
        return true
    }
}

extension GroupMessenger {
    // My current sender key, again, to one member.
    static func resendKey(groupId gid: String, to member: String, me: Identity) async {
        guard let dist = try? SignalLock.run({ try couraLsGroupDistribution(store: me.store, ns: Publisher.ns, me: me.id, groupId: gid) }) else { return }
        await sendKey(dist, groupId: gid, to: member, me: me, relays: RelayPool())
    }

    // The group's info (group_created), to one member who asked for it.
    static func sendInfo(_ g: GroupStore.Group, to member: String, me: Identity) async {
        let created: [String: Any] = [
            "type": "group_created", "from": me.id, "to": member, "groupId": g.id, "groupName": g.name,
            "members": g.members, "adminId": g.adminId, "admins": g.admins ?? [], "relays": g.relays ?? [],
            "description": g.description, "ts": Int64(TrustedClock.now * 1000), "id": UUID().uuidString.lowercased(),
        ]
        _ = try? await Messenger.sendPayload(created, to: member, myPubkeyHex: me.pubkeyHex, privkey: me.privkey, relays: RelayPool())
    }
}

// "You were a member of …": join it again after a recovery (Android GroupRejoinOfferDialog).
struct GroupRejoinOfferView: View {
    let name: String
    let onDecline: () -> Void
    let onJoin: () -> Void
    var body: some View {
        ZStack {
            Color.black.opacity(0.7).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 10) {
                Text(String(format: String(localized: "You were a member of “%@”", bundle: AppLanguage.bundle), name))
                    .font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite)
                Text("Its members still count you in this group. Join it again?")
                    .font(roboto(14)).foregroundStyle(Palette.textMuted).lineSpacing(3)
                HStack(spacing: 10) {
                    Button(action: onDecline) {
                        Text("Decline").font(roboto(13, .medium)).foregroundStyle(Palette.textWhite)
                            .frame(maxWidth: .infinity).frame(height: 40)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Palette.surfaceBg2))
                    }
                    .accessibilityIdentifier("rejoinDecline")
                    Button(action: onJoin) {
                        Text("Join").font(roboto(13, .medium)).foregroundStyle(.white)
                            .frame(maxWidth: .infinity).frame(height: 40)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Palette.appAccent))
                    }
                    .accessibilityIdentifier("rejoinGroup")
                }
                .padding(.top, 6)
            }
            .padding(20)
            .background(RoundedRectangle(cornerRadius: 16).fill(Palette.bgDark))
            .padding(.horizontal, 32)
        }
    }
}
