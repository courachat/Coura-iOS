import Foundation

// Groups as the Android app runs them (GroupManager / CouraInitializer.dispatchGroupPayload): every
// member has a libsignal sender key, handed to each other member over the one-to-one Signal session
// ("group_skdm"); a group message is encrypted once with my sender key and sent to every member in
// their own gift wrap ("group_message"). The group itself is announced to each member with
// "group_created".
enum GroupMessenger {
    struct Identity { let id: String; let pubkeyHex: String; let privkey: Data; let store: FileKeyValueStore }

    static func newGroupId() -> String { "GRP-" + UUID().uuidString.uppercased().replacingOccurrences(of: "-", with: "") }

    private static func distribution(_ gid: String, me: Identity) throws -> Data {
        try SignalLock.run({ try couraLsGroupDistribution(store: me.store, ns: Publisher.ns, me: me.id, groupId: gid) })
    }

    // My sender key again to one member (their session with me was reset).
    static func shareKey(groupId gid: String, to member: String, me: Identity) async -> Bool {
        guard let dist = try? distribution(gid, me: me) else { return false }
        return await sendKey(dist, groupId: gid, to: member, me: me, relays: RelayPool())
    }

    // Announces the group and hands my sender key to every other member. Returns the members that
    // could not be reached yet.
    static func announce(groupId gid: String, name: String, adminId: String, members: [String], description: String,
                         me: Identity, relays: RelayPool) async -> [String] {
        guard let dist = try? distribution(gid, me: me) else { return members.filter { $0 != me.id } }
        var failed: [String] = []
        await withTaskGroup(of: (String, Bool).self) { group in
            for member in members where member != me.id {
                group.addTask {
                    let info = await Messenger.groupAnnounce(gid)
                    let created: [String: Any] = [
                        "type": "group_created", "from": me.id, "to": member, "groupId": gid, "groupName": name,
                        "members": members, "adminId": adminId, "admins": info.admins, "relays": info.relays,
                        "description": description, "ts": nowMs(), "id": UUID().uuidString.lowercased(),
                    ]
                    let notified = (try? await Messenger.sendPayload(created, to: member, myPubkeyHex: me.pubkeyHex,
                                                                     privkey: me.privkey, relays: relays)) != nil
                    let keyed = await sendKey(dist, groupId: gid, to: member, me: me, relays: relays)
                    return (member, notified && keyed)
                }
            }
            for await (member, ok) in group where !ok { failed.append(member) }
        }
        keepOnboarding(failed, groupId: gid)
        return failed
    }

    // Members not reached yet with the group and my key (offline, no session yet): kept and tried
    // again at every pass until both went (Android GROUP_ONBOARDING_PENDING / retryPendingGroupOnboarding).
    private static let onboardingKey = "coura.groupOnboarding"
    static func keepOnboarding(_ members: [String], groupId gid: String) {
        guard !members.isEmpty else { return }
        let d = AccountSpace.current.defaults
        var list = d.stringArray(forKey: onboardingKey) ?? []
        for m in members where !list.contains(gid + "|" + m) { list.append(gid + "|" + m) }
        d.set(Array(list.suffix(500)), forKey: onboardingKey)
    }

    // Per account: each has its own waiting members.
    @MainActor private static var onboardingRunning: Set<String> = []
    @MainActor private static var onboardingTriedAt: [String: Date] = [:]
    @MainActor static func retryOnboarding(groups: GroupStore, me: Identity) {
        let d = AccountSpace.current.defaults
        let list = d.stringArray(forKey: onboardingKey) ?? []
        let space = AccountSpace.current.id
        guard !list.isEmpty, !onboardingRunning.contains(space), Date().timeIntervalSince(onboardingTriedAt[space] ?? .distantPast) > 300 else { return }
        onboardingTriedAt[space] = Date()
        // Still a member of a group I administer; the others are dropped.
        let items: [(GroupStore.Group, String)] = list.compactMap { e in
            let p = e.split(separator: "|", maxSplits: 1).map(String.init)
            guard p.count == 2, let g = groups.group(p[0]), g.isAdmin(me.id), g.removedMe != true, g.members.contains(p[1]) else { return nil }
            return (g, p[1])
        }
        onboardingRunning.insert(space)
        Task {
            var still: [String] = []
            let relays = RelayPool()
            for (g, member) in items {
                let created: [String: Any] = [
                    "type": "group_created", "from": me.id, "to": member, "groupId": g.id, "groupName": g.name,
                    "members": g.members, "adminId": g.adminId, "admins": g.admins ?? [], "relays": g.relays ?? GroupStore.ownRelays,
                    "description": g.description, "ts": nowMs(), "id": UUID().uuidString.lowercased(),
                ]
                let notified = (try? await Messenger.sendPayload(created, to: member, myPubkeyHex: me.pubkeyHex, privkey: me.privkey, relays: relays)) != nil
                let keyed = notified ? await shareKey(groupId: g.id, to: member, me: me) : false
                if !(notified && keyed) { still.append(g.id + "|" + member) }
            }
            // Entries added meanwhile are kept too.
            let now = d.stringArray(forKey: onboardingKey) ?? []
            d.set(now.filter { !list.contains($0) } + still, forKey: onboardingKey)
            onboardingRunning.remove(space)
        }
    }

    // My sender key distribution, over the one-to-one Signal session (GroupManager.sendSkdm).
    @discardableResult
    static func sendKey(_ dist: Data, groupId gid: String, to member: String, me: Identity, relays: RelayPool) async -> Bool {
        let content = jsonString(["groupId": gid, "dist": dist.base64EncodedString()])
        guard let encrypted = try? await Messenger.signalEncrypt(content, to: member, myId: me.id, store: me.store, relays: relays)
        else { return false }
        let payload: [String: Any] = ["type": "group_skdm", "from": me.id, "to": member, "encrypted": encrypted,
                                      "ts": nowMs(), "id": UUID().uuidString.lowercased()]
        return (try? await Messenger.sendPayload(payload, to: member, myPubkeyHex: me.pubkeyHex, privkey: me.privkey,
                                                 relays: relays)) != nil
    }

    // A text to the group: encrypted once with my sender key, sent to each member. The first
    // message of mine hands my key to everyone first. Returns true once one member got it.
    static func sendText(_ text: String, groupId gid: String, members: [String], messageId: String, ts: Int64,
                         me: Identity, relays: RelayPool, replyTo: String? = nil, poll: [String: Any]? = nil,
                         preview: LinkPreview? = nil, ttl: Int64? = nil, mentions: [(id: String, name: String)] = []) async -> Bool {
        guard let text = await LongText.prepare(text, accountSk: me.privkey) else { return false }
        var inner: [String: Any] = ["text": text, "senderId": me.id]
        // Members mentioned with "@Name": notified even when the group is muted on their side.
        if !mentions.isEmpty { inner["mentions"] = mentions.map { ["id": $0.id, "n": $0.name] } }
        if let ttl { inner["ttl"] = ttl; inner["deadline"] = ts + ttl * 1000 }
        if let preview { for (k, v) in preview.fields { inner[k] = v } }
        if let replyTo { inner["replyTo"] = replyTo }
        if let poll { inner["poll"] = poll }
        return await sendInner(inner, groupId: gid, members: members, messageId: messageId, ts: ts,
                        me: me, relays: relays)
    }

    // A file or a voice message to the group (GroupManager.encryptGroupFileMessage /
    // encryptGroupVoiceMessage): its fields with the key as "fileEncKey" and an empty IV.
    static func sendFile(_ a: Attachment, caption: String, groupId gid: String, members: [String], messageId: String, ts: Int64,
                         me: Identity, relays: RelayPool, ttl: Int64? = nil) async -> Bool {
        var inner: [String: Any] = ["senderId": me.id, "fileEncKey": a.key ?? "", "fileEncIv": ""]
        if let ttl { inner["ttl"] = ttl; inner["deadline"] = ts + ttl * 1000 }
        if let url = a.url { inner["fileUrl"] = url }
        if a.viewOnce == true { inner["isViewOnce"] = true }
        if a.isVoice {
            inner["isVoice"] = true; inner["voiceDur"] = a.duration ?? 0
        } else {
            for (k, v) in a.fields(caption: caption) where !["fileKey", "hasFile", "groupId", "groupTotal", "groupIndex"].contains(k) { inner[k] = v }
            inner["hasFile"] = true
            // An album: Android's group keys (groupId is the group's own there).
            if let g = a.gridId { inner["mediaGroupId"] = g; inner["mediaGroupTotal"] = a.gridTotal ?? 1; inner["mediaGroupIndex"] = a.gridIndex ?? 0 }
        }
        return await sendInner(inner, groupId: gid, members: members, messageId: messageId, ts: ts, me: me, relays: relays)
    }

    // A view-once message opened (Android group isViewOnceOpenedReceipt): its sender's bubble says so.
    static func sendViewOnceOpened(_ messageId: String, groupId gid: String, members: [String], me: Identity) async -> Bool {
        await sendInner(["isViewOnceOpenedReceipt": true, "messageId": messageId, "senderId": me.id], groupId: gid, members: members,
                        messageId: UUID().uuidString.lowercased(), ts: Int64(TrustedClock.now * 1000), me: me, relays: RelayPool())
    }

    // Read receipt for group messages, to every member (Android sendGroupReadReceipt): each one
    // records it, the author shows "seen".
    static func sendReadReceipt(_ messageIds: [String], groupId gid: String, members: [String], me: Identity) async {
        _ = await sendInner(["isReadReceipt": true, "messageIds": messageIds, "senderId": me.id], groupId: gid, members: members,
                            messageId: UUID().uuidString.lowercased(), ts: Int64(TrustedClock.now * 1000), me: me, relays: RelayPool())
    }

    // Delivery receipt for a group message, to every member as soon as it arrives
    // (CouraInitializer.sendGroupDeliveryReceipt): each one records it, the author shows the ticks.
    static func sendDeliveryReceipt(for messageId: String, groupId gid: String, members: [String],
                                    me: Identity, relays: RelayPool) async {
        _ = await sendInner(["isDeliveryReceipt": true, "messageId": messageId, "senderId": me.id], groupId: gid,
                            members: members, messageId: UUID().uuidString.lowercased(),
                            ts: Int64(TrustedClock.now * 1000), me: me, relays: relays)
    }

    private static func sendInner(_ innerObject: [String: Any], groupId gid: String, members: [String], messageId: String,
                                  ts: Int64, me: Identity, relays: RelayPool) async -> Bool {
        let inner = Data(jsonString(innerObject).utf8)
        let wire: Data
        if let w = try? SignalLock.run({ try couraLsGroupEncrypt(store: me.store, ns: Publisher.ns, me: me.id, groupId: gid, plaintext: inner) }) {
            wire = w
        } else {
            guard let dist = try? distribution(gid, me: me) else { return false }
            for m in members where m != me.id { await sendKey(dist, groupId: gid, to: m, me: me, relays: relays) }
            guard let w = try? SignalLock.run({ try couraLsGroupEncrypt(store: me.store, ns: Publisher.ns, me: me.id, groupId: gid, plaintext: inner) })
            else { return false }
            wire = w
        }
        let blob = wire.base64EncodedString()
        // Every member at once; done as soon as one got it (the tick), the others carry on behind:
        // a single slow member no longer keeps the message on the clock (Android dispatchGroupPayload).
        let targets = members.filter { $0 != me.id }
        guard !targets.isEmpty else { return false }
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let first = FirstSuccess(count: targets.count, cont)
            for m in targets {
                Task {
                    let payload: [String: Any] = ["type": "group_message", "from": me.id, "to": m, "groupId": gid,
                                                  "msg": blob, "senderId": me.id, "id": messageId, "ts": ts]
                    first.report((try? await Messenger.sendPayload(payload, to: m, myPubkeyHex: me.pubkeyHex, privkey: me.privkey,
                                                                   relays: relays)) != nil)
                }
            }
        }
    }

    // Resumes once: true at the first success, false when every send failed.
    private final class FirstSuccess: @unchecked Sendable {
        private let lock = NSLock()
        private var remaining: Int
        private var cont: CheckedContinuation<Bool, Never>?
        init(count: Int, _ cont: CheckedContinuation<Bool, Never>) { remaining = count; self.cont = cont }
        func report(_ ok: Bool) {
            lock.lock()
            remaining -= 1
            let c: CheckedContinuation<Bool, Never>? = (ok || remaining == 0) ? cont : nil
            if c != nil { cont = nil }
            lock.unlock()
            c?.resume(returning: ok)
        }
    }

    // New members, by the administrator (GroupManager.addMembersToGroup): each gets the group with
    // its whole list and my sender key; the members already here get a "joined" notice in the group.
    static func addMembers(_ new: [String], groupId gid: String, name: String, adminId: String, existing: [String],
                           description: String, me: Identity, relays: RelayPool) async {
        guard let dist = try? distribution(gid, me: me) else { return }
        let all = existing + new.filter { !existing.contains($0) }
        let info = await Messenger.groupAnnounce(gid)
        for member in new {
            let created: [String: Any] = [
                "type": "group_created", "from": me.id, "to": member, "groupId": gid, "groupName": name,
                "members": all, "adminId": adminId, "admins": info.admins, "relays": info.relays,
                "description": description, "ts": nowMs(), "id": UUID().uuidString.lowercased(),
            ]
            let notified = (try? await Messenger.sendPayload(created, to: member, myPubkeyHex: me.pubkeyHex, privkey: me.privkey, relays: relays)) != nil
            let keyed = await sendKey(dist, groupId: gid, to: member, me: me, relays: relays)
            if !(notified && keyed) { keepOnboarding([member], groupId: gid) }
            _ = await sendInner(["isMemberJoined": true, "memberId": member], groupId: gid,
                                members: existing.filter { $0 != member }, messageId: UUID().uuidString.lowercased(),
                                ts: nowMs(), me: me, relays: relays)
        }
    }

    // Leaving: every other member is told (GroupManager.notifyMemberLeft), then the group goes from
    // this phone.
    static func notifyLeft(groupId gid: String, members: [String], me: Identity, relays: RelayPool) async {
        await withTaskGroup(of: Void.self) { group in
            for m in members where m != me.id {
                group.addTask {
                    let payload: [String: Any] = ["type": "group-member-left", "from": me.id, "to": m, "groupId": gid,
                                                  "ts": nowMs(), "id": UUID().uuidString.lowercased()]
                    _ = try? await Messenger.sendPayload(payload, to: m, myPubkeyHex: me.pubkeyHex, privkey: me.privkey, relays: relays)
                }
            }
        }
    }

    private static func nowMs() -> Int64 { Int64(TrustedClock.now * 1000) }
}
