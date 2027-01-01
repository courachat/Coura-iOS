import SwiftUI

// A channel's picture (§5.3 "picture"): a file reference in meta, fetched once and kept here; the
// creator picks it (cropped like a profile photo, metadata gone) and it goes out with meta.
@MainActor
enum ChannelPictures {
    private static var fetching = Set<String>()

    static func fetch(_ channelId: String, _ pic: Attachment) {
        let job = AccountSpace.current.id + "|" + channelId
        // Never from a server the channel's author chose (Android isAutoDownloadHost): it would see
        // who follows the channel.
        guard !fetching.contains(job), let url = pic.url, FileTransfer.isAutoDownloadHost(url),
              let key = pic.key.flatMap({ Data(base64Encoded: $0) }) else { return }
        fetching.insert(job)
        Task {
            defer { fetching.remove(job) }
            guard let body = await FileTransfer.download(url), let data = try? FileTransfer.open(body, key: key),
                  let local = FileTransfer.store(data, id: "chpic-" + channelId + "-" + String(url.hashValue & 0xffff), ext: "jpg"),
                  var c = ChannelStore.shared.channel(channelId), c.picture?.url == url else { return }
            c.picture?.local = local
            ChannelStore.shared.upsert(c)
        }
    }

    // Decoded once per file: the chats list draws them at every redraw.
    private static var cache: [String: UIImage] = [:]
    static func image(_ c: ChannelRec?) -> UIImage? {
        guard let u = c?.picture?.localURL else { return nil }
        if let img = cache[u.path] { return img }
        guard let d = try? Data(contentsOf: u), let img = UIImage(data: d) else { return nil }
        cache[u.path] = img
        return img
    }

    // The creator's new picture: uploaded, then meta republished with it.
    static func set(_ channelId: String, image: UIImage, accountSk: Data) async -> Bool {
        guard let jpeg = ProfilePhotos.compress(image, maxSide: 512, quality: 0.85), let sealed = try? FileTransfer.seal(jpeg),
              let url = await FileTransfer.upload(sealed.body, accountSk: accountSk), var c = ChannelStore.shared.channel(channelId) else { return false }
        let local = FileTransfer.store(jpeg, id: "chpic-" + channelId + "-" + String(url.hashValue & 0xffff), ext: "jpg")
        c.picture = Attachment(kind: "image", name: "picture.jpg", mime: "image/jpeg", size: Int64(jpeg.count), url: url,
                               key: sealed.key.base64EncodedString(), inline: nil, local: local, duration: nil,
                               width: Int(UIImage(data: jpeg)?.size.width ?? 512), height: Int(UIImage(data: jpeg)?.size.height ?? 512))
        ChannelStore.shared.upsert(c)
        await ChannelCreator.publishMeta(channelId)
        return true
    }
}

// The picture when there is one, else the colored initial.
struct ChannelAvatarView: View {
    let channel: ChannelRec?
    let name: String
    let size: CGFloat
    @ObservedObject var store = ChannelStore.shared
    var body: some View {
        if let img = ChannelPictures.image(store.channel(channel?.id ?? "") ?? channel) {
            Image(uiImage: img).resizable().scaledToFill().frame(width: size, height: size).clipShape(Circle())
        } else {
            channelAvatar(name, size, id: channel?.id ?? "", room: (store.channel(channel?.id ?? "") ?? channel)?.isRoom == true)
        }
    }
}

extension ChannelCreator {
    // A link closed for good (its item republished closed); for the permanent one, a new one
    // replaces it (Change link).
    static func closeLink(_ id: String, invitePk: String, replace: Bool = false) async -> String? {
        guard var o = own(id), let i = o.links.firstIndex(where: { $0.invitePk == invitePk }) else { return nil }
        o.links[i].closed = true
        let kind = o.links[i].kind
        save(id, o)
        await publishLinkItem(id, invitePk: invitePk, closed: true)
        return replace ? await createLink(id, kind: kind, expiresAt: 0) : nil
    }

    static func linkString(_ id: String, _ l: OwnLink) -> String? {
        guard let c = ChannelStore.shared.channel(id) else { return nil }
        return (try? couraChannelLinkEncode(link: ChannelLinkFfi(channelPkHex: id, invitePkHex: l.invitePk, expiresAt: UInt64(max(0, l.expiresAt)),
                                                                  name: c.name, wakeId: Data(), relays: Array(c.relays.prefix(3)))))
            .map { c.isRoom ? $0.replacingOccurrences(of: "/channel#", with: "/room#") : $0 }
    }
    // The creator, or a current administrator (§5.7).
    static func isStaff(_ c: ChannelRec) -> Bool { isMine(c.id) || (!c.isRoom && c.iAmAdmin) }

    // An item on the channel from the staff: the creator with the channel key, an administrator
    // with its pseudonym and attestation; both from their weekly outer key (§4.2b).
    static func staffWrap(_ c: ChannelRec, content: String, at: Int64, expiration: Int64?) -> ChannelWrappedFfi? {
        if let o = own(c.id) { return wrapItem(c, o, content: content, at: at, expiration: expiration) }
        guard c.iAmAdmin, let key = c.keys.max(by: { $0.g < $1.g }), let ck = try? couraChannelContentKeys(contentKey: key.key),
              var item = try? JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any],
              let a = c.atts?[String(key.g)], let bar = a.firstIndex(of: "|") else { return nil }
        item["att"] = String(a[..<bar]); item["att_j"] = Int64(a[a.index(after: bar)...]) ?? 0
        let t = UInt64(ChannelEngine.now())
        guard let tag = try? couraChannelTag(tagKey: ck.tagKey, epoch: couraChannelEpoch(timeSecs: t)) else { return nil }
        guard let w = try? couraChannelWrap(signingSk: c.memberSk, content: jsonString(item), createdAt: UInt64(at), publishedAt: t, convKey: ck.encKey,
                                            tag: tag, expiration: expiration.map { UInt64($0) }, kemCt: nil, staffTagKey: ck.tagKey, powBits: 0)
        else { return nil }
        ChannelOuter.note(w, staff: (couraChannelEpoch(timeSecs: t), key.g))
        return w
    }

    // Naming or removing an administrator: the entry in meta (kept with its end), and the
    // member told on its private channel (§5.6, §5.7).
    static func setAdmin(_ id: String, member: String, admin: Bool) async {
        guard var c = ChannelStore.shared.channel(id), let o = own(id), let m = o.members.first(where: { $0.pk == member }),
              let conv = try? couraChannelMemberConv(ownSk: o.channelSk, otherPkHex: member) else { return }
        let t = ChannelEngine.now()
        var admins = c.admins ?? []
        if admin {
            guard admins.filter({ $0.until == nil }).count < 20 else { return }
            admins.removeAll { $0.pk == member && $0.until == nil }
            admins.append(ChannelAdmin(pk: member, from: t, until: nil, name: nil))
        } else if let i = admins.firstIndex(where: { $0.pk == member && $0.until == nil }) {
            admins[i].until = t
        } else { return }
        c.admins = admins
        ChannelStore.shared.upsert(c)
        await publishMeta(id)
        var item: [String: Any] = admin ? ["t": "admin", "since": t, "relays": c.relays, "staff_sk": o.staffSk.map { String(format: "%02x", $0) }.joined()]
                                         : ["t": "unadmin", "until": t]
        if admin, let link = permanentLink(id) { item["link"] = link }
        _ = m; _ = conv
        await sendToMember(id, member: member, item: item)
        guard !admin else { return }
        // A removed administrator stops reading new receipts (§5.9): a new staff key, in meta and to
        // the remaining administrators; the links it made close (Android removeAdmin / rotateStaffKey).
        let staff = couraChannelRandomKeypair()
        guard var o2 = own(id) else { return }
        o2.staffSk = staff.secret
        o2.staffPk = staff.publicHex
        var closing: [String] = []
        for i in o2.links.indices where o2.links[i].madeBy == member && !o2.links[i].closed {
            o2.links[i].closed = true
            closing.append(o2.links[i].invitePk)
        }
        save(id, o2)
        await publishMeta(id)
        let staffItem: [String: Any] = ["t": "staff", "staff_sk": staff.secret.map { String(format: "%02x", $0) }.joined()]
        for a in admins where a.until == nil { await sendToMember(id, member: a.pk, item: staffItem) }
        for pk in closing { await publishLinkItem(id, invitePk: pk, closed: true) }
    }

    // An item to one member on its private channel (§5.6), signed with the channel key.
    static func sendToMember(_ id: String, member: String, item: [String: Any]) async {
        guard let c = ChannelStore.shared.channel(id), let o = own(id), let m = o.members.first(where: { $0.pk == member }),
              let conv = try? couraChannelMemberConv(ownSk: o.channelSk, otherPkHex: member) else { return }
        let t = ChannelEngine.now()
        guard let tag = try? couraChannelMemberTag(memberConv: conv, epoch: couraChannelEpoch(timeSecs: UInt64(t))),
              let w = try? couraChannelWrap(signingSk: o.channelSk, content: jsonString(item), createdAt: UInt64(t), publishedAt: UInt64(t),
                                            convKey: m.pq, tag: tag, expiration: nil, kemCt: nil, staffTagKey: nil, powBits: 0) else { return }
        _ = await RelayPool(relays: c.relays.isEmpty ? RelayPool.defaultRelays : c.relays).publish(Publisher.eventJson(w.outer))
    }

    // Blocking a member (§7.2, by the creator here): its comments hidden everywhere through meta.
    static func block(_ id: String, member: String) async {
        guard var c = ChannelStore.shared.channel(id), isMine(id) else { return }
        var b = c.blocked ?? []
        if !b.contains(member) { b.append(member) }
        c.blocked = b
        ChannelStore.shared.upsert(c)
        // A new key the blocked member does not get (Android blockMember).
        await rotateKey(id)
    }
    // A file reference of a post (§5.1).
    static func fileRef(_ a: Attachment) -> [String: Any] {
        var f: [String: Any] = ["type": a.kind == "image" || a.kind == "video" || a.kind == "audio" || a.kind == "audiofile" ? a.kind : "file",
                                "url": a.url ?? "", "key": a.key ?? "", "name": a.name, "mime": a.mime, "size": a.size]
        if let w = a.width, let h = a.height { f["w"] = w; f["h"] = h }
        if let d = a.duration { f["dur"] = d }
        // View-once (Android "vo"), never for a document; else the tiny preview of a photo or video.
        if a.viewOnce == true && a.kind != "file" { f["vo"] = true }
        else if let t = a.thumb, a.kind == "image" || a.kind == "video" { f["thumb"] = t }
        return f
    }

    // A post with files (and a caption), or a poll; shown at once, then published.
    static func publishItem(_ id: String, text: String, files: [Attachment] = [], poll: PollSpec? = nil,
                            lang: String? = nil, langs: [String: String] = [:]) async -> Bool {
        guard var c = ChannelStore.shared.channel(id), isStaff(c) else { return false }
        let t = max(ChannelEngine.now(), (c.posts.last?.ts ?? 0) + 1)
        let expiration = c.endsAt ?? (t + (retentionSecs(c.retention) ?? keepLongest))
        var item: [String: Any] = ["t": "post"]
        let body = poll?.fallbackText ?? String(text.prefix(20000))
        if !body.isEmpty { item["text"] = body }
        if !files.isEmpty { item["files"] = files.map(fileRef) }
        if let poll { item["poll"] = poll.dict }
        if let lang { item["lang"] = lang }
        let langs = cleanPostLangs(langs)
        if !langs.isEmpty { item["langs"] = langs }
        // A text post with a link: its preview, made by its author (Android "lp").
        let lp = files.isEmpty && poll == nil ? await ChannelLinkPreview.make(body, accountSk: ChannelLong.uploadKey(c)) : nil
        if let lp { item["lp"] = ChannelLinkPreview.dict(lp) }
        // Too long for one item: the text and its versions go to a file (§5.1).
        guard await ChannelLong.move(&item, accountSk: ChannelLong.uploadKey(c)) else { return false }
        guard let w = staffWrap(c, content: jsonString(item), at: t, expiration: expiration) else { return false }
        c.posts.append(ChannelPost(id: w.inner.id, text: body, files: files, ts: t, author: w.inner.pubkey, poll: poll?.json,
                                   lang: lang, langs: langs.isEmpty ? nil : langs))
        c.posts[c.posts.count - 1].preview = lp
        ChannelStore.shared.upsert(c)
        return await RelayPool(relays: c.relays.isEmpty ? RelayPool.defaultRelays : c.relays).publish(Publisher.eventJson(w.outer)) > 0
    }

    // The creator or an administrator pins or unpins a post for every reader (dur: seconds, 0: always).
    static func pinPost(_ id: String, postId: String, pinned: Bool, dur: Int64 = 0) async {
        guard var c = ChannelStore.shared.channel(id), isStaff(c), let post = c.posts.first(where: { $0.id == postId }) else { return }
        let t = ChannelEngine.now()
        guard let w = staffWrap(c, content: jsonString(["t": "pin", "target": postId, "pin": pinned, "dur": dur]), at: t,
                               expiration: c.endsAt ?? (post.ts + (retentionSecs(c.retention) ?? keepLongest))) else { return }
        guard await RelayPool(relays: c.relays.isEmpty ? RelayPool.defaultRelays : c.relays).publish(Publisher.eventJson(w.outer)) > 0 else {
            Toast.shared.show("⚠ Unstable connection — try again"); return
        }
        c = ChannelStore.shared.channel(id) ?? c
        c.applyPin(postId, pinned: pinned, at: t * 1000, dur: dur)
        ChannelStore.shared.upsert(c)
    }

    // One post's comments closed or opened again, for every reader.
    static func setPostComments(_ id: String, postId: String, open: Bool) async {
        guard var c = ChannelStore.shared.channel(id), let i = c.posts.firstIndex(where: { $0.id == postId }) else { return }
        c.posts[i].commentsClosed = !open
        ChannelStore.shared.upsert(c)
        let t = ChannelEngine.now()
        guard let w = staffWrap(c, content: jsonString(["t": "comments", "post": postId, "open": open]), at: t,
                               expiration: c.endsAt ?? (t + (retentionSecs(c.retention) ?? keepLongest))) else { return }
        _ = await RelayPool(relays: c.relays.isEmpty ? RelayPool.defaultRelays : c.relays).publish(Publisher.eventJson(w.outer))
    }

    // The author closes its poll for everyone.
    static func closePoll(_ id: String, postId: String) async {
        guard var c = ChannelStore.shared.channel(id), let i = c.posts.firstIndex(where: { $0.id == postId }),
              var spec = PollSpec.parse(json: c.posts[i].poll) else { return }
        let t = ChannelEngine.now()
        spec.closedAt = t
        c.posts[i].poll = spec.json
        ChannelStore.shared.upsert(c)
        // In a room, its author closes it like any of their items.
        if c.isRoom { _ = await publishRoomItem(c, item: ["t": "poll_close", "target": postId], at: t); return }
        guard let w = staffWrap(c, content: jsonString(["t": "poll_close", "target": postId]), at: t,
                               expiration: c.endsAt ?? (t + (retentionSecs(c.retention) ?? keepLongest))) else { return }
        _ = await RelayPool(relays: c.relays.isEmpty ? RelayPool.defaultRelays : c.relays).publish(Publisher.eventJson(w.outer))
    }

    // Comments for the whole channel, from its settings (meta).
    static func setComments(_ id: String, open: Bool) async {
        guard var o = own(id) else { return }
        o.commentsOpen = open
        save(id, o)
        if var c = ChannelStore.shared.channel(id) { c.commentsOpen = open; ChannelStore.shared.upsert(c) }
        await publishMeta(id)
    }

    static func setReactions(_ id: String, open: Bool) async {
        guard var c = ChannelStore.shared.channel(id) else { return }
        c.reactionsOpen = open
        ChannelStore.shared.upsert(c)
        await publishMeta(id)
    }
}

// A post's other-language versions (§5.1, Android cleanLangs): codes of 2 or 3 letters, at most 19,
// empty texts dropped, each at most 20 000 characters. Sent and received alike.
func cleanPostLangs(_ langs: [String: String]) -> [String: String] {
    var out: [String: String] = [:]
    for (k, v) in langs.sorted(by: { $0.key < $1.key }) {
        let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
        guard k.range(of: "^[a-z]{2,3}$", options: .regularExpression) != nil, !t.isEmpty, out.count < 19 else { continue }
        out[k] = String(t.prefix(20000))
    }
    return out
}
