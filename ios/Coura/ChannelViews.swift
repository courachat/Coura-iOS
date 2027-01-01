import SwiftUI
import CryptoKit

// Post receipts and views (CHANNELS.md §5.9, Android sendViewReceipts / processViews): readers
// acknowledge posts anonymously — a per-post token from their pseudonym's view key, in an event
// signed by a fresh key and sealed to the channel's staff key, under the week's view tag. The
// creator and administrators count distinct tokens: two ticks once received, the number of views.
@MainActor
enum ChannelViews {
    private static let cap = 200

    private static func hmac(_ key: Data, _ parts: [Data]) -> Data {
        var h = HMAC<SHA256>(key: SymmetricKey(data: key))
        for p in parts { h.update(data: p) }
        return Data(h.finalize())
    }

    // HKDF-SHA256 to 32 bytes with the core's channel salt.
    private static func hkdf(_ ikm: Data, _ info: String) -> Data {
        let prk = hmac(Data("coura-channel-v1".utf8), [ikm])
        return hmac(prk, [Data(info.utf8), Data([1])])
    }

    static func token(_ memberSk: Data, post: String) -> String {
        let key = hkdf(memberSk, "COURA-CHANNEL-VIEW-V1")
        return hmac(key, [Data("COURA-CHANNEL-VIEW-TOKEN-V1".utf8), Data(hexString: post) ?? Data()]).map { String(format: "%02x", $0) }.joined()
    }

    static func viewTag(_ tagKey: Data, _ epoch: UInt64) -> String {
        var e = Data(); withUnsafeBytes(of: epoch.bigEndian) { e.append(contentsOf: $0) }
        return hmac(tagKey, [Data("COURA-CHANNEL-VIEW-TAG-V1".utf8), e]).map { String(format: "%02x", $0) }.joined()
    }

    // What this reader already acknowledged, per channel.
    private static func ackKey(_ id: String, _ kind: String) -> String { "coura.channelAck." + kind + "." + id }
    private static func acked(_ id: String, _ kind: String) -> Set<String> { Set(AccountSpace.current.defaults.stringArray(forKey: ackKey(id, kind)) ?? []) }
    private static func setAcked(_ id: String, _ kind: String, _ s: Set<String>) { AccountSpace.current.defaults.set(Array(s.suffix(2000)), forKey: ackKey(id, kind)) }
    private static var seenHere: [String: Set<String>] = [:]

    // A view-once post of someone else opened here (rooms): told once in the next receipt.
    private static func openedKey(_ id: String) -> String { "coura.channelOpened." + id }
    static func markOpened(_ id: String, post: String) {
        var l = AccountSpace.current.defaults.stringArray(forKey: openedKey(id)) ?? []
        if !l.contains(post) { l.append(post); AccountSpace.current.defaults.set(Array(l.suffix(200)), forKey: openedKey(id)) }
    }

    // A post shown on screen.
    static func markSeen(_ id: String, post: String) {
        seenHere[AccountSpace.current.id + "|" + id, default: []].insert(post)
    }

    // Reader side: one receipt with what is new since the last one.
    static func send(_ id: String) async {
        guard let c = ChannelStore.shared.channel(id), !ChannelCreator.isMine(id) || c.isRoom, let staff = c.staffPk,
              let key = c.keys.max(by: { $0.g < $1.g }), let ck = try? couraChannelContentKeys(contentKey: key.key) else { return }
        let me = ChannelSocial.me(c)
        let posts = c.posts.filter { !$0.deleted && ($0.author ?? id) != me && $0.id.count == 64 }
        let recvDone = acked(id, "recv"), seenDone = acked(id, "seen")
        let seenNow = seenHere[AccountSpace.current.id + "|" + id] ?? []
        let seen = Array(posts.filter { seenNow.contains($0.id) && !seenDone.contains($0.id) }.prefix(cap))
        let recv = Array(posts.filter { !recvDone.contains($0.id) && !seen.contains($0) }.prefix(cap))
        let openedIds = c.isRoom ? (AccountSpace.current.defaults.stringArray(forKey: openedKey(id)) ?? []) : []
        let opened = posts.filter { openedIds.contains($0.id) }
        guard !recv.isEmpty || !seen.isEmpty || !opened.isEmpty else { return }
        let signerSk = ChannelCreator.own(id)?.channelSk ?? c.memberSk
        let entries: ([ChannelPost]) -> [[String: String]] = { list in list.map { ["post": $0.id, "tok": token(signerSk, post: $0.id)] } }
        var item: [String: Any] = ["t": "views", "recv": entries(recv + seen)]
        if !seen.isEmpty { item["seen"] = entries(seen) }
        if !opened.isEmpty { item["opened"] = entries(opened) }
        let t = UInt64(ChannelEngine.now())
        let signer = couraChannelRandomKeypair(), throwaway = couraChannelRandomKeypair()
        guard let inner = try? couraSignEvent(pubkeyHex: signer.publicHex, createdAt: t, kind: 6078, tags: [], content: jsonString(item), privkey: signer.secret),
              let sealed = try? couraNip44Encrypt(plaintext: couraEventToJson(event: inner), senderPrivkeyHex: throwaway.secret.map { String(format: "%02x", $0) }.joined(),
                                                  recipientPubkeyHex: staff),
              let outer = try? couraSignEvent(pubkeyHex: throwaway.publicHex, createdAt: t, kind: 1059,
                                              tags: [["h", viewTag(ck.tagKey, couraChannelEpoch(timeSecs: t))], ["expiration", String(t + UInt64(ChannelEngine.metaTtl))]],
                                              content: sealed, privkey: throwaway.secret) else { return }
        let pool = RelayPool(relays: c.relays.isEmpty ? RelayPool.defaultRelays : Array(c.relays.prefix(5)))
        guard await pool.publish(Publisher.eventJson(outer)) > 0 else { return }
        setAcked(id, "recv", recvDone.union((recv + seen).map(\.id)))
        setAcked(id, "seen", seenDone.union(seen.map(\.id)))
        if !openedIds.isEmpty { AccountSpace.current.defaults.removeObject(forKey: openedKey(id)) }
    }

    // Staff side: receipts of the last weeks, counted per post (distinct tokens).
    static func count(_ id: String) async {
        guard let c = ChannelStore.shared.channel(id) else { return }
        let staffSk = ChannelCreator.own(id)?.staffSk ?? c.staffSk
        guard let staffSk else { return }
        let epochNow = couraChannelEpoch(timeSecs: UInt64(ChannelEngine.now()))
        var tags: [String] = []
        for k in c.keys {
            guard let ck = try? couraChannelContentKeys(contentKey: k.key) else { continue }
            for e in (epochNow > 5 ? epochNow - 5 : 0)...(epochNow + 1) { tags.append(viewTag(ck.tagKey, e)) }
        }
        let pool = RelayPool(relays: c.relays.isEmpty ? RelayPool.defaultRelays : Array(c.relays.prefix(5)))
        var recv: [String: Set<String>] = [:], seen: [String: Set<String>] = [:], openedPosts = Set<String>()
        let known = Set(c.posts.map(\.id))
        let skHex = staffSk.map { String(format: "%02x", $0) }.joined()
        for e in await pool.query(["kinds": [1059], "#h": tags, "limit": 1000], timeout: 8) {
            guard let content = e["content"] as? String, let from = e["pubkey"] as? String,
                  let json = try? couraNip44Decrypt(ciphertextB64: content, recipientPrivkeyHex: skHex, senderPubkeyHex: from),
                  let inner = try? couraEventFromJson(json: json), (try? couraVerifyEvent(event: inner)) == true,
                  let item = try? JSONSerialization.jsonObject(with: Data(inner.content.utf8)) as? [String: Any],
                  item["t"] as? String == "views" else { continue }
            // A participant opened one of my view-once posts (rooms): my copy shows it opened.
            for x in ((item["opened"] as? [[String: Any]]) ?? []).prefix(cap) {
                if let post = x["post"] as? String, post.count == 64, known.contains(post) { openedPosts.insert(post) }
            }
            for kind in ["recv", "seen"] {
                var taken = Set<String>()
                for x in ((item[kind] as? [[String: Any]]) ?? []).prefix(cap * 2) {
                    guard let post = x["post"] as? String, post.count == 64, let tok = x["tok"] as? String, tok.count == 64,
                          known.contains(post), taken.insert(post).inserted else { continue }
                    recv[post, default: []].insert(tok)
                    if kind == "seen" { seen[post, default: []].insert(tok) }
                }
            }
        }
        guard var ch = ChannelStore.shared.channel(id) else { return }
        // Receipts are anonymous (§5.9): a post never counts more readers than the channel has
        // members (Android viewCap), the creator's own count, else what meta gives.
        let members: Int? = ChannelCreator.own(id).map { $0.members.count } ?? ch.subscribers.flatMap { $0 > 0 ? $0 : nil }
        let cap = members.map { $0 + (ch.isRoom ? 1 : 0) }
        let capped: (Int) -> Int = { n in cap.map { Swift.min(n, $0) } ?? n }
        for i in ch.posts.indices {
            let p = ch.posts[i].id
            ch.posts[i].recvCount = capped(Swift.max(ch.posts[i].recvCount ?? 0, recv[p]?.count ?? 0))
            ch.posts[i].seenCount = capped(Swift.max(ch.posts[i].seenCount ?? 0, seen[p]?.count ?? 0))
            if ch.isRoom, openedPosts.contains(p), (ch.posts[i].author ?? id) == ChannelSocial.me(ch) {
                for k in ch.posts[i].files.indices where ch.posts[i].files[k].viewOnce == true { ch.posts[i].files[k].opened = true }
            }
        }
        ChannelStore.shared.upsert(ch)
    }
}

// Under a post for the creator and administrators: ticks and the number of views (§5.9).
struct PostTicks: View {
    let post: ChannelPost
    var body: some View {
        // Android postTickStatus: clock while publishing or failed, one tick once a relay took it,
        // two once a member received it; never "seen" (the view count beside it says it).
        HStack(spacing: 3) {
            Tick(status: post.status == "pending" ? "sending" : post.status == "failed" ? "error"
                 : (post.recvCount ?? 0) > 0 || (post.seenCount ?? 0) > 0 ? "delivered" : "sent")
        }
        .foregroundStyle(Palette.textWhite.opacity(0.55))
    }
}
