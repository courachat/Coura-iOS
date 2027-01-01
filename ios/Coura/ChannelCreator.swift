import SwiftUI

// Channels, creator side (CHANNELS.md, Android ChannelManager.createChannel / createLink /
// publishMeta / publishLinkItem / publishPost and the admission of join packets): a channel made
// here, its permanent link, its meta, text posts, and readers admitted automatically with a
// welcome under the hybrid post-quantum key.
struct ChannelOwn: Codable, Equatable {
    var channelSk: Data
    var staffSk: Data
    var staffPk: String
    var links: [OwnLink]
    var members: [OwnMember]
    var answered: [String] = []        // join packets answered, by throwaway key
    var commentsOpen = true
    var lastJoinScan: Int64 = 0
    // Approval (§6): newcomers wait here until accepted or declined.
    var approve: Bool? = nil
    var pending: [OwnMember]? = nil
    // Removed members and when (§7.3): a link made before that time refuses them.
    var removed: [String: Int64]? = nil
    // Members whose private messages are blocked (they stay in the channel); this device only.
    var dmBlocked: [String]? = nil
    // Each subscriber's arrival and departure (0: still in), for the statistics: pk → [joined, left].
    var history: [String: [Int64]]? = nil
    mutating func noteJoin(_ pk: String, at: Int64) { var h = history ?? [:]; h[pk] = [at, 0]; history = h }
    mutating func noteLeft(_ pk: String, at: Int64) { var h = history ?? [:]; if let j = h[pk], j.count == 2 { h[pk] = [j[0], at] }; history = h }
}
struct OwnLink: Codable, Equatable { var inviteSk: Data; var invitePk: String; var kind: String; var expiresAt: Int64; var closed: Bool; var usedBy: String? = nil; var createdAt: Int64? = nil
    // The administrator who made it (nil: the creator), so removing that administrator closes it.
    var madeBy: String? = nil }
struct OwnMember: Codable, Equatable { var pk: String; var joinedAt: Int64; var pq: Data; var kemCt: Data; var joinTs: Int64 }

@MainActor
enum ChannelCreator {
    static let keepLongest: Int64 = 20 * 365 * 86_400

    private static func ownKey(_ id: String) -> String { "coura.channelOwn." + id }
    static func own(_ id: String) -> ChannelOwn? {
        guard let d = Sealed.fromDefaults(AccountSpace.current.defaults.data(forKey: ownKey(id))) else { return nil }
        return try? JSONDecoder().decode(ChannelOwn.self, from: d)
    }
    static func save(_ id: String, _ o: ChannelOwn) {
        if let d = try? JSONEncoder().encode(o), let s = Sealed.inDefaults(d) { AccountSpace.current.defaults.set(s, forKey: ownKey(id)) }
    }
    static func isMine(_ id: String) -> Bool { own(id) != nil }

    static func retentionSecs(_ code: Int) -> Int64? {
        switch code { case 1: return 30 * 86_400; case 2: return 182 * 86_400; case 3: return 365 * 86_400
                      case 4: return 7 * 86_400; case 5: return 86_400; default: return nil }
    }

    // Its relays, plus (creator side) those it left less than 30 days ago (Android setsOf).
    private static func pool(_ c: ChannelRec) -> RelayPool {
        let current = c.relays.isEmpty ? RelayPool.defaultRelays : c.relays
        guard let old = c.oldRelays, (c.oldRelaysUntil ?? 0) > ChannelEngine.now() else { return RelayPool(relays: current) }
        let previous = old.isEmpty ? RelayPool.defaultRelays : old
        return RelayPool(relays: Array(NSOrderedSet(array: current + previous)) as? [String] ?? current)
    }

    // Creator: my open links published again once a day (Android republishOwnLinks), so a relay that
    // dropped one (retention, pruning) has it back the next day and the link keeps working.
    static func republishOwnLinks(_ id: String) async {
        guard let o = own(id) else { return }
        let key = "coura.channelLinksAt." + id
        let t = ChannelEngine.now()
        guard t - ((AccountSpace.current.defaults.object(forKey: key) as? NSNumber)?.int64Value ?? 0) >= 86_400 else { return }
        for l in o.links where !l.closed && l.madeBy == nil && (l.expiresAt == 0 || l.expiresAt > t) {
            await publishLinkItem(id, invitePk: l.invitePk, closed: false)
        }
        AccountSpace.current.defaults.set(NSNumber(value: t), forKey: key)
    }

    // Creator side (§3.5): the channel follows my relay setting (Android followOwnRelays). The new
    // list goes out in meta and in the open link items, on the old relays too, kept 30 days.
    static func followOwnRelays(_ id: String) async {
        guard var c = ChannelStore.shared.channel(id), let o = own(id) else { return }
        let wanted = GroupStore.ownRelays
        guard Set(wanted) != Set(c.relays) else { return }
        c.oldRelays = c.relays
        c.oldRelaysUntil = ChannelEngine.now() + 30 * 86_400
        c.relays = wanted
        ChannelStore.shared.upsert(c)
        await publishMeta(id)
        for l in o.links where !l.closed { await publishLinkItem(id, invitePk: l.invitePk, closed: false) }
    }

    // A new channel: its keys, meta and permanent link; the link to share.
    static func create(name: String, about: String, retention: Int, comments: Bool, accountSk: Data,
                       roomSecs: Int64 = 0, maxMembers: Int = 0, share: Bool = false, voice: Bool = true, approve: Bool = false) async -> String? {
        let channel = couraChannelRandomKeypair()
        let staff = couraChannelRandomKeypair()
        let contentKey = couraChannelRandomContentKey()
        let t = ChannelEngine.now()
        guard let member = try? couraChannelMemberKeypair(accountSk: accountSk, channelPkHex: channel.publicHex) else { return nil }
        var rec = ChannelRec(id: channel.publicHex, name: name, about: about, memberSk: member.secret, memberPk: member.publicHex,
                             keys: [ChannelKey(g: 0, key: contentKey, from: t)], relays: [], joinState: "member", createdAt: t)
        rec.since = t
        rec.retention = retention
        // An ephemeral room (§15): its end, fixed now; everyone writes, no comments.
        if roomSecs > 0 {
            rec.endsAt = t + roomSecs
            rec.retention = roomSecs <= 86_400 ? 5 : roomSecs <= 7 * 86_400 ? 4 : 1
            rec.maxMembers = maxMembers > 0 ? maxMembers : nil
            rec.share = share; rec.voice = voice
        }
        ChannelStore.shared.upsert(rec)
        save(rec.id, ChannelOwn(channelSk: channel.secret, staffSk: staff.secret, staffPk: staff.publicHex, links: [], members: [], commentsOpen: comments && roomSecs == 0, approve: approve))
        await publishMeta(rec.id)
        return await createLink(rec.id, kind: "permanent", expiresAt: 0)
    }

    static func createLink(_ id: String, kind: String, expiresAt: Int64) async -> String? {
        guard let c = ChannelStore.shared.channel(id), var o = own(id) else { return nil }
        let invite = couraChannelRandomKeypair()
        o.links.append(OwnLink(inviteSk: invite.secret, invitePk: invite.publicHex, kind: kind, expiresAt: expiresAt, closed: false, createdAt: ChannelEngine.now()))
        save(id, o)
        await publishLinkItem(id, invitePk: invite.publicHex, closed: false)
        return (try? couraChannelLinkEncode(link: ChannelLinkFfi(channelPkHex: id, invitePkHex: invite.publicHex, expiresAt: UInt64(expiresAt),
                                                                  name: c.name, wakeId: Data(), relays: Array(c.relays.prefix(3)))))
            .map { c.isRoom ? $0.replacingOccurrences(of: "/channel#", with: "/room#") : $0 }
    }

    // The current permanent link, to share.
    static func permanentLink(_ id: String) -> String? {
        guard let c = ChannelStore.shared.channel(id), let o = own(id), let l = o.links.last(where: { $0.kind == "permanent" && !$0.closed }) else { return nil }
        return (try? couraChannelLinkEncode(link: ChannelLinkFfi(channelPkHex: id, invitePkHex: l.invitePk, expiresAt: 0, name: c.name,
                                                                  wakeId: Data(), relays: Array(c.relays.prefix(3)))))
            .map { c.isRoom ? $0.replacingOccurrences(of: "/channel#", with: "/room#") : $0 }
    }

    private static func keysJson(_ c: ChannelRec) -> [[String: Any]] {
        c.keys.map { ["g": $0.g, "key": $0.key.map { String(format: "%02x", $0) }.joined(), "from": $0.from] }
    }

    // Wraps an item on the channel: the current generation, this week's tag, the weekly staff key (§4.2b).
    static func wrapItem(_ c: ChannelRec, _ o: ChannelOwn, content: String, at: Int64, expiration: Int64?) -> ChannelWrappedFfi? {
        guard let key = c.keys.max(by: { $0.g < $1.g }), let ck = try? couraChannelContentKeys(contentKey: key.key) else { return nil }
        let t = UInt64(ChannelEngine.now())
        guard let tag = try? couraChannelTag(tagKey: ck.tagKey, epoch: couraChannelEpoch(timeSecs: t)) else { return nil }
        // A room's items never outlive it, and its writers keep per-item outer keys (§15).
        let exp = c.endsAt.map { end in min(expiration ?? end, end) } ?? expiration
        guard let w = try? couraChannelWrap(signingSk: o.channelSk, content: content, createdAt: UInt64(at), publishedAt: t, convKey: ck.encKey,
                                            tag: tag, expiration: exp.map { UInt64($0) }, kemCt: nil, staffTagKey: c.isRoom ? nil : ck.tagKey, powBits: 0)
        else { return nil }
        ChannelOuter.note(w, staff: c.isRoom ? nil : (couraChannelEpoch(timeSecs: t), key.g))
        return w
    }

    static func publishMeta(_ id: String) async {
        guard let c = ChannelStore.shared.channel(id), let o = own(id) else { return }
        var meta: [String: Any] = ["t": "meta", "name": c.name, "about": c.about, "retention": c.retention, "since": c.since,
                                   "comments": o.commentsOpen, "reactions": c.reactionsOpen ?? true, "blocked": c.blocked ?? [String](),
                                   "admins": (c.admins ?? []).map { a -> [String: Any] in
                                       var d: [String: Any] = ["pk": a.pk, "from": a.from]
                                       if let u = a.until { d["until"] = u }
                                       if let n = a.name { d["name"] = n }
                                       return d
                                   },
                                   "staff": o.staffPk]
        if !c.relays.isEmpty { meta["relays"] = c.relays }
        if c.multiLang == true, let l = c.aboutLangs, !l.isEmpty { meta["about_langs"] = l }
        if let pic = c.picture, pic.url != nil { meta["picture"] = fileRef(pic) }
        if let set = c.reactionSet, !set.isEmpty { meta["reaction_set"] = set }
        if c.protect == true { meta["protect"] = true }
        if c.multiLang == true { meta["multilang"] = true }
        if c.dmVoice == true { meta["dm_voice"] = true }
        if let l = c.dmLabel, !l.isEmpty { meta["dm_label"] = l }
        if c.sign == true { meta["sign"] = true }
        if o.approve == true { meta["approve"] = true }
        if c.endsAt == nil {
            if c.allowDm ?? true { meta["dm"] = true }
            if c.share == true { meta["share"] = true; if let l = permanentLink(id) { meta["link"] = l } }
            if c.showSubs == true { meta["show_subscribers"] = true; meta["subscribers"] = o.members.count }
        }
        if c.closedByMe == true { meta["closed"] = true }
        if let end = c.endsAt {
            meta["room"] = true; meta["ends_at"] = end; meta["protect"] = true; meta["comments"] = false
            meta["staff_sk"] = o.staffSk.map { String(format: "%02x", $0) }.joined()
            if let m = c.maxMembers { meta["max"] = m }
            if c.voice == false { meta["voice"] = false }
            if c.share == true { meta["share"] = true; meta["link"] = permanentLink(id) ?? "" }
        }
        let t = max(ChannelEngine.now(), c.metaAt + 1)
        guard let w = wrapItem(c, o, content: jsonString(meta), at: t, expiration: t + ChannelEngine.metaTtl) else { return }
        var rec = c; rec.metaAt = t; ChannelStore.shared.upsert(rec)
        _ = await pool(c).publish(Publisher.eventJson(w.outer))
    }

    // The link's state on relays (§3.4): its keys, so it works while this phone is off.
    static func publishLinkItem(_ id: String, invitePk: String, closed: Bool) async {
        guard let c = ChannelStore.shared.channel(id), let o = own(id), let l = o.links.first(where: { $0.invitePk == invitePk }) else { return }
        // A room with a limit gives its keys only through the creator's welcome (§15).
        let full = (c.maxMembers ?? 0) > 0 && o.members.count + 1 >= (c.maxMembers ?? 0)
        let keys: [[String: Any]] = closed || (c.maxMembers ?? 0) > 0 ? [] : keysJson(c)
        var item: [String: Any] = ["t": "link", "closed": closed, "keys": keys, "blocked": [String]()]
        if let end = c.endsAt { item["room"] = true; item["ends_at"] = end }
        if full { item["full"] = true }
        if l.kind == "single" { item["single"] = true; item["used"] = l.usedBy != nil }
        if o.approve == true { item["approval"] = true }
        if !closed {
            item["relays"] = c.relays
            var preview: [String: Any] = ["name": c.name, "about": c.about]
            if c.multiLang == true, let l = c.aboutLangs, !l.isEmpty { preview["about_langs"] = l }
            if let pic = c.picture, pic.url != nil { preview["picture"] = fileRef(pic) }
            if c.showSubs == true { preview["subscribers"] = o.members.count }
            item["preview"] = preview
        }
        let t = UInt64(ChannelEngine.now())
        var expiration = l.expiresAt > 0 ? UInt64(l.expiresAt) : t + UInt64(keepLongest)
        if let end = c.endsAt { expiration = min(expiration, UInt64(end)) }
        guard let linkKey = try? couraChannelLinkKey(invitePkHex: invitePk), let joinTag = try? couraChannelJoinTag(invitePkHex: invitePk),
              let w = try? couraChannelWrap(signingSk: o.channelSk, content: jsonString(item), createdAt: t, publishedAt: t, convKey: linkKey,
                                            tag: joinTag, expiration: expiration, kemCt: nil, staffTagKey: nil, powBits: 0) else { return }
        _ = await pool(c).publish(Publisher.eventJson(w.outer))
    }

    // A text post (§5.1); shown at once, published under the current week's tag.
    static func publishPost(_ id: String, text: String) async -> Bool {
        guard var c = ChannelStore.shared.channel(id), let o = own(id) else { return false }
        let t = max(ChannelEngine.now(), (c.posts.last?.ts ?? 0) + 1)
        let expiration = t + (retentionSecs(c.retention) ?? keepLongest)
        guard let w = wrapItem(c, o, content: jsonString(["t": "post", "text": String(text.prefix(4096))]), at: t, expiration: expiration) else { return false }
        c.posts.append(ChannelPost(id: w.inner.id, text: text, files: [], ts: t))
        ChannelStore.shared.upsert(c)
        return await pool(c).publish(Publisher.eventJson(w.outer)) > 0
    }

    // Every post deleted for every reader (Android deleteAllPosts, "Clear for everyone").
    static func deleteAllPosts(_ id: String) async {
        for p in (ChannelStore.shared.channel(id)?.posts ?? []) where !p.deleted { await deletePost(id, postId: p.id) }
        if var c = ChannelStore.shared.channel(id) { c.unread = 0; ChannelStore.shared.upsert(c) }
    }

    // Deleting a post for every reader (§5.2): the creator any, an administrator its own.
    // Deletion (§5.2), as Android deletePost: gone here at once with its files, even offline; the
    // order to the readers is kept until a relay takes it, then (its author only) relays are asked
    // to erase the post itself (NIP-09). The creator deletes any post, an administrator only its
    // own, except in a room where administrators delete any (§5.7, §15).
    static func deletePost(_ id: String, postId: String) async {
        guard var c = ChannelStore.shared.channel(id), let i = c.posts.firstIndex(where: { $0.id == postId }) else { return }
        let post = c.posts[i]
        let author = post.author ?? id
        guard isMine(id) || author == ChannelSocial.me(c) || (c.isRoom && c.iAmAdmin) else { return }
        FileTransfer.dropFiles(post.files.map { Optional($0) })
        c.posts[i].deleted = true; c.posts[i].text = ""; c.posts[i].files = []
        ChannelStore.shared.upsert(c)
        // Never reached the relays: nothing to take back from them.
        if post.id.hasPrefix("local-") || ["sending", "pending", "failed"].contains(post.status ?? "") { return }
        setDeletionUnsent(id, postId, true)
        _ = await sendPostDeletion(id, postId: postId)
    }

    private static let deletionsKey = "coura.channelDeletionsUnsent"
    private static func setDeletionUnsent(_ id: String, _ postId: String, _ unsent: Bool) {
        let d = AccountSpace.current.defaults, k = id + "|" + postId
        var l = d.stringArray(forKey: deletionsKey) ?? []
        if unsent { if !l.contains(k) { l.append(k) } } else { l.removeAll { $0 == k } }
        d.set(Array(l.suffix(500)), forKey: deletionsKey)
    }

    // The order, then the NIP-09 request for its outer event; off the waiting list once a relay took it.
    private static func sendPostDeletion(_ id: String, postId: String) async -> Bool {
        guard let c = ChannelStore.shared.channel(id) else { return false }
        let t = ChannelEngine.now()
        let sent: Bool
        if c.isRoom {
            sent = await publishRoomItem(c, item: ["t": "delete", "target": postId], at: t)
        } else {
            guard let w = staffWrap(c, content: jsonString(["t": "delete", "target": postId]), at: t,
                                    expiration: t + (retentionSecs(c.retention) ?? keepLongest)) else { return false }
            sent = await pool(c).publish(Publisher.eventJson(w.outer)) > 0
        }
        guard sent else { return false }
        setDeletionUnsent(id, postId, false)
        // Its author only: relays asked to erase the post, signed with the key it went out with (§4.2).
        let author = c.posts.first { $0.id == postId }?.author ?? id
        let signer = own(id)?.channelSk ?? c.memberSk
        if author == ChannelSocial.me(c), let info = ChannelOuter.info(postId) {
            var ev: Event?
            if let epoch = info.epoch, let g = info.g, let key = c.keys.first(where: { $0.g == g }),
               let ck = try? couraChannelContentKeys(contentKey: key.key) {
                ev = try? couraChannelStaffDeletion(signingSk: signer, tagKey: ck.tagKey, epoch: epoch, outerIdHex: info.outer, createdAt: UInt64(t))
            } else {
                ev = try? couraChannelDeletion(signingSk: signer, innerIdHex: postId, outerIdHex: info.outer, createdAt: UInt64(t))
            }
            if let ev { _ = await pool(c).publish(Publisher.eventJson(ev)) }
        }
        return true
    }

    // Deletions made offline: sent at the next sync.
    static func retryDeletions() async {
        for k in AccountSpace.current.defaults.stringArray(forKey: deletionsKey) ?? [] {
            let p = k.split(separator: "|", maxSplits: 1).map(String.init)
            guard p.count == 2 else { continue }
            if ChannelStore.shared.channel(p[0]) == nil { setDeletionUnsent(p[0], p[1], false); continue }
            _ = await sendPostDeletion(p[0], postId: p[1])
        }
    }

    // Admission (§6): every open link's join packets, each answered once with a welcome (all keys)
    // under the hybrid key made from the reader's Kyber key.
    static func admit(_ id: String) async {
        guard let c = ChannelStore.shared.channel(id), var o = own(id) else { return }
        // Timed links a little past their end too: a packet written before it is still answered,
        // a later one refused (Android: ts > expiresAt → "expired").
        let open = o.links.filter { !$0.closed && ($0.expiresAt == 0 || $0.expiresAt > ChannelEngine.now() - 3 * 86_400) }
        let since = max(0, o.lastJoinScan - 3 * 86_400)
        for l in open {
            guard let tag = try? couraChannelJoinTag(invitePkHex: l.invitePk) else { continue }
            let events = await pool(c).query(["kinds": [1059], "#h": [tag], "since": since, "limit": 500])
            for e in events {
                guard let content = e["content"] as? String, content.hasPrefix("1."),
                      let j = try? couraChannelOpenJoin(inviteSk: l.inviteSk, sealed: content),
                      !o.answered.contains(j.ephPubHex), !j.kemPk.isEmpty else { continue }
                o.answered.append(j.ephPubHex)
                let ts = Int64(j.ts)
                // The signed time of writing: one beyond tomorrow is not a real packet (Android).
                if ts > ChannelEngine.now() + 86_400 { continue }
                if let m = o.members.firstIndex(where: { $0.pk == j.memberPkHex }), o.members[m].joinTs >= ts { continue }
                guard let pq = try? couraChannelMemberEncapsulate(channelSk: o.channelSk, memberPkHex: j.memberPkHex, kemPk: j.kemPk) else { continue }
                // Refused readers are told why, under their hybrid key (Android "refused" + reason),
                // instead of waiting for ever.
                let current = o.links.first(where: { $0.invitePk == l.invitePk }) ?? l
                let isMember = o.members.contains(where: { $0.pk == j.memberPkHex })
                var refusal: String?
                if (c.blocked ?? []).contains(j.memberPkHex) { refusal = "blocked" }
                else if current.closed { refusal = "disabled" }
                else if current.expiresAt != 0 && ts > current.expiresAt { refusal = "expired" }
                else if current.kind == "single", let used = current.usedBy, used != j.memberPkHex { refusal = "used" }
                else if let r = o.removed?[j.memberPkHex], (l.createdAt ?? 0) <= r { refusal = "removed" }
                // A full room takes no newcomer (§15).
                else if let max = c.maxMembers, max > 0, !isMember, o.members.count + 1 >= max { refusal = "full" }
                if let refusal {
                    await sendRefused(c, o, memberPk: j.memberPkHex, pq: pq.conv, kemCt: pq.kemCt, reason: refusal)
                    continue
                }
                // A single-use link admits one pseudonym, then says it is used (§3.4).
                if current.kind == "single", current.usedBy == nil, let i = o.links.firstIndex(where: { $0.invitePk == l.invitePk }) {
                    o.links[i].usedBy = j.memberPkHex
                    save(id, o)
                    await publishLinkItem(id, invitePk: l.invitePk, closed: false)
                }
                let now = ChannelEngine.now()
                // Many automatic admissions in the last hour: the next ones wait for the creator, as
                // with approval, and it is told once an hour (Android ADMISSION_SURGE, 30): a flood of
                // fake readers through an open link becomes visible instead of silent.
                let surge = o.approve != true && !isMember && o.members.filter { $0.joinedAt >= now - 3600 }.count >= 30
                // Approval: the newcomer waits for the creator's answer.
                if (o.approve == true || surge) && !isMember {
                    var p = o.pending ?? []
                    p.removeAll { $0.pk == j.memberPkHex }
                    p.append(OwnMember(pk: j.memberPkHex, joinedAt: now, pq: pq.conv, kemCt: pq.kemCt, joinTs: Int64(j.ts)))
                    o.pending = p
                    save(id, o)
                    let surgeKey = "coura.channelSurgeAt." + id
                    let told = (AccountSpace.current.defaults.object(forKey: surgeKey) as? NSNumber)?.int64Value ?? 0
                    if !surge || now - told >= 3600 {
                        if surge { AccountSpace.current.defaults.set(NSNumber(value: now), forKey: surgeKey) }
                        Notifier.shared.message(conversation: id, sender: c.name, text: String(localized: "New request to join", bundle: AppLanguage.bundle), muted: false)
                    }
                    continue
                }
                o.members.removeAll { $0.pk == j.memberPkHex }
                o.members.append(OwnMember(pk: j.memberPkHex, joinedAt: now, pq: pq.conv, kemCt: pq.kemCt, joinTs: Int64(j.ts)))
                o.noteJoin(j.memberPkHex, at: now)
                save(id, o)
                await welcome(c, o, memberPk: j.memberPkHex)
            }
        }
        o.lastJoinScan = ChannelEngine.now()
        save(id, o)
    }

    // Accepted: a member now, with its welcome (a full room takes no one more).
    static func approve(_ id: String, memberPk: String) async {
        guard let c = ChannelStore.shared.channel(id), var o = own(id), let m = o.pending?.first(where: { $0.pk == memberPk }) else { return }
        if let max = c.maxMembers, max > 0, o.members.count + 1 >= max { return }
        o.pending?.removeAll { $0.pk == memberPk }
        var joined = m
        joined.joinedAt = ChannelEngine.now()
        o.members.removeAll { $0.pk == memberPk }
        o.members.append(joined)
        o.noteJoin(memberPk, at: joined.joinedAt)
        save(id, o)
        await welcome(c, o, memberPk: memberPk)
    }

    // A reader told it is refused, and why (blocked, disabled, expired, used, removed, full).
    private static func sendRefused(_ c: ChannelRec, _ o: ChannelOwn, memberPk: String, pq: Data, kemCt: Data, reason: String) async {
        guard let conv = try? couraChannelMemberConv(ownSk: o.channelSk, otherPkHex: memberPk) else { return }
        let t = ChannelEngine.now()
        guard let tag = try? couraChannelMemberTag(memberConv: conv, epoch: couraChannelEpoch(timeSecs: UInt64(t))),
              let w = try? couraChannelWrap(signingSk: o.channelSk, content: jsonString(["t": "refused", "reason": reason]), createdAt: UInt64(t),
                                            publishedAt: UInt64(t), convKey: pq, tag: tag, expiration: nil, kemCt: kemCt, staffTagKey: nil, powBits: 0)
        else { return }
        _ = await pool(c).publish(Publisher.eventJson(w.outer))
    }

    // Declined: told so, under its hybrid key.
    static func decline(_ id: String, memberPk: String) async {
        guard let c = ChannelStore.shared.channel(id), var o = own(id), let m = o.pending?.first(where: { $0.pk == memberPk }),
              let conv = try? couraChannelMemberConv(ownSk: o.channelSk, otherPkHex: memberPk) else { return }
        o.pending?.removeAll { $0.pk == memberPk }
        save(id, o)
        let t = ChannelEngine.now()
        guard let tag = try? couraChannelMemberTag(memberConv: conv, epoch: couraChannelEpoch(timeSecs: UInt64(t))),
              let w = try? couraChannelWrap(signingSk: o.channelSk, content: jsonString(["t": "refused", "reason": "declined"]), createdAt: UInt64(t),
                                            publishedAt: UInt64(t), convKey: m.pq, tag: tag, expiration: nil, kemCt: m.kemCt, staffTagKey: nil, powBits: 0)
        else { return }
        _ = await pool(c).publish(Publisher.eventJson(w.outer))
    }

    // Approval on or off; turning it off accepts those still waiting.
    static func setApproval(_ id: String, on: Bool) async {
        guard var o = own(id) else { return }
        o.approve = on
        save(id, o)
        for l in o.links where !l.closed { await publishLinkItem(id, invitePk: l.invitePk, closed: false) }
        if !on { for m in o.pending ?? [] { await approve(id, memberPk: m.pk) } }
    }

    // One item to one member, on its private conversation with the channel (§5.6).
    @discardableResult
    static func sendToMember(_ c: ChannelRec, _ o: ChannelOwn, memberPk: String, body: [String: Any]) async -> Bool {
        guard let m = o.members.first(where: { $0.pk == memberPk }),
              let conv = try? couraChannelMemberConv(ownSk: o.channelSk, otherPkHex: memberPk) else { return false }
        let t = ChannelEngine.now()
        guard let tag = try? couraChannelMemberTag(memberConv: conv, epoch: couraChannelEpoch(timeSecs: UInt64(t))),
              let w = try? couraChannelWrap(signingSk: o.channelSk, content: jsonString(body), createdAt: UInt64(t), publishedAt: UInt64(t),
                                            convKey: m.pq, tag: tag, expiration: nil, kemCt: m.kemCt, staffTagKey: nil, powBits: 0) else { return false }
        return await pool(c).publish(Publisher.eventJson(w.outer)) > 0
    }

    // A new content key (Android rotateKey): whoever left, was removed or blocked keeps only the
    // old ones. The members still in get the keys; the open links and meta carry them.
    static func rotateKey(_ id: String) async {
        guard var c = ChannelStore.shared.channel(id), let o = own(id) else { return }
        let g = (c.keys.map(\.g).max() ?? -1) + 1
        c.keys.append(ChannelKey(g: g, key: couraChannelRandomContentKey(), from: ChannelEngine.now()))
        ChannelStore.shared.upsert(c)
        let blocked = Set(c.blocked ?? [])
        let body: [String: Any] = ["t": "keys", "keys": keysJson(c)]
        for m in o.members where !blocked.contains(m.pk) { await sendToMember(c, o, memberPk: m.pk, body: body) }
        for l in o.links where !l.closed { await publishLinkItem(id, invitePk: l.invitePk, closed: false) }
        await publishMeta(id)
        clog("CHANNEL", "key generation \(g)")
    }

    // Takes one member out (§7.3): the channel leaves its app, it gets no new key, and the links
    // that exist now refuse it (a link made later lets it back in). Unlike blocking.
    static func removeMember(_ id: String, memberPk: String) async {
        guard var o = own(id), let c = ChannelStore.shared.channel(id) else { return }
        await sendToMember(c, o, memberPk: memberPk, body: ["t": "removed"])
        if (c.admins ?? []).contains(where: { $0.pk == memberPk && $0.until == nil }) { await setAdmin(id, member: memberPk, admin: false) }
        o = own(id) ?? o
        o.members.removeAll { $0.pk == memberPk }
        o.noteLeft(memberPk, at: ChannelEngine.now())
        var r = o.removed ?? [:]; r[memberPk] = ChannelEngine.now(); o.removed = r
        save(id, o)
        await rotateKey(id)
    }

    // Back as a member at once (Android unblockMember): meta and open links stop refusing it, and
    // its app gets every key, those made while it was blocked included.
    static func unblock(_ id: String, member: String) async {
        guard var c = ChannelStore.shared.channel(id), let o = own(id) else { return }
        c.blocked = (c.blocked ?? []).filter { $0 != member }
        ChannelStore.shared.upsert(c)
        await publishMeta(id)
        for l in o.links where !l.closed { await publishLinkItem(id, invitePk: l.invitePk, closed: false) }
        if o.members.contains(where: { $0.pk == member }) {
            await sendToMember(c, o, memberPk: member, body: ["t": "welcome", "keys": keysJson(c), "relays": c.relays])
        }
    }

    // Everyone who joined since then (a wave of newcomers), at once. How many went.
    @discardableResult
    static func removeMembersSince(_ id: String, since: Int64) async -> Int {
        guard var o = own(id), let c = ChannelStore.shared.channel(id) else { return 0 }
        let blocked = Set(c.blocked ?? [])
        let gone = o.members.filter { $0.joinedAt >= since && !blocked.contains($0.pk) }
        guard !gone.isEmpty else { return 0 }
        let t = ChannelEngine.now()
        var r = o.removed ?? [:]
        for m in gone { r[m.pk] = t; o.noteLeft(m.pk, at: t) }
        o.removed = r
        o.members.removeAll { m in gone.contains { $0.pk == m.pk } }
        save(id, o)
        await rotateKey(id)
        return gone.count
    }

    static func setDmBlocked(_ id: String, memberPk: String, blocked: Bool) {
        guard var o = own(id) else { return }
        var b = Set(o.dmBlocked ?? [])
        if blocked { b.insert(memberPk) } else { b.remove(memberPk) }
        o.dmBlocked = Array(b)
        save(id, o)
    }

    private static func welcome(_ c: ChannelRec, _ o: ChannelOwn, memberPk: String) async {
        guard let m = o.members.first(where: { $0.pk == memberPk }), let key = c.keys.max(by: { $0.g < $1.g }),
              let conv = try? couraChannelMemberConv(ownSk: o.channelSk, otherPkHex: memberPk) else { return }
        let t = ChannelEngine.now()
        let day = ((m.joinedAt + 86_399) / 86_400) * 86_400
        var body: [String: Any] = ["t": "welcome", "keys": keysJson(c), "relays": c.relays]
        if let att = try? couraChannelAttest(channelSk: o.channelSk, memberPkHex: memberPk, generation: UInt32(key.g), joinedDay: UInt64(day)) {
            body["att"] = att.base64EncodedString(); body["att_g"] = key.g; body["att_j"] = day
        }
        guard let tag = try? couraChannelMemberTag(memberConv: conv, epoch: couraChannelEpoch(timeSecs: UInt64(t))),
              let w = try? couraChannelWrap(signingSk: o.channelSk, content: jsonString(body), createdAt: UInt64(t), publishedAt: UInt64(t),
                                            convKey: m.pq, tag: tag, expiration: nil, kemCt: m.kemCt, staffTagKey: nil, powBits: 0) else { return }
        _ = await pool(c).publish(Publisher.eventJson(w.outer))
    }

    // A room message, from any member (or the creator): signed with its key, its attestation for
    // the current key inside (§7.4, §15).
    // A poll in a room: a message carrying it (Android publishPoll).
    // A file: one message each, its caption beside it (Android addPendingFilePost).
    static func publishRoomPost(_ id: String, text: String, poll: PollSpec? = nil, replyTo: String? = nil, files: [Attachment] = []) async -> Bool {
        guard var c = ChannelStore.shared.channel(id), c.isRoom else { return false }
        let body = poll?.fallbackText ?? String(text.prefix(4096))
        var item: [String: Any] = ["t": "post"]
        if !body.isEmpty { item["text"] = body }
        if !files.isEmpty { item["files"] = files.map(fileRef) }
        if let poll { item["poll"] = poll.dict }
        if let replyTo { item["reply_to"] = replyTo }
        let lp = files.isEmpty && poll == nil ? await ChannelLinkPreview.make(body, accountSk: Keychain.get(AccountSpace.current.key("coura.privkey"))) : nil
        if let lp { item["lp"] = ChannelLinkPreview.dict(lp) }
        let t = max(ChannelEngine.now(), (c.posts.last?.ts ?? 0) + 1)
        guard let wrapped = roomWrap(c, item: item, at: t) else { return false }
        let (w, remake) = wrapped
        var post = ChannelPost(id: w.inner.id, text: body, files: files, ts: t, author: w.inner.pubkey, poll: poll?.json)
        post.replyTo = replyTo
        post.preview = lp
        post.status = "sending"
        c.posts.append(post)
        ChannelStore.shared.upsert(c)
        let ok = await pool(c).publish(Publisher.eventJson(w.outer), remake: remake) > 0
        if var now = ChannelStore.shared.channel(id), let i = now.posts.firstIndex(where: { $0.id == post.id }) {
            now.posts[i].status = ok ? nil : "failed"
            ChannelStore.shared.upsert(now)
        }
        return ok
    }

    // Any other item of mine in a room (a poll edited or closed): the same wrapping as a message.
    static func publishRoomItem(_ c: ChannelRec, item: [String: Any], at t: Int64) async -> Bool {
        guard let wrapped = roomWrap(c, item: item, at: t) else { return false }
        let (w, remake) = wrapped
        return await pool(c).publish(Publisher.eventJson(w.outer), remake: remake) > 0
    }

    // A room item from me, a member or the creator: signed with my key, my attestation for the
    // current key inside for a member (§7.4, §15); with the same item remade with proof of work when
    // a flooded relay asks for it (§7.5).
    static func roomWrap(_ c: ChannelRec, item given: [String: Any], at t: Int64)
        -> (ChannelWrappedFfi, @Sendable (UInt8) -> [String: Any]?)? {
        guard c.isRoom, let key = c.keys.max(by: { $0.g < $1.g }),
              let ck = try? couraChannelContentKeys(contentKey: key.key) else { return nil }
        let mine = own(c.id)
        var item = given
        if mine == nil {
            guard let a = c.atts?[String(key.g)], let bar = a.firstIndex(of: "|") else {
                Toast.shared.show(String(localized: "Waiting for approval…", bundle: AppLanguage.bundle)); return nil
            }
            item["att"] = String(a[..<bar]); item["att_j"] = Int64(a[a.index(after: bar)...]) ?? 0
        }
        let signer = mine?.channelSk ?? c.memberSk
        let published = UInt64(ChannelEngine.now()), content = jsonString(item), encKey = ck.encKey
        guard let end = c.endsAt, t < end,
              let tag = try? couraChannelTag(tagKey: ck.tagKey, epoch: couraChannelEpoch(timeSecs: published)),
              let w = try? couraChannelWrap(signingSk: signer, content: content, createdAt: UInt64(t), publishedAt: published,
                                            convKey: encKey, tag: tag, expiration: UInt64(end), kemCt: nil, staffTagKey: nil, powBits: 0) else { return nil }
        ChannelOuter.note(w, staff: nil)
        return (w, { bits in
            (try? couraChannelWrap(signingSk: signer, content: content, createdAt: UInt64(t), publishedAt: published,
                                   convKey: encKey, tag: tag, expiration: UInt64(end), kemCt: nil, staffTagKey: nil, powBits: bits)).map { Publisher.eventJson($0.outer) }
        })
    }
}

// "New channel" (Android NewChannelScreen): name, description, how long posts last, comments.
struct NewChannelView: View {
    let onCreated: (String) -> Void
    @EnvironmentObject var account: Account
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var about = ""
    @State private var retention = 3
    @State private var comments = true
    @State private var creating = false
    private let durations: [(Int, LocalizedStringKey)] = [(5, "24 hours"), (4, "7 days"), (1, "30 days"), (2, "6 months"), (3, "1 year"), (0, "As long as possible")]

    var body: some View {
        let can = !name.trimmingCharacters(in: .whitespaces).isEmpty && !creating
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 4) {
                    Button { dismiss() } label: { Image(systemName: "xmark").font(.system(size: 18, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 32, height: 32) }
                    Text("New channel").font(roboto(17, .bold)).foregroundStyle(Palette.textWhite)
                    Spacer()
                    Button(action: create) {
                        HStack(spacing: 8) {
                            if creating { ProgressView().tint(.white).scaleEffect(0.7); Text("ctx.channel.creating") } else { Text("Create →") }
                        }
                        .font(roboto(14, .semibold)).foregroundStyle(can || creating ? .white : Palette.textMuted)
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .background(Capsule().fill(can || creating ? Palette.appAccent : Palette.border))
                    }
                    .disabled(!can)
                    .accessibilityIdentifier("createChannel")
                }
                .padding(.vertical, 16)
                field($name, "Channel name", 64, lines: 1...1)
                field($about, "Description (optional)", 512, lines: 1...6)
                Text("Post duration").font(roboto(15, .semibold)).foregroundStyle(Palette.textWhite)
                ForEach(durations, id: \.0) { code, label in
                    HStack(spacing: 0) {
                        MaterialRadio(selected: retention == code)
                        Text(label).font(roboto(15)).foregroundStyle(Palette.textWhite)
                        Spacer()
                    }
                    .contentShape(Rectangle()).onTapGesture { retention = code }
                }
                Text("Public servers may delete posts earlier.").font(roboto(12)).foregroundStyle(Palette.textMuted)
                HStack {
                    Text("Allow comments").font(roboto(15)).foregroundStyle(Palette.textWhite)
                    Spacer()
                    CouraSwitch(isOn: $comments)
                }
                Text("Invite-only: only people with the link can join the channel. If the link leaks, change it.")
                    .font(roboto(13)).foregroundStyle(Palette.textMuted).lineSpacing(4)
            }
            .padding(.horizontal, 20).padding(.bottom, 24)
        }
        .background(Palette.bgDark2.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }

    // Android Field: a 1 pt border, no fill.
    private func field(_ text: Binding<String>, _ hint: LocalizedStringKey, _ max: Int, lines: ClosedRange<Int>) -> some View {
        TextField("", text: Binding(get: { text.wrappedValue }, set: { text.wrappedValue = String($0.prefix(max)) }),
                  prompt: Text(hint).foregroundColor(Palette.textMuted), axis: lines.upperBound > 1 ? .vertical : .horizontal)
            .font(roboto(15)).foregroundStyle(Palette.textWhite).lineLimit(lines)
            .padding(.horizontal, 14).padding(.vertical, 12)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Palette.border, lineWidth: 1))
    }

    private func create() {
        guard let sk = account.privateKey() else { return }
        creating = true
        Task {
            if let _ = await ChannelCreator.create(name: name.trimmingCharacters(in: .whitespaces), about: about.trimmingCharacters(in: .whitespacesAndNewlines),
                                                  retention: retention, comments: comments, accountSk: sk),
               let id = ChannelStore.shared.channels.last?.id {
                onCreated(id)
            } else {
                creating = false
                Toast.shared.show(String(localized: "Couldn't create the channel. Check your connection.", bundle: AppLanguage.bundle))
            }
        }
    }
}

// Material's radio button: a 2 pt ring, a 10 pt dot when chosen, in its 48 pt touch area.
struct MaterialRadio: View {
    let selected: Bool
    var body: some View {
        ZStack {
            Circle().stroke(selected ? Palette.appAccent : Palette.textMuted, lineWidth: 2).frame(width: 18, height: 18)
            if selected { Circle().fill(Palette.appAccent).frame(width: 10, height: 10) }
        }
        .frame(width: 48, height: 48)
    }
}

// Where an item this phone published went out (Android "channel-outer-<id>"): its outer event and,
// when it went out under the weekly staff key (§4.2b), that key's week and generation, so its author
// can later ask relays to erase it (NIP-09).
@MainActor
enum ChannelOuter {
    private static let key = "coura.channelOuter"
    static func note(_ w: ChannelWrappedFfi, staff: (epoch: UInt64, g: Int)?) {
        var d = (AccountSpace.current.defaults.dictionary(forKey: key) as? [String: String]) ?? [:]
        d[w.inner.id] = w.outer.id + (staff.map { "|\($0.epoch)|\($0.g)" } ?? "")
        if d.count > 3000 { d = Dictionary(uniqueKeysWithValues: d.prefix(2500).map { ($0.key, $0.value) }) }
        AccountSpace.current.defaults.set(d, forKey: key)
    }
    static func info(_ inner: String) -> (outer: String, epoch: UInt64?, g: Int?)? {
        guard let v = (AccountSpace.current.defaults.dictionary(forKey: key) as? [String: String])?[inner] else { return nil }
        let p = v.split(separator: "|").map(String.init)
        guard let outer = p.first, outer.count == 64 else { return nil }
        return (outer, p.count > 1 ? UInt64(p[1]) : nil, p.count > 2 ? Int(p[2]) : nil)
    }
}
