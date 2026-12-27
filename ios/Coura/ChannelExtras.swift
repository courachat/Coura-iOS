import SwiftUI

// A channel's picture (§5.3 "picture"): a file reference in meta, fetched once and kept here; the
// creator picks it (cropped like a profile photo, metadata gone) and it goes out with meta.
@MainActor
enum ChannelPictures {
    private static var fetching = Set<String>()

    static func fetch(_ channelId: String, _ pic: Attachment) {
        guard !fetching.contains(channelId), let url = pic.url, let key = pic.key.flatMap({ Data(base64Encoded: $0) }) else { return }
        fetching.insert(channelId)
        Task {
            defer { fetching.remove(channelId) }
            guard let body = await FileTransfer.download(url), let data = try? FileTransfer.open(body, key: key),
                  let local = FileTransfer.store(data, id: "chpic-" + channelId + "-" + String(url.hashValue & 0xffff), ext: "jpg"),
                  var c = ChannelStore.shared.channel(channelId), c.picture?.url == url else { return }
            c.picture?.local = local
            ChannelStore.shared.upsert(c)
        }
    }

    static func image(_ c: ChannelRec?) -> UIImage? {
        guard let u = c?.picture?.localURL, let d = try? Data(contentsOf: u) else { return nil }
        return UIImage(data: d)
    }

    // The creator's new picture: uploaded, then meta republished with it.
    static func set(_ channelId: String, image: UIImage, accountSk: Data) async -> Bool {
        guard let jpeg = ProfilePhotos.compress(image, maxSide: 640, quality: 0.85), let sealed = try? FileTransfer.seal(jpeg),
              let url = await FileTransfer.upload(sealed.body, accountSk: accountSk), var c = ChannelStore.shared.channel(channelId) else { return false }
        let local = FileTransfer.store(jpeg, id: "chpic-" + channelId + "-" + String(url.hashValue & 0xffff), ext: "jpg")
        c.picture = Attachment(kind: "image", name: "picture.jpg", mime: "image/jpeg", size: Int64(jpeg.count), url: url,
                               key: sealed.key.base64EncodedString(), inline: nil, local: local, duration: nil, width: 640, height: 640)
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
            channelAvatar(name, size)
        }
    }
}

extension ChannelCreator {
    // A file reference of a post (§5.1).
    static func fileRef(_ a: Attachment) -> [String: Any] {
        var f: [String: Any] = ["type": a.kind == "image" || a.kind == "video" || a.kind == "audio" || a.kind == "audiofile" ? a.kind : "file",
                                "url": a.url ?? "", "key": a.key ?? "", "name": a.name, "mime": a.mime, "size": a.size]
        if let w = a.width, let h = a.height { f["w"] = w; f["h"] = h }
        if let d = a.duration { f["dur"] = d }
        return f
    }

    // A post with files (and a caption), or a poll; shown at once, then published.
    static func publishItem(_ id: String, text: String, files: [Attachment] = [], poll: PollSpec? = nil) async -> Bool {
        guard var c = ChannelStore.shared.channel(id), let o = own(id) else { return false }
        let t = max(ChannelEngine.now(), (c.posts.last?.ts ?? 0) + 1)
        let expiration = c.endsAt ?? (t + (retentionSecs(c.retention) ?? keepLongest))
        var item: [String: Any] = ["t": "post"]
        let body = poll?.fallbackText ?? String(text.prefix(4096))
        if !body.isEmpty { item["text"] = body }
        if !files.isEmpty { item["files"] = files.map(fileRef) }
        if let poll { item["poll"] = poll.dict }
        guard let w = wrapItem(c, o, content: jsonString(item), at: t, expiration: expiration) else { return false }
        c.posts.append(ChannelPost(id: w.inner.id, text: body, files: files, ts: t, author: id, poll: poll?.json))
        ChannelStore.shared.upsert(c)
        return await RelayPool(relays: c.relays.isEmpty ? RelayPool.defaultRelays : c.relays).publish(Publisher.eventJson(w.outer)) > 0
    }

    // One post's comments closed or opened again, for every reader.
    static func setPostComments(_ id: String, postId: String, open: Bool) async {
        guard var c = ChannelStore.shared.channel(id), let o = own(id), let i = c.posts.firstIndex(where: { $0.id == postId }) else { return }
        c.posts[i].commentsClosed = !open
        ChannelStore.shared.upsert(c)
        let t = ChannelEngine.now()
        guard let w = wrapItem(c, o, content: jsonString(["t": "comments", "post": postId, "open": open]), at: t,
                               expiration: c.endsAt ?? (t + (retentionSecs(c.retention) ?? keepLongest))) else { return }
        _ = await RelayPool(relays: c.relays.isEmpty ? RelayPool.defaultRelays : c.relays).publish(Publisher.eventJson(w.outer))
    }

    // The author closes its poll for everyone.
    static func closePoll(_ id: String, postId: String) async {
        guard var c = ChannelStore.shared.channel(id), let o = own(id), let i = c.posts.firstIndex(where: { $0.id == postId }),
              var spec = PollSpec.parse(json: c.posts[i].poll) else { return }
        let t = ChannelEngine.now()
        spec.closedAt = t
        c.posts[i].poll = spec.json
        ChannelStore.shared.upsert(c)
        guard let w = wrapItem(c, o, content: jsonString(["t": "poll_close", "target": postId]), at: t,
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
