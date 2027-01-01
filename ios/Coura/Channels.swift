import SwiftUI
import PhotosUI
import CryptoKit

// Broadcast channels, reader side (CHANNELS.md, Android ChannelManager): a link opens the channel
// with the keys its link item carries, the join packet makes this account a member in the
// background, the posts are read under the weekly tags of each key generation, and the creator's
// private channel brings the welcome, new keys or a refusal. Posting, comments, administrators and
// private messages with the creator come later.
struct ChannelKey: Codable, Equatable { var g: Int; var key: Data; var from: Int64 }

struct ChannelPost: Codable, Identifiable, Equatable {
    let id: String
    var text: String
    var files: [Attachment]
    let ts: Int64            // seconds
    var editedAt: Int64?
    var deleted = false
    // Who wrote it: the channel, or a room member's pseudonym (§15).
    var author: String? = nil
    // A poll (PollSpec JSON), and comments closed on this post by the creator (§5.5).
    var poll: String? = nil
    var commentsClosed: Bool? = nil
    // Multilingual post (§5.1): the same post in other languages; one is shown, the reader's.
    var lang: String? = nil
    var langs: [String: String]? = nil
    // Staff side (§5.9): readers who received it, and who saw it.
    var recvCount: Int? = nil
    var seenCount: Int? = nil
    // A long post (§5.1) still showing its beginning: where its whole text is ({u, k}).
    var longRef: String? = nil
    // In a room, the message this one answers (Android replyToId, "reply_to").
    var replyTo: String? = nil
    // The link preview its author made (Android "lp"); its image only from a file server.
    var preview: LinkPreview? = nil
    // One of mine in a room still going out ("sending"), or that did not ("failed").
    var status: String? = nil
    // When it goes from this device (§3.3): the end it was published with (seconds).
    var expiresAt: Int64? = nil
    var shownText: String { shown(nil).text }
    // Every version, the main one first: (language code, text); the main one's code may be empty.
    var versions: [(code: String, text: String)] {
        [(lang ?? "", text)] + (langs ?? [:]).filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }
    // The version to show: the language chosen for the channel, else the phone's, else the main one.
    func shown(_ preferred: String?) -> (code: String, text: String) {
        let wanted = preferred ?? AppLanguage.locale.language.languageCode?.identifier ?? "en"
        return versions.first { $0.code == wanted } ?? versions[0]
    }
}

// An administrator (§5.7): a member's pseudonym the creator lets post, from when, until when.
struct ChannelAdmin: Codable, Equatable { var pk: String; var from: Int64; var until: Int64?; var name: String? }

struct ChannelRec: Codable, Identifiable, Equatable {
    let id: String                     // channel_pk hex
    var name: String
    var about = ""
    var memberSk: Data
    var memberPk: String
    var keys: [ChannelKey]
    var relays: [String]               // empty: the COURA relays
    // Creator side (§3.5): the relays it left, still published on for 30 days after a move.
    var oldRelays: [String]? = nil
    var oldRelaysUntil: Int64? = nil
    var joinState = "pending"          // pending | member | refused
    var since: Int64 = 0
    var metaAt: Int64 = 0
    var retention = 3
    var posts: [ChannelPost] = []
    var unread = 0
    var muted = false
    // Pinned at the top of the chats list.
    var listPinned: Bool? = nil
    var createdAt: Int64
    var lastSync: Int64 = 0
    // An ephemeral room (§15): when it ends; nil for a channel.
    var endsAt: Int64? = nil
    var maxMembers: Int? = nil
    var share: Bool? = nil
    var voice: Bool? = nil
    // This member's attestations by key generation: "<base64 sig>|<join day>" (§7.4).
    var atts: [String: String]? = nil
    // From meta (§5.3): comments and reactions open, the reactions offered, the staff key (sealed
    // poll answers), the channel's picture.
    var commentsOpen: Bool? = nil
    var reactionsOpen: Bool? = nil
    var reactionSet: [String]? = nil
    var staffPk: String? = nil
    var picture: Attachment? = nil
    var admins: [ChannelAdmin]? = nil
    var blocked: [String]? = nil
    // The permanent link the creator gave this member as an administrator.
    var adminLink: String? = nil
    // Meta switches (§5.3): protected content, signed admin posts, subscribers' messages allowed,
    // the subscriber count shown (and the count), the permanent link members may share.
    var protect: Bool? = nil
    var sign: Bool? = nil
    var allowDm: Bool? = nil
    var showSubs: Bool? = nil
    var subscribers: Int? = nil
    var shareLink: String? = nil
    var closedByMe: Bool? = nil
    // Posts in several languages (§5.1, meta "multilang").
    var multiLang: Bool? = nil
    // The reader's chosen language for this channel's multilingual posts (the globe under a post).
    var preferredLang: String? = nil
    // The description in other languages (meta "about_langs"), when posts are multilingual.
    var aboutLangs: [String: String]? = nil
    // The description in the phone's language when the channel gives one (Android aboutFor).
    var aboutShown: String {
        let code = AppLanguage.locale.language.languageCode?.identifier ?? "en"
        return aboutLangs?[code].flatMap { $0.isEmpty ? nil : $0 } ?? about
    }
    // "Clear content": posts up to this time are gone from this device; new ones keep arriving.
    var clearedBefore: Int64? = nil
    // Posts pinned at the top by the channel or an administrator: post id → [pinned 0/1, at ms, until ms (0: always)].
    var pins: [String: [Int64]]? = nil
    var pinnedIds: [String] {
        let now = Int64(TrustedClock.now * 1000)
        return (pins ?? [:]).filter { $0.value.count == 3 && $0.value[0] == 1 && ($0.value[2] == 0 || $0.value[2] > now) }
            .sorted { $0.value[1] > $1.value[1] }.map(\.key)
    }
    // A pin or unpin, the latest wins.
    mutating func applyPin(_ post: String, pinned: Bool, at: Int64, dur: Int64) {
        if let cur = pins?[post], cur.count == 3, cur[1] >= at { return }
        var p = pins ?? [:]
        p[post] = [pinned ? 1 : 0, at, pinned && dur > 0 ? at + dur * 1000 : 0]
        pins = p
    }
    // New subscribers wait for the creator's yes (meta "approve").
    var approve: Bool? = nil
    // In a channel anyone joins without a yes (and not a room with a limit), a poll is for the
    // members admitted before it (§7.4): those admitted in bulk afterwards do not sway it.
    var pollsForEarlierMembers: Bool { approve != true && !(isRoom && (maxMembers ?? 0) > 0) }
    // The day this member was admitted (its attestation's), nil when unknown.
    var myJoinDay: Int64? { atts?.values.compactMap { $0.split(separator: "|").last.flatMap { Int64($0) } }.min() }
    var dmVoice: Bool? = nil
    // The staff key an administrator was given, to count receipts (§5.9).
    var staffSk: Data? = nil
    var dmLabel: String? = nil
    var isRoom: Bool { endsAt != nil }
    func adminAt(_ pk: String, _ t: Int64) -> Bool { (admins ?? []).contains { $0.pk == pk && $0.from <= t && ($0.until.map { t < $0 } ?? true) } }
    var iAmAdmin: Bool { (admins ?? []).contains { $0.pk == memberPk && $0.until == nil } }
    var lastActivity: Int64 { posts.filter { !$0.deleted }.map(\.ts).max() ?? createdAt }
    var lastPreview: String {
        guard let p = posts.filter({ !$0.deleted }).max(by: { $0.ts < $1.ts }) else { return "" }
        return p.text.isEmpty ? (p.files.first?.preview ?? "") : p.text
    }
}

@MainActor
final class ChannelStore: ObservableObject {
    // This account's own (AccountSpace).
    static var shared: ChannelStore { AccountSpace.current.object(ChannelStore.self) { ChannelStore() } }
    let space = AccountSpace.current
    @Published private(set) var channels: [ChannelRec] = []
    private var url: URL { space.dir.appendingPathComponent("channels.json") }

    init() {
        if let d = Sealed.read(url), let c = try? JSONDecoder().decode([ChannelRec].self, from: d) { channels = c }
    }
    func save() {
        if let d = try? JSONEncoder().encode(channels) { try? Sealed.write(d, to: url) }
    }
    func reset() {
        for c in channels { space.defaults.removeObject(forKey: "coura.channelOwn." + c.id); space.defaults.removeObject(forKey: "coura.channelPq." + c.id) }
        channels = []; save()
    }
    func channel(_ id: String) -> ChannelRec? { channels.first { $0.id == id } }
    func upsert(_ c: ChannelRec) {
        if let i = channels.firstIndex(where: { $0.id == c.id }) { channels[i] = c } else { channels.append(c) }
        save()
    }
    // Everything the channel left on this phone goes with it (Android removeLocalChannel): its posts'
    // and private messages' files, comments, reactions, private messages, keys. A room also takes
    // off the file servers what this account sent there (each uploader deletes its own, Android
    // dropOwnRoomUploads).
    func remove(_ id: String) {
        if let c = channel(id) {
            let mine = ChannelCreator.isMine(id)
            if c.isRoom, let sk = Accounts.shared.session(space.id).account.privateKey() {
                let own = c.posts.filter { mine ? ($0.author == nil || $0.author == id) : $0.author == c.memberPk }
                let urls = own.flatMap { $0.files }.compactMap { $0.url }.filter { $0.hasPrefix("https://") }
                if !urls.isEmpty { Task { for u in urls { await FileTransfer.delete(u, accountSk: sk) } } }
            }
            FileTransfer.dropFiles(c.posts.flatMap { $0.files }.map { Optional($0) })
            FileTransfer.dropFiles(ChannelDms.list(id).flatMap { $0.files ?? [] }.map { Optional($0) })
        }
        ChannelDms.forget(id)
        ChannelSocialStore.shared.forget(id)
        space.defaults.removeObject(forKey: "coura.channelOwn." + id)
        space.defaults.removeObject(forKey: "coura.channelPq." + id)
        channels.removeAll { $0.id == id }; save()
    }
    // Rooms past their end go from this phone, without waiting for anyone (§15); and every post past
    // its end, with its files, offline too (Android purgeAllExpired): the end it was published
    // with, else the channel's current duration.
    func sweepRooms() {
        let now = Int64(TrustedClock.now)
        for c in channels where (c.endsAt ?? .max) <= now { remove(c.id) }
        for var c in channels {
            let fallback = ChannelCreator.retentionSecs(c.retention)
            let gone = c.posts.filter { p in
                guard !p.id.hasPrefix("local-"), let end = p.expiresAt ?? fallback.map({ p.ts + $0 }) else { return false }
                return end < now
            }
            guard !gone.isEmpty else { continue }
            FileTransfer.dropFiles(gone.flatMap { $0.files }.map { Optional($0) })
            let ids = Set(gone.map { $0.id })
            c.posts.removeAll { ids.contains($0.id) }
            upsert(c)
        }
    }
    func markRead(_ id: String) { if var c = channel(id), c.unread > 0 { c.unread = 0; upsert(c) } }
}

@MainActor
enum ChannelEngine {
    static let day: Int64 = 86_400
    static let metaTtl: Int64 = 30 * 86_400

    enum Refusal { case invalid, expired, used, closed, blocked, notFound, full }
    struct Preview { let channelId: String; let name: String; let about: String; let approval: Bool; let subscribers: Int?; let creatorRelays: Bool; var endsAt: Int64 = 0; var picture: Attachment? = nil }

    static func now() -> Int64 { Int64(TrustedClock.now) }

    private static func pool(_ relays: [String]) -> RelayPool {
        RelayPool(relays: relays.isEmpty ? RelayPool.defaultRelays : Array(relays.prefix(5)))
    }

    // The latest link item under the link's join tag (§3.4), the channel's own first.
    private static func linkItem(_ link: ChannelLinkFfi) async -> [String: Any]? {
        guard let joinTag = try? couraChannelJoinTag(invitePkHex: link.invitePkHex),
              let linkKey = try? couraChannelLinkKey(invitePkHex: link.invitePkHex) else { return nil }
        let events = await pool(link.relays).query(["kinds": [1059], "#h": [joinTag], "limit": 200])
        var items: [(signer: String, at: UInt64, item: [String: Any])] = []
        for e in events {
            guard let ev = try? couraEventFromJson(json: jsonString(e)),
                  let inner = try? couraChannelUnwrap(outer: ev, convKey: linkKey),
                  let item = try? JSONSerialization.jsonObject(with: Data(inner.content.utf8)) as? [String: Any],
                  item["t"] as? String == "link" else { continue }
            items.append((inner.pubkey, inner.createdAt, item))
        }
        // The channel's own latest item wins; else the latest one (an administrator's link).
        let own = items.filter { $0.signer == link.channelPkHex }
        // Who signed it travels with it ("_signer"): a link item not from the channel must come from
        // a current administrator, checked once meta is read (see join).
        guard let best = (own.isEmpty ? items : own).max(by: { $0.at < $1.at }) else { return nil }
        var item = best.item
        item["_signer"] = best.signer
        return item
    }

    private static func refusal(_ link: ChannelLinkFfi, _ item: [String: Any]?, member: String) -> Refusal? {
        guard let item else { return .notFound }
        if item["closed"] as? Bool == true { return .closed }
        if ((item["blocked"] as? [String]) ?? []).contains(member) || ((item["removed"] as? [String]) ?? []).contains(member) { return .blocked }
        if item["single"] as? Bool == true, item["used"] as? Bool == true { return .used }
        if item["room"] as? Bool == true, let end = (item["ends_at"] as? NSNumber)?.int64Value, end > 0, end <= now() { return .expired }
        return nil
    }

    // A room link has its own words (Android room_open_*).
    static func message(_ r: Refusal, room: Bool = false) -> LocalizedStringKey {
        if room {
            switch r {
            case .invalid: return "This room link is not valid."
            case .expired: return "This room has ended or its link has expired."
            case .used: return "This room link has already been used."
            case .closed: return "This room link has been closed."
            case .blocked: return "You no longer have access to this room."
            case .notFound: return "Could not reach this room. Try again later."
            case .full: return "This room is full."
            }
        }
        switch r {
        case .full: return "This channel link was closed."
        case .invalid: return "This channel link is not valid."
        case .expired: return "This channel link has expired."
        case .used: return "This channel link was already used."
        case .closed: return "This channel link was closed."
        case .blocked: return "You no longer have access to this channel."
        case .notFound: return "This channel could not be reached. Try again later."
        }
    }

    // What the join screen shows (§6); nothing sent, nothing stored.
    static func preview(_ raw: String, accountSk: Data) async -> Result<Preview, RefusalBox> {
        guard let link = try? couraChannelLinkParse(linkOrToken: raw) else { return .failure(RefusalBox(.invalid, nil)) }
        if link.expiresAt != 0, Int64(link.expiresAt) < now() { return .failure(RefusalBox(.expired, link.name)) }
        guard let member = try? couraChannelMemberKeypair(accountSk: accountSk, channelPkHex: link.channelPkHex) else { return .failure(RefusalBox(.invalid, link.name)) }
        let item = await linkItem(link)
        if let r = refusal(link, item, member: member.publicHex) { return .failure(RefusalBox(r, link.name)) }
        let p = item?["preview"] as? [String: Any]
        return .success(Preview(channelId: link.channelPkHex, name: (p?["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? link.name,
                                about: ((p?["about_langs"] as? [String: String])?[AppLanguage.locale.language.languageCode?.identifier ?? "en"]).flatMap { $0.isEmpty ? nil : $0 } ?? p?["about"] as? String ?? "", approval: item?["approval"] as? Bool ?? false,
                                subscribers: (p?["subscribers"] as? NSNumber)?.intValue,
                                creatorRelays: !((item?["relays"] as? [String]) ?? link.relays).isEmpty,
                                endsAt: item?["room"] as? Bool == true ? (item?["ends_at"] as? NSNumber)?.int64Value ?? 0 : 0,
                                picture: (p?["picture"] as? [String: Any]).flatMap(attachment)))
    }
    struct RefusalBox: Error { let reason: Refusal; let name: String?; init(_ r: Refusal, _ n: String?) { reason = r; name = n } }

    // "Join" (§3.4, §6): the channel opens with the link item's keys, the join packet goes out after.
    static func join(_ raw: String, accountSk: Data) async -> Refusal? {
        guard let link = try? couraChannelLinkParse(linkOrToken: raw) else { return .invalid }
        let store = ChannelStore.shared
        if store.channel(link.channelPkHex)?.joinState == "member" { return nil }
        guard let member = try? couraChannelMemberKeypair(accountSk: accountSk, channelPkHex: link.channelPkHex) else { return .invalid }
        let item = await linkItem(link)
        if let r = refusal(link, item, member: member.publicHex) { return r }
        var keys: [ChannelKey] = []
        for k in (item?["keys"] as? [[String: Any]]) ?? [] {
            if let g = (k["g"] as? NSNumber)?.intValue, let hex = k["key"] as? String, let d = Data(hexString: hex) {
                keys.append(ChannelKey(g: g, key: d, from: (k["from"] as? NSNumber)?.int64Value ?? 0))
            }
        }
        var c = store.channel(link.channelPkHex) ?? ChannelRec(id: link.channelPkHex, name: link.name, memberSk: member.secret,
                                                                memberPk: member.publicHex, keys: [], relays: [], createdAt: now())
        if item?["room"] as? Bool == true, let end = (item?["ends_at"] as? NSNumber)?.int64Value, end > 0 {
            if end <= now() { return .expired }
            c.endsAt = min(c.endsAt ?? end, end)
        }
        if item?["full"] as? Bool == true, store.channel(link.channelPkHex) == nil { return .full }
        for k in keys where !c.keys.contains(where: { $0.g == k.g }) { c.keys.append(k) }
        c.relays = (item?["relays"] as? [String]) ?? link.relays
        if c.joinState == "refused" { c.joinState = "pending" }
        let existed = store.channel(link.channelPkHex) != nil
        store.upsert(c)
        await sync(c.id)
        // A link made by an administrator (§3.4): kept only if meta lists its maker as a current
        // administrator; otherwise the channel closes again as if the link were closed (Android).
        // Without keys (approval, §6) nothing can be read yet: the creator's answer is the check.
        if let signer = item?["_signer"] as? String, signer != link.channelPkHex, !keys.isEmpty {
            let admins = store.channel(link.channelPkHex)?.admins ?? []
            if !admins.contains(where: { $0.pk == signer && $0.until == nil }) {
                if !existed { store.remove(link.channelPkHex) }
                return .closed
            }
        }
        // The join packet: a sealed proof of the pseudonym, from a throwaway key (§6).
        if let sealed = try? couraChannelSealJoin(invitePkHex: link.invitePkHex, memberSk: member.secret, ts: UInt64(now())),
           let joinTag = try? couraChannelJoinTag(invitePkHex: link.invitePkHex) {
            let throwaway = couraChannelRandomKeypair()
            let t = UInt64(now())
            if let ev = try? couraSignEvent(pubkeyHex: throwaway.publicHex, createdAt: t, kind: 1059,
                                            tags: [["h", joinTag], ["expiration", String(t + UInt64(metaTtl))]],
                                            content: sealed, privkey: throwaway.secret) {
                _ = await pool(link.relays).publish(Publisher.eventJson(ev))
            }
        }
        return nil
    }

    // The creator deleted the channel or destroyed the room: a toast as it goes (Android
    // onChannelDeleted / onRoomDestroyed).
    static func toastGone(_ c: ChannelRec) {
        Toast.shared.show(c.isRoom ? String(localized: "This room was destroyed by its creator", bundle: AppLanguage.bundle)
                                   : String(localized: "This channel was deleted by its creator", bundle: AppLanguage.bundle))
    }

    // Leaving: the leave packet to the creator, then the channel goes from this phone (§6).
    static func leave(_ id: String) async {
        guard let c = ChannelStore.shared.channel(id) else { return }
        ChannelStore.shared.remove(id)
        guard let current = c.keys.max(by: { $0.g < $1.g }), let ck = try? couraChannelContentKeys(contentKey: current.key),
              let sealed = try? couraChannelSealLeave(channelPkHex: id, memberSk: c.memberSk, ts: UInt64(now())) else { return }
        let epoch = couraChannelEpoch(timeSecs: UInt64(now()))
        var mac = Data("COURA-CHANNEL-LEAVE-V1".utf8)
        withUnsafeBytes(of: epoch.bigEndian) { mac.append(contentsOf: $0) }
        let tag = hmacHex(key: ck.tagKey, data: mac)
        let throwaway = couraChannelRandomKeypair()
        let t = UInt64(now())
        if let ev = try? couraSignEvent(pubkeyHex: throwaway.publicHex, createdAt: t, kind: 1059,
                                        tags: [["h", tag], ["expiration", String(t + UInt64(metaTtl))]], content: sealed, privkey: throwaway.secret) {
            _ = await pool(c.relays).publish(Publisher.eventJson(ev))
        }
    }

    // Everything new: the creator's private items (keys, refusal), then the posts (§8).
    static func sync(_ id: String) async {
        // Deletions made offline go first: a reader should not see what its author already removed.
        await ChannelCreator.retryDeletions()
        await syncMember(id)
        await syncPosts(id)
        await ChannelSocial.sync(id)
        await ChannelViews.send(id)
        // In a room every participant holds the staff key: each author sees its own ticks (§15).
        if let c = ChannelStore.shared.channel(id), c.iAmAdmin || c.isRoom { await ChannelViews.count(id) }
        if let c = ChannelStore.shared.channel(id), let pic = c.picture, pic.localURL == nil { ChannelPictures.fetch(id, pic) }
    }

    private static func syncMember(_ id: String) async {
        guard var c = ChannelStore.shared.channel(id), let conv = try? couraChannelMemberConv(ownSk: c.memberSk, otherPkHex: id) else { return }
        let epochNow = couraChannelEpoch(timeSecs: UInt64(now()))
        let from = couraChannelEpoch(timeSecs: UInt64(max(c.createdAt, c.lastSync - 3 * day))) - 1
        let tags = (from...(epochNow + 1)).compactMap { try? couraChannelMemberTag(memberConv: conv, epoch: $0) }
        var events: [[String: Any]] = []
        for chunk in stride(from: 0, to: tags.count, by: 20) {
            events += await pool(c.relays).query(["kinds": [1059], "#h": Array(tags[chunk..<min(chunk + 20, tags.count)]), "limit": 200])
        }
        var pq: Data? = Sealed.fromDefaults(AccountSpace.current.defaults.data(forKey: "coura.channelPq." + id))
        for e in events.sorted(by: { ($0["created_at"] as? Int ?? 0) < ($1["created_at"] as? Int ?? 0) }) {
            guard let ev = try? couraEventFromJson(json: jsonString(e)) else { continue }
            // welcome / refused carry the Kyber ciphertext: the hybrid key comes from it (§2.4).
            if let ct = try? couraChannelOuterKemCt(outer: ev), !ct.isEmpty,
               let key = try? couraChannelMemberDecapsulate(memberSk: c.memberSk, channelPkHex: id, kemCt: ct) {
                pq = key
                AccountSpace.current.defaults.set(Sealed.inDefaults(key), forKey: "coura.channelPq." + id)
            }
            guard let key = pq, let inner = try? couraChannelUnwrap(outer: ev, convKey: key), inner.pubkey == id,
                  let item = try? JSONSerialization.jsonObject(with: Data(inner.content.utf8)) as? [String: Any] else { continue }
            switch item["t"] as? String {
            case "welcome", "keys":
                for k in (item["keys"] as? [[String: Any]]) ?? [] {
                    if let g = (k["g"] as? NSNumber)?.intValue, let hex = k["key"] as? String, let d = Data(hexString: hex), !c.keys.contains(where: { $0.g == g }) {
                        c.keys.append(ChannelKey(g: g, key: d, from: (k["from"] as? NSNumber)?.int64Value ?? 0))
                    }
                }
                if item["t"] as? String == "welcome" { c.joinState = "member" }
                // The attestation that comes with a key (§7.4), kept when the channel signed it for me.
                if let att = item["att"] as? String, let g = (item["att_g"] as? NSNumber)?.intValue, let day = (item["att_j"] as? NSNumber)?.int64Value,
                   let sig = Data(base64Encoded: att),
                   couraChannelAttestVerify(channelPkHex: id, memberPkHex: c.memberPk, generation: UInt32(g), joinedDay: UInt64(day), sig: sig) {
                    var a = c.atts ?? [:]; a[String(g)] = att + "|" + String(day); c.atts = a
                }
            case "refused": c.joinState = "refused"
            // Named administrator (§5.6): the permanent link to share; meta says the rest.
            case "admin", "permanent":
                c.adminLink = item["link"] as? String
                if let s = (item["staff_sk"] as? String).flatMap({ Data(hexString: $0) }) { c.staffSk = s }
            case "staff":
                if let s = (item["staff_sk"] as? String).flatMap({ Data(hexString: $0) }) { c.staffSk = s }
            case "unadmin":
                c.adminLink = nil
                if var a = c.admins, let i = a.firstIndex(where: { $0.pk == c.memberPk }) { a[i].until = (item["until"] as? NSNumber)?.int64Value ?? now(); c.admins = a }
            // The creator's private answer (§5.8).
            case "dm", "dm_ack", "dm_delete", "dm_edit", "dm_pin":
                // A rejoined channel starts its private conversation empty: the creator's older messages
                // stay behind (Android, 10 minutes of margin for clocks).
                if Int64(inner.createdAt) < c.createdAt - 600 { break }
                if ChannelDmKit.apply(id, member: c.memberPk, fromCreator: true, innerId: inner.id, createdAt: Int64(inner.createdAt), item: item) {
                    let m = c.memberPk
                    Task { await ChannelDmKit.sendReceipts(id, member: m) }
                }
            case "removed", "closed":
                if item["t"] as? String == "closed" { ChannelEngine.toastGone(c) }
                ChannelStore.shared.remove(id); return
            default: break
            }
        }
        ChannelStore.shared.upsert(c)
    }

    private static func syncPosts(_ id: String) async {
        guard var c = ChannelStore.shared.channel(id), !c.keys.isEmpty else { return }
        let nowT = now()
        let windowStart = c.lastSync > 0 ? c.lastSync - 3 * day : max(c.since > 0 ? c.since : c.createdAt - 365 * day, nowT - 365 * day)
        let keys = c.keys.sorted { $0.from < $1.from }
        let epochNow = couraChannelEpoch(timeSecs: UInt64(nowT))
        var tagToKey: [String: Data] = [:]
        var tagAuthors: [String: String] = [:]
        var tagGen: [String: Int] = [:]
        for (i, k) in keys.enumerated() {
            guard let ck = try? couraChannelContentKeys(contentKey: k.key) else { continue }
            let first = couraChannelEpoch(timeSecs: UInt64(max(windowStart, k.from))) - 1
            let last = i + 1 < keys.count ? couraChannelEpoch(timeSecs: UInt64(keys[i + 1].from)) + 1 : epochNow + 1
            guard first <= last else { continue }
            for e in first...last {
                guard let tag = try? couraChannelTag(tagKey: ck.tagKey, epoch: e) else { continue }
                tagToKey[tag] = ck.encKey
                tagGen[tag] = k.g
                // Only the staff's weekly outer keys write there (§4.2b): the channel and its
                // administrators; in a room everyone writes.
                if !c.isRoom {
                    let staff = [id] + (c.admins ?? []).map { $0.pk }
                    tagAuthors[tag] = staff.compactMap { try? couraChannelStaffOuterPubkey(staffPkHex: $0, tagKey: ck.tagKey, epoch: e) }.joined(separator: ",")
                }
            }
        }
        let tags = Array(tagToKey.keys)
        var events: [[String: Any]] = []
        for chunk in stride(from: 0, to: tags.count, by: 10) {
            let part = Array(tags[chunk..<min(chunk + 10, tags.count)])
            var f: [String: Any] = ["kinds": [1059], "#h": part, "limit": 500]
            let authors = part.compactMap { tagAuthors[$0] }.flatMap { $0.split(separator: ",").map(String.init) }
            if !authors.isEmpty { f["authors"] = authors }
            events += await pool(c.relays).query(f, timeout: 8)
        }
        var inners: [Event] = []
        var expOf: [String: Int64] = [:]
        for e in events {
            guard let tag = (e["tags"] as? [[String]])?.first(where: { $0.first == "h" && $0.count > 1 })?[1], let key = tagToKey[tag],
                  let ev = try? couraEventFromJson(json: jsonString(e)), let inner = try? couraChannelUnwrap(outer: ev, convKey: key),
                  Int64(inner.createdAt) <= nowT + day else { continue }
            if let x = (e["tags"] as? [[String]])?.first(where: { $0.first == "expiration" && $0.count > 1 }).flatMap({ Int64($0[1]) }) { expOf[inner.id] = x }
            if inner.pubkey != id {
                let at = Int64(inner.createdAt)
                guard let g = tagGen[tag],
                      let item = try? JSONSerialization.jsonObject(with: Data(inner.content.utf8)) as? [String: Any] else { continue }
                // Written with a key already replaced: only someone the change left out still uses
                // it (Android KEY_REPLACED_GRACE, 10 min).
                if let next = c.keys.filter({ $0.g > g }).min(by: { $0.g < $1.g }), at >= next.from + 600 { continue }
                // Anyone but the channel must have been admitted for this key (§7.4): its attestation.
                guard let att = (item["att"] as? String).flatMap({ Data(base64Encoded: $0) }), let day = (item["att_j"] as? NSNumber)?.int64Value,
                      couraChannelAttestVerify(channelPkHex: id, memberPkHex: inner.pubkey, generation: UInt32(g), joinedDay: UInt64(day), sig: att)
                else { continue }
                let kind = item["t"] as? String ?? ""
                if c.isRoom {
                    // A room member, not blocked, before the end only (§15).
                    guard at < (c.endsAt ?? 0), ["post", "edit", "delete", "poll_close"].contains(kind), !(c.blocked ?? []).contains(inner.pubkey) else { continue }
                } else {
                    // An administrator's item, while it was one (§5.7).
                    guard c.adminAt(inner.pubkey, at), ["post", "edit", "delete", "comments", "block", "pin"].contains(kind) else { continue }
                }
            }
            inners.append(inner)
        }
        // meta first, then posts, then what refers to them; by time.
        func rank(_ e: Event) -> Int { e.content.contains("\"t\":\"meta\"") ? 0 : e.content.contains("\"t\":\"post\"") ? 1 : 2 }
        var added = 0
        for inner in inners.sorted(by: { (rank($0), $0.createdAt) < (rank($1), $1.createdAt) }) {
            guard let item = try? JSONSerialization.jsonObject(with: Data(inner.content.utf8)) as? [String: Any] else { continue }
            let at = Int64(inner.createdAt)
            switch item["t"] as? String {
            case "meta":
                guard at >= c.metaAt else { continue }
                c.metaAt = at
                guard inner.pubkey == id else { continue }
                c.name = (item["name"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(64)) } ?? c.name
                if item["room"] as? Bool == true, let end = (item["ends_at"] as? NSNumber)?.int64Value, end > 0 {
                    c.endsAt = min(c.endsAt ?? end, end)
                    c.maxMembers = (item["max"] as? NSNumber)?.intValue
                    c.share = item["share"] as? Bool
                    // Participants may share the room: its permanent link comes with it (Android permanentLink).
                    c.shareLink = c.share == true ? (item["link"] as? String).flatMap { $0.isEmpty ? nil : $0 } : nil
                    c.voice = item["voice"] as? Bool ?? true
                }
                c.about = String((item["about"] as? String ?? "").prefix(512))
                c.aboutLangs = (item["about_langs"] as? [String: String]).map { $0.mapValues { String($0.prefix(512)) } }
                c.commentsOpen = (item["comments"] as? Bool ?? true) && item["room"] as? Bool != true
                c.reactionsOpen = item["reactions"] as? Bool ?? true
                c.reactionSet = item["reaction_set"] as? [String]
                if let s = item["staff"] as? String { c.staffPk = s }
                c.approve = item["approve"] as? Bool == true
                c.admins = ((item["admins"] as? [[String: Any]]) ?? []).compactMap { a in
                    guard let pk = a["pk"] as? String else { return nil }
                    return ChannelAdmin(pk: pk, from: (a["from"] as? NSNumber)?.int64Value ?? 0, until: (a["until"] as? NSNumber)?.int64Value,
                                        name: (a["name"] as? String).map { String($0.prefix(32)) })
                }
                if let b = item["blocked"] as? [String] { c.blocked = b }
                c.protect = item["protect"] as? Bool ?? false
                c.multiLang = item["multilang"] as? Bool ?? false
                c.dmVoice = item["dm_voice"] as? Bool ?? false
                c.dmLabel = (item["dm_label"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(32)) }
                c.sign = item["sign"] as? Bool ?? false
                c.allowDm = item["dm"] as? Bool ?? false
                c.showSubs = item["show_subscribers"] as? Bool ?? false
                c.subscribers = (item["subscribers"] as? NSNumber)?.intValue
                if item["room"] as? Bool != true { c.share = item["share"] as? Bool ?? false; c.shareLink = item["link"] as? String }
                if let pic = item["picture"] as? [String: Any] {
                    if let a = attachment(pic), a.url != c.picture?.url { c.picture = a }
                } else { c.picture = nil }
                c.retention = (item["retention"] as? NSNumber)?.intValue ?? c.retention
                c.since = (item["since"] as? NSNumber)?.int64Value ?? c.since
                // Absent: the COURA relays (§3.5, Android).
                c.relays = (item["relays"] as? [String]) ?? []
                if item["closed"] as? Bool == true {
                    if !ChannelCreator.isMine(id) { ChannelEngine.toastGone(c) }
                    ChannelStore.shared.remove(id); return
                }
            case "post":
                guard !c.posts.contains(where: { $0.id == inner.id }), at > (c.clearedBefore ?? 0) else { continue }
                let text = String((item["text"] as? String ?? "").prefix(20000))
                let files = ((item["files"] as? [[String: Any]]) ?? []).compactMap(attachment)
                let poll = PollSpec.parse(item["poll"] as? [String: Any])?.json
                guard !text.isEmpty || !files.isEmpty else { continue }
                c.posts.append(ChannelPost(id: inner.id, text: text, files: files, ts: at, author: inner.pubkey, poll: poll,
                                           lang: item["lang"] as? String, langs: (item["langs"] as? [String: String]).map(cleanPostLangs)))
                // A long post: its whole text and versions are in a file, fetched now (§5.1).
                if let l = ChannelLong.ref(item) { c.posts[c.posts.count - 1].longRef = l; ChannelLong.fetchSoon(id, post: inner.id) }
                if c.isRoom, let r = item["reply_to"] as? String, r.count == 64, r.allSatisfy(\.isHexDigit) { c.posts[c.posts.count - 1].replyTo = r.lowercased() }
                c.posts[c.posts.count - 1].preview = ChannelLinkPreview.read(item["lp"] as? [String: Any], text: text)
                c.posts[c.posts.count - 1].expiresAt = expOf[inner.id]
                if c.lastSync > 0 && inner.pubkey != c.memberPk { c.unread += 1 }
                added += 1
            case "edit":
                guard let target = item["target"] as? String, let i = c.posts.firstIndex(where: { $0.id == target }),
                      (c.posts[i].editedAt ?? 0) < at, !c.posts[i].deleted, (c.posts[i].author ?? id) == inner.pubkey else { continue }
                c.posts[i].text = String((item["text"] as? String ?? c.posts[i].text).prefix(20000))
                c.posts[i].longRef = ChannelLong.ref(item)
                if c.posts[i].longRef != nil { ChannelLong.fetchSoon(id, post: target) }
                if let f = item["files"] as? [[String: Any]] { c.posts[i].files = f.compactMap(attachment) }
                if let pl = item["poll"] as? [String: Any] { c.posts[i].poll = PollSpec.parse(pl)?.json }
                if let l = item["langs"] as? [String: String] { c.posts[i].langs = cleanPostLangs(l); c.posts[i].lang = item["lang"] as? String }
                c.posts[i].editedAt = at
            // The creator closes or opens one post's comments; its author closes a poll.
            case "block":
                guard let m = item["member"] as? String, m != id, !c.adminAt(m, at) else { continue }
                var b = c.blocked ?? []
                if !b.contains(m) { b.append(m) }
                c.blocked = b
            // The channel or an administrator pins a post at the top.
            case "pin":
                guard inner.pubkey == id || c.adminAt(inner.pubkey, at), let target = item["target"] as? String, !target.isEmpty else { continue }
                c.applyPin(target, pinned: item["pin"] as? Bool ?? true, at: at * 1000, dur: (item["dur"] as? NSNumber)?.int64Value ?? 0)
            case "comments":
                guard inner.pubkey == id || c.adminAt(inner.pubkey, at), let target = item["post"] as? String, let i = c.posts.firstIndex(where: { $0.id == target }) else { continue }
                c.posts[i].commentsClosed = item["open"] as? Bool == false
            case "poll_close":
                guard let target = item["target"] as? String, let i = c.posts.firstIndex(where: { $0.id == target }),
                      (c.posts[i].author ?? id) == inner.pubkey, var spec = PollSpec.parse(json: c.posts[i].poll) else { continue }
                spec.closedAt = at
                c.posts[i].poll = spec.json
            case "delete":
                guard let target = item["target"] as? String, let i = c.posts.firstIndex(where: { $0.id == target }),
                      inner.pubkey == id || (c.posts[i].author ?? id) == inner.pubkey else { continue }
                c.posts[i].deleted = true; c.posts[i].text = ""; c.posts[i].files = []
            default: break
            }
        }
        c.posts.sort { $0.ts < $1.ts }
        c.lastSync = nowT
        ChannelStore.shared.upsert(c)
        if added > 0, !c.muted, let last = c.posts.last(where: { !$0.deleted }) {
            Notifier.shared.message(conversation: id, sender: c.name, text: last.text.isEmpty ? (last.files.first?.preview ?? "") : last.text, muted: c.muted)
        }
    }

    // A post's file reference (§5.1) as an attachment: https and a key only.
    static func attachment(_ f: [String: Any]) -> Attachment? {
        guard let url = f["url"] as? String, url.hasPrefix("https://"), let key = f["key"] as? String, !key.isEmpty else { return nil }
        let type = f["type"] as? String ?? "file"
        let name = String(((f["name"] as? String) ?? "file").prefix(200)).replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "\\", with: "_")
        return Attachment(kind: ["image", "video", "audio", "audiofile"].contains(type) ? type : "file", name: name,
                          mime: String((f["mime"] as? String ?? "application/octet-stream").prefix(100)), size: (f["size"] as? NSNumber)?.int64Value ?? 0,
                          url: url, key: key, inline: nil, local: nil, duration: (f["dur"] as? NSNumber)?.intValue,
                          width: (f["w"] as? NSNumber)?.intValue, height: (f["h"] as? NSNumber)?.intValue,
                          viewOnce: f["vo"] as? Bool == true && type != "file" ? true : nil,
                          thumb: f["vo"] as? Bool == true ? nil : (f["thumb"] as? String).flatMap { $0.count < 64_000 ? $0 : nil })
    }

    private static func hmacHex(key: Data, data: Data) -> String {
        HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)).map { String(format: "%02x", $0) }.joined()
    }
}

// The join screen (Android JoinChannelScreen): the channel's name, description and subscribers from
// its link, then Cancel / Join; or why the link cannot be used.
struct JoinChannelView: View {
    let link: String
    private var isRoomLink: Bool { let l = link.lowercased(); return l.contains("/room#") || l.hasPrefix("coura://room") }
    let onClose: (String?) -> Void
    @EnvironmentObject var account: Account
    @State private var preview: ChannelEngine.Preview?
    @State private var refused: ChannelEngine.RefusalBox?
    @State private var joining = false
    @State private var previewPicture: UIImage?

    // The channel's picture from the link (Android rememberChannelPicture): only from a known file
    // server, so a server the creator chose never sees who opens the link.
    private func loadPreviewPicture(_ pic: Attachment?) async {
        guard let pic, let url = pic.url, FileTransfer.isAutoDownloadHost(url), let key = pic.key.flatMap({ Data(base64Encoded: $0) }),
              let body = await FileTransfer.download(url), let data = try? FileTransfer.open(body, key: key) else { return }
        previewPicture = UIImage(data: data)
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            if let p = preview {
                Group {
                    if let img = previewPicture {
                        Image(uiImage: img).resizable().scaledToFill().frame(width: 104, height: 104).clipShape(Circle())
                    } else {
                        channelAvatar(p.name, 104, id: p.channelId, room: p.endsAt > 0)
                    }
                }
                .task(id: p.picture?.url) { await loadPreviewPicture(p.picture) }
                ChannelTitle(id: p.channelId, name: p.name, size: 22, badgeSize: 22).padding(.top, 18)
                if isCertifiedChannel(p.channelId) { CertifiedLabel(id: p.channelId, size: 14).padding(.top, 4) }
                if p.endsAt > 0 {
                    RoomCountdownLine(endsAt: p.endsAt).padding(.top, 4)
                } else if p.subscribers != nil || !isCertifiedChannel(p.channelId) {
                    Text(p.subscribers.map { $0 == 1 ? String(localized: "1 subscriber", bundle: AppLanguage.bundle) : String(localized: "\($0) subscribers", bundle: AppLanguage.bundle) }
                         ?? channelLabel(p.channelId))
                        .font(roboto(14)).foregroundStyle(Palette.textMuted).padding(.top, 4)
                }
                // Before subscribing: where being fooled matters most.
                if isCouraImitation(channelId: p.channelId, name: p.name) {
                    UnofficialNotice(text: "This channel is not COURA's official channel.").padding(.top, 12)
                }
                if !p.about.isEmpty {
                    Text(p.about).font(roboto(15)).foregroundStyle(Palette.textWhite.opacity(0.8)).multilineTextAlignment(.center).padding(.top, 14)
                }
                // Relays chosen by the creator see the reader's IP address without Tor (§6).
                if p.creatorRelays && !TorService.enabled {
                    Text(LocalizedStringKey(p.endsAt > 0 ? "This room uses relays chosen by its creator." : "This channel uses relays chosen by its creator.")).font(roboto(13)).foregroundStyle(Palette.textMuted)
                        .multilineTextAlignment(.center).padding(.top, 14)
                }
            } else if let r = refused {
                channelAvatar(r.name ?? "", 104, room: isRoomLink)
                if let n = r.name { Text(n).font(roboto(22, .bold)).foregroundStyle(Palette.textWhite).padding(.top, 18) }
                Text(ChannelEngine.message(r.reason, room: isRoomLink)).font(roboto(15)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center).padding(.top, 14)
            } else {
                ProgressView().tint(Palette.accentBlue).scaleEffect(1.3)
                Text(LocalizedStringKey(isRoomLink ? "Opening the room…" : "Opening the channel…")).font(roboto(14)).foregroundStyle(Palette.textMuted).padding(.top, 14)
            }
            Spacer()
            if let p = preview {
                HStack(spacing: 10) {
                    button("Cancel", fill: Palette.surfaceBg2, ink: Palette.textWhite) { onClose(nil) }
                    button(p.approval ? "Ask to join" : "Join", fill: Palette.accentBlue, ink: .white) { join() }
                        .accessibilityIdentifier("joinChannel")
                }
            } else {
                button(refused == nil ? "Cancel" : "Close", fill: Palette.surfaceBg2, ink: Palette.textWhite) { onClose(nil) }
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 16)
        .background(Palette.bgDark.ignoresSafeArea())
        .task {
            guard let sk = account.privateKey() else { return }
            if let id = (try? couraChannelLinkParse(linkOrToken: link))?.channelPkHex, ChannelStore.shared.channel(id)?.joinState == "member" {
                onClose(id); return
            }
            switch await ChannelEngine.preview(link, accountSk: sk) {
            case .success(let p): preview = p
            case .failure(let r): refused = r
            }
        }
    }

    private func join() {
        guard let sk = account.privateKey(), let p = preview else { return }
        joining = true
        Task {
            if let r = await ChannelEngine.join(link, accountSk: sk) { refused = ChannelEngine.RefusalBox(r, p.name); preview = nil; joining = false }
            else { onClose(p.channelId) }
        }
    }

    private func button(_ label: LocalizedStringKey, fill: Color, ink: Color, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            Group { if joining && fill == Palette.accentBlue { ProgressView().tint(.white) } else { Text(label).font(roboto(15, .semibold)) } }
                .foregroundStyle(ink).frame(maxWidth: .infinity).frame(height: 50)
                .background(RoundedRectangle(cornerRadius: 14).fill(fill))
        }
        .buttonStyle(.plain).disabled(joining)
    }
}

// A channel without its picture (Android ChannelAvatar): its avatar color with the megaphone, a
// room with chat bubbles.
func channelAvatar(_ name: String, _ size: CGFloat, id: String = "", room: Bool = false) -> some View {
    ChannelPlaceholder(id: id.isEmpty ? name : id, size: size, room: room)
}

struct ChannelPlaceholder: View {
    let id: String
    let size: CGFloat
    let room: Bool
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let dark = scheme == .dark
        ZStack {
            Circle().fill(AvatarColors.background(id, dark: dark))
            Image(room ? "mo_forum" : "ic_channel_megaphone").renderingMode(.template).resizable().scaledToFit()
                .frame(width: size * (room ? 0.5 : 0.45), height: size * (room ? 0.5 : 0.45))
                .foregroundStyle(AvatarColors.text(id, dark: dark).opacity(dark ? 0.85 : 1))
        }
        .frame(width: size, height: size)
    }
}

// A channel (Android ChannelScreen): header, then its posts as bubbles on the channel background,
// each with its reactions and comment count; a poll post shows its card. The creator writes here,
// with files and polls, and manages comments; readers react, vote and comment.
// Set before opening a channel to land on its info (Android ChannelUi.openInfoFor).
@MainActor enum ChannelOpen { static var infoFor: String? }

struct ChannelView: View {
    let channelId: String
    @ObservedObject var store = ChannelStore.shared
    @ObservedObject var social = ChannelSocialStore.shared
    @ObservedObject var polls = PollStore.shared
    @EnvironmentObject var account: Account
    @Environment(\.dismiss) private var dismiss
    @State private var menu = false
    @State private var confirmLeave = false
    @State private var viewer: ViewerState?
    @State private var draft = ""
    @State private var sharing: String?
    @State private var postMenu: ChannelPost?
    // A reader's long press: react, or delete the post for me only (Android hidePostLocally).
    @State private var readerMenu: ChannelPost?
    @State private var pinAsk: String?
    @State private var deleteAsk: String?
    @State private var reacting: ChannelPost?
    @State private var commentsFor: String?
    @State private var newPoll = false
    @State private var picking = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var importing = false
    @State private var sending = false
    @State private var pictureItem: PhotosPickerItem?
    @State private var pictureCrop: UIImage?
    @State private var pickingPicture = false
    @State private var showInbox = false

    private var mine: Bool { ChannelCreator.isMine(channelId) }
    // The creator or a current administrator: writes, manages posts (§5.7).
    private var staff: Bool { store.channel(channelId).map(ChannelCreator.isStaff) ?? false }
    @State private var showMembers = false
    @State private var showInfo = false
    // Picked files waiting above the writing field (Android attachedUris).
    @State private var pending: [PendingFile] = []
    // Selected posts (Android selectedIds) and what the bar opens.
    @State private var selected: Set<String> = []
    @State private var deleting = false
    @State private var forwardTexts: [ForwardItem]?
    @State private var shareItems: [Any]?
    @State private var savingFiles: [Attachment]?
    @State private var postLang = AppLanguage.locale.language.languageCode?.identifier ?? "en"
    @State private var postLangs: [String: String] = [:]
    @State private var langsSheet = false
    @State private var attaching = false
    @State private var pickingDocs = false
    @State private var showCamera = false
    @State private var viewOnceMode = false
    @State private var viewOnceOpen: ChannelViewOnce.Shown?
    @State private var searching = false
    @State private var query = ""
    @State private var channelMatch = 0
    @State private var showMemberDm = false
    @Environment(\.colorScheme) private var scheme
    @ObservedObject private var searchMark = ChatSearchHighlight.shared
    @State private var editingPost: ChannelPost?
    @State private var page: String?
    @State private var confirmClear = false
    @State private var confirmDelete = false
    @EnvironmentObject var settings: AppSettings
    // The post the pinned banner just led to, lit up for 2 s (Android highlightPost).
    @State private var highlightPost: String?
    @State private var confirmClosePoll: String?

    var body: some View {
        decorated(main)
            .overlay { overlays }
            .overlay {
                if deleting {
                    let c = store.channel(channelId)
                    let chosen = (c?.posts ?? []).filter { selected.contains($0.id) }
                    let me = c.map { ChannelSocial.me($0) } ?? channelId
                    MessageDeleteDialog(allMine: (mine || staff) && !chosen.isEmpty && chosen.allSatisfy { mine || ($0.author ?? channelId) == me },
                                        onForMe: { hideSelected() },
                                        onForEveryone: {
                                            let ids = selected
                                            selected = []; deleting = false
                                            for id in ids { Task { await ChannelCreator.deletePost(channelId, postId: id) } }
                                        },
                                        onCancel: { deleting = false })
                }
                if let files = savingFiles { SaveFilesSheet(files: files) { savingFiles = nil } }
            }
            .fullScreenCover(isPresented: Binding(get: { forwardTexts != nil }, set: { if !$0 { forwardTexts = nil } })) {
                ForwardView(items: forwardTexts ?? [], onDismiss: { forwardTexts = nil })
            }
            .sheet(isPresented: Binding(get: { shareItems != nil }, set: { if !$0 { shareItems = nil } })) {
                if let shareItems { ActivityView(items: shareItems).presentationDetents([.medium, .large]) }
            }
        .fullScreenCover(item: $viewer) { v in
            // A protected channel: nothing leaves, except for its creator.
            FileViewer(items: v.items, index: v.index, canExport: mine || store.channel(channelId)?.protect != true, feed: v.feed, title: v.title,
                       onForward: { m in viewer = nil; if let f = m.file { forwardTexts = [ForwardItem(text: "", file: f)] } },
                       // Deleting a file from its viewer deletes its post: for everyone by the creator,
                       // on this phone otherwise (Android deleteFilePost).
                       onDelete: { m in
                           viewer = nil
                           guard let dash = m.id.lastIndex(of: "-") else { return }
                           let pid = String(m.id[..<dash])
                           if mine { Task { await ChannelCreator.deletePost(channelId, postId: pid) } }
                           else { selected = [pid]; hideSelected() }
                       },
                       onClose: { viewer = nil })
        }
    }

    // Gone from this phone only; the rows stay, so a later sync does not bring them back.
    private func hideSelected() {
        let ids = selected
        selected = []; deleting = false
        guard var ch = store.channel(channelId) else { return }
        for i in ch.posts.indices where ids.contains(ch.posts[i].id) {
            ch.posts[i].deleted = true
            ch.posts[i].text = ""
            for f in ch.posts[i].files { if let n = f.local { FileTransfer.remove(n) } }
            ch.posts[i].files = []
        }
        store.upsert(ch)
    }

    // Android ChannelSelectionBar / MediaSelectionBar: nothing leaves a protected channel for a
    // reader, a view-once or a voice message never leaves, a poll is never copied or forwarded.
    private func postActions(_ c: ChannelRec?) -> [MessageSelectionBar.Action] {
        let chosen = (c?.posts ?? []).filter { selected.contains($0.id) && !$0.deleted }.sorted { $0.ts < $1.ts }
        let protected = !(mine || c?.protect != true)
        let files = chosen.flatMap(\.files)
        let hasViewOnce = files.contains { $0.viewOnce == true }
        let hasPoll = chosen.contains { PollSpec.parse(json: $0.poll) != nil }
        let pairs: [(text: String, file: Attachment?)] = chosen.flatMap { p -> [(text: String, file: Attachment?)] in
            p.files.isEmpty ? [(p.shownText, nil)] : p.files.map { (p.shownText, Optional($0)) }
        }
        var list: [MessageSelectionBar.Action] = []
        if !protected && !hasViewOnce && !hasPoll && !chosen.isEmpty && chosen.allSatisfy({ !$0.shownText.isEmpty }) {
            list.append(.init(id: "copy", label: "Copy", icon: "coura_copy", rank: 1) {
                UIPasteboard.general.string = chosen.map(\.shownText).joined(separator: "\n"); selected = []
            })
        }
        if !protected && !hasViewOnce && !files.isEmpty && chosen.allSatisfy({ !$0.files.isEmpty }) && !files.contains(where: { $0.isVoice }) {
            list.append(.init(id: "save", label: "Save", icon: "coura_save", rank: 2) {
                let ready = files.filter { $0.localURL != nil }
                if ready.isEmpty { Toast.shared.show("No downloaded file to save") } else { savingFiles = ready }
                selected = []
            })
        }
        if !protected && !hasViewOnce && !hasPoll && !files.contains(where: { $0.isVoice })
            && (chosen.contains { $0.files.isEmpty && !$0.shownText.isEmpty } || files.contains { $0.localURL != nil }) {
            list.append(.init(id: "share", label: "Share", icon: "ic_share_circles", rank: 5) { shareItems = SelectionExport.shareable(pairs); selected = [] })
            list.append(.init(id: "forward", label: "Forward", icon: "ic_forward", rank: 6) { forwardTexts = SelectionExport.forwardable(pairs); selected = [] })
        }
        list.append(.init(id: "delete", label: "Delete", icon: "ic_delete_trash", rank: 0) { deleting = true })
        guard chosen.count == 1, let p = chosen.first, let c else { return list }
        let canPost = mine || staff
        let me = ChannelSocial.me(c)
        let own = (p.author ?? channelId) == me
        let poll = PollSpec.parse(json: p.poll)
        let open = poll.map { $0.closedAt == nil && ($0.endTime.map { $0 > Int64(TrustedClock.now) } ?? true) } ?? false
        if canPost {
            let pinnedNow = c.pinnedIds.contains(p.id)
            list.append(.init(id: "pin", label: pinnedNow ? "Unpin" : "Pin", icon: pinnedNow ? "coura_pin_filled" : "coura_pin", rank: 3) {
                selected = []
                if pinnedNow { Task { await ChannelCreator.pinPost(channelId, postId: p.id, pinned: false) } } else { pinAsk = p.id }
            })
            let pollEditable = poll != nil && (c.multiLang == true || !polls.votes("ch:" + channelId, p.id).contains(where: { !$0.choices.isEmpty || $0.other }))
            if own && (poll == nil || pollEditable) {
                list.append(.init(id: "edit", label: "Edit", icon: "coura_edit", rank: 4) { selected = []; editingPost = p })
            }
            if !c.isRoom {
                list.append(.init(id: "comments", label: p.commentsClosed == true ? "Open comments" : "Close comments", icon: "", rank: 9) {
                    selected = []
                    Task { await ChannelCreator.setPostComments(channelId, postId: p.id, open: p.commentsClosed == true) }
                })
            }
        }
        if let spec = poll, open {
            if spec.revote && polls.votes("ch:" + channelId, p.id).contains(where: { $0.voter == me && (!$0.choices.isEmpty || $0.other) }) {
                list.append(.init(id: "retract", label: "Take back my vote", icon: "", rank: 8) {
                    selected = []
                    Task { await ChannelSocial.vote(channelId, post: p.id, choices: [], other: false, otherText: "") }
                })
            }
            if canPost && own {
                list.append(.init(id: "closePoll", label: "Close the poll", icon: "", rank: 8) {
                    selected = []
                    confirmClosePoll = p.id
                })
            }
        }
        return list
    }

    // Android's two menus. Creator: search, info, statistics, share, mute, clear, fingerprint, delete.
    // Reader or administrator: search, info, share (an administrator, or when subscribers may share),
    // clear, mute, fingerprint, leave. Subscribers, approvals, comments and private messages are in
    // the channel's info and its header.
    private func menuItems(_ c: ChannelRec?) -> [(String, String)] {
        let mute = ("mute", (c?.muted ?? false) ? "ctx.channel.unmute" : "Mute")
        if mine {
            return [("search", "Search"), ("info", "Channel info"), ("stats", "Statistics"), ("share", "Share channel"),
                    mute, ("clear", "Clear content"), ("fingerprint", "Channel fingerprint"), ("delete", "Delete channel")]
        }
        var items: [(String, String)] = [("search", "Search"), ("info", "Channel info")]
        if c?.adminLink != nil || (c?.share == true && c?.shareLink != nil) { items.append(("share", "Share channel")) }
        items += [("clear", "Clear content"), mute, ("fingerprint", "Channel fingerprint"), ("leave", "Leave channel")]
        return items
    }

    // The creator's private messages from subscribers not read yet (Android dmUnread).
    private var dmUnread: Int { mine ? ChannelDms.unread(channelId) : 0 }

    private func scrollToMatch(_ c: ChannelRec?, _ proxy: ScrollViewProxy) {
        let hits = searchHits(c)
        guard !hits.isEmpty else { return }
        let id = hits[max(0, hits.count - 1 - min(channelMatch, hits.count - 1))]
        withAnimation { proxy.scrollTo(id, anchor: .center) }
    }

    // Results in time order; channelMatch counts from the most recent (Android matches / matchPos).
    private func searchHits(_ c: ChannelRec?) -> [String] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        return (c?.posts ?? []).filter { p in
            !p.deleted && (p.text.localizedCaseInsensitiveContains(q) || (p.langs ?? [:]).values.contains { $0.localizedCaseInsensitiveContains(q) }
                || p.files.contains { $0.name.localizedCaseInsensitiveContains(q) })
        }.map(\.id)
    }

    private var main: some View {
        let c = store.channel(channelId)
        return VStack(spacing: 0) {
            if !selected.isEmpty {
                MessageSelectionBar(count: selected.count, actions: postActions(c), onClose: { selected = [] })
            } else if searching {
                // Android's channel search: in the header, "n/m", up for older, down for more recent.
                let hits = searchHits(c)
                HStack(spacing: 0) {
                    Button { searching = false; query = ""; channelMatch = 0 } label: {
                        Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                    }
                    TextField("", text: $query, prompt: Text("Search…").foregroundColor(Palette.textMuted))
                        .font(roboto(16)).foregroundStyle(Palette.textWhite)
                        .onChange(of: query) { _, _ in channelMatch = 0 }
                    if !query.isEmpty {
                        (hits.isEmpty ? Text("No results") : Text("\(channelMatch + 1)/\(hits.count)")).font(roboto(13)).foregroundStyle(Palette.textMuted)
                            .padding(.horizontal, 6)
                    }
                    Button { if channelMatch < hits.count - 1 { channelMatch += 1 } } label: {
                        Image(systemName: "chevron.up").font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(channelMatch < hits.count - 1 ? Palette.textWhite : Palette.textMuted).frame(width: 40, height: 40)
                    }
                    .disabled(channelMatch >= hits.count - 1)
                    Button { if channelMatch > 0 { channelMatch -= 1 } } label: {
                        Image(systemName: "chevron.down").font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(channelMatch > 0 ? Palette.textWhite : Palette.textMuted).frame(width: 40, height: 40)
                    }
                    .disabled(channelMatch <= 0)
                }
                .padding(.horizontal, 4).padding(.vertical, 10)
                .background(Palette.bgDark2.ignoresSafeArea(edges: .top))
            } else {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                ChannelAvatarView(channel: c, name: c?.name ?? "", size: 40)
                VStack(alignment: .leading, spacing: 0) {
                    ChannelTitle(id: channelId, name: c?.name ?? "")
                    // Android: an imitation of COURA's name first, else the count (always for the
                    // creator, for members when the creator shows it), else what the channel is.
                    if isCouraImitation(channelId: channelId, name: c?.name ?? "") {
                        UnofficialLabel(text: "Unofficial channel", size: 13)
                    } else if mine, let n = ChannelCreator.own(channelId)?.members.count {
                        Text(n == 1 ? String(localized: "1 subscriber", bundle: AppLanguage.bundle) : String(localized: "\(n) subscribers", bundle: AppLanguage.bundle))
                            .font(roboto(13)).foregroundStyle(Palette.textMuted).lineLimit(1)
                    } else if c?.showSubs == true, let n = c?.subscribers {
                        Text(n == 1 ? String(localized: "1 subscriber", bundle: AppLanguage.bundle) : String(localized: "\(n) subscribers", bundle: AppLanguage.bundle))
                            .font(roboto(13)).foregroundStyle(Palette.textMuted).lineLimit(1)
                    } else {
                        Text(channelLabel(channelId)).font(roboto(13)).foregroundStyle(Palette.textMuted).lineLimit(1).minimumScaleFactor(0.7)
                    }
                }
                .padding(.leading, 10)
                .contentShape(Rectangle())
                .onTapGesture { showInfo = true }
                .accessibilityIdentifier("channelTitle")
                Spacer()
                // Creator: the subscribers' private messages, with their unread count (Android MailOutline).
                if mine && c?.isRoom != true && (c?.allowDm == true || !ChannelDms.list(channelId).isEmpty) {
                    Button { showInbox = true } label: {
                        Image(systemName: "envelope").font(.system(size: 19)).foregroundStyle(Palette.textWhite).frame(width: 44, height: 48)
                            .overlay(alignment: .topTrailing) {
                                if dmUnread > 0 {
                                    Text(dmUnread > 99 ? "99+" : "\(dmUnread)").font(roboto(10, .bold)).foregroundStyle(.white)
                                        .padding(.horizontal, 4).frame(minWidth: 16, minHeight: 16)
                                        .background(Capsule().fill(Palette.accentBlue)).offset(x: -4, y: 8)
                                }
                            }
                    }
                }
                // Readers: notifications on/off in one tap, showing the current state (same as Mute).
                if !mine && !staff, var ch = c {
                    Button { ch.muted.toggle(); store.upsert(ch) } label: {
                        Image(ch.muted ? "ic_bell_off" : "ic_bell").renderingMode(.template).resizable().frame(width: 22, height: 22)
                            .foregroundStyle(Palette.textWhite).frame(width: 44, height: 48)
                    }
                }
                Button { menu = true } label: {
                    Image(systemName: "ellipsis").rotationEffect(.degrees(90)).font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 10)
            .background(Palette.bgDark2.ignoresSafeArea(edges: .top))
            }
            // Closed (Android ChannelScreens: closed first, then refused), then the requests banner.
            if c?.closedByMe == true {
                Text("This channel was closed by its creator.").font(roboto(13)).foregroundStyle(Palette.textWhite)
                    .frame(maxWidth: .infinity).padding(.horizontal, 16).padding(.vertical, 10)
                    .background(Palette.danger.opacity(0.15))
            } else if c?.joinState == "refused" {
                Text("You no longer have access to this channel.").font(roboto(13)).foregroundStyle(Palette.textWhite)
                    .frame(maxWidth: .infinity).padding(.horizontal, 16).padding(.vertical, 10)
                    .background(Palette.danger.opacity(0.15))
            }
            if mine { ChannelRequestsBanner(channelId: channelId) }
            ScrollViewReader { proxy in
                // Pinned posts: the current one; a tap goes to it.
                let pinned = (c?.pinnedIds ?? []).compactMap { id in c?.posts.first { $0.id == id && !$0.deleted } }
                if !pinned.isEmpty {
                    PinnedBanner(items: pinned.map { PinnedEntry(id: $0.id, text: $0.shownText, file: $0.shownText.isEmpty ? $0.files.first : nil) }, title: "Pinned post") { id in
                        withAnimation { proxy.scrollTo(id, anchor: .center) }
                        highlightPost = id
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if highlightPost == id { highlightPost = nil } }
                    }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        let posts = (c?.posts ?? []).filter { !$0.deleted }
                        // Android's encryption notice at the top of the channel.
                        EncryptionBanner(text: "End-to-end encrypted channel. Only the people in this channel can read the posts. Every subscriber appears under a pseudonym: nobody, not even the creator, sees your COURA ID.")
                            .padding(.top, 4)
                        if posts.isEmpty {
                            Text(LocalizedStringKey(c?.joinState == "pending" && !mine ? "Your request was sent. You will see the posts once the creator accepts it." : "No recent posts. New ones will appear here."))
                                .font(roboto(14)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity).padding(.top, 40).padding(.horizontal, 24)
                        }
                        ForEach(Array(posts.enumerated()), id: \.element.id) { i, p in
                            // A day label before the first post of each day (Android).
                            if i == 0 || !Calendar.current.isDate(Date(timeIntervalSince1970: TimeInterval(posts[i - 1].ts)), inSameDayAs: Date(timeIntervalSince1970: TimeInterval(p.ts))) {
                                DayLabel(text: dayLabelText(p.ts * 1000)).frame(maxWidth: .infinity)
                            }
                            if let c { postBubble(p, c).id(p.id) }
                        }
                    }
                    .padding(.horizontal, 28).padding(.vertical, 12)
                }
                .onAppear { if let last = c?.posts.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                // The current result brought into view, its text marked (Android currentMatch).
                .onChange(of: channelMatch) { _, _ in scrollToMatch(c, proxy) }
                .onChange(of: query) { _, q in
                    ChatSearchHighlight.shared.set(searching ? q.trimmingCharacters(in: .whitespaces) : "")
                    scrollToMatch(c, proxy)
                }
                .refreshable { await ChannelEngine.sync(channelId) }
            }
            .background(ChatBackground().ignoresSafeArea())
            // The creator and administrators write here (Android ChatInputBar "Post…"), with files and polls.
            if staff && c?.closedByMe != true {
                // As Android's ChatInputBar for the creator and administrators: files, camera, voice,
                // view-once, polls (in the + sheet), and the post's language when multilingual.
                if pending.isEmpty { ChannelComposePreview(text: draft) }
                if !pending.isEmpty { AttachmentTray(files: $pending, viewOnce: $viewOnceMode) }
                HStack(alignment: .bottom, spacing: 0) {
                    if c?.multiLang == true {
                        // The post's languages (Android Translate icon), the number of versions once there are several.
                        Button { langsSheet = true } label: {
                            Image(systemName: "translate").font(.system(size: 19))
                                .foregroundStyle(postLangs.isEmpty ? Palette.textMuted.opacity(0.6) : Palette.accentBlue)
                                .frame(width: 36, height: 48)
                                .overlay(alignment: .topTrailing) {
                                    if !postLangs.isEmpty {
                                        Text("\(postLangs.count + 1)").font(roboto(10, .bold)).foregroundStyle(.white)
                                            .frame(minWidth: 16, minHeight: 16).background(Circle().fill(Palette.accentBlue)).offset(x: 2, y: 6)
                                    }
                                }
                        }
                        .padding(.leading, 4)
                    }
                    InputBar(text: $draft, onSend: postText, onAttach: { attaching = true }, onCamera: { showCamera = true },
                             onVoice: { data, secs in sendVoice(data, secs) }, disguiseConv: channelId, hasAttachments: !pending.isEmpty, viewOnce: $viewOnceMode, recordingHeight: 48, placeholder: "Post…")
                }
            } else if let c, !c.isRoom, c.allowDm == true, ["member", "pending"].contains(c.joinState), c.closedByMe != true {
                // A subscriber who may write: the wide button to the creator (Android DmWideButton).
                DmWideButton(label: (c.dmLabel ?? "").isEmpty ? (isOfficialChannel(channelId) ? String(localized: "Write to the team", bundle: AppLanguage.bundle)
                                                                 : String(localized: "Write to the creator", bundle: AppLanguage.bundle)) : (c.dmLabel ?? ""),
                             unread: ChannelDms.unread(channelId)) { showMemberDm = true }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .accessibilityIdentifier("channelWriteCreator")
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    private func decorated<V: View>(_ v: V) -> some View {
        v
        .task {
            store.markRead(channelId); Notifier.shared.openConversation = channelId
            if mine { await ChannelCreator.admit(channelId); await ChannelSocial.sync(channelId) } else { await ChannelEngine.sync(channelId) }
        }
        .navigationDestination(item: $commentsFor) { pid in ChannelCommentsView(channelId: channelId, postId: pid) }
        .navigationDestination(isPresented: $showInbox) { ChannelInboxView(channelId: channelId) }
        .navigationDestination(isPresented: $showMemberDm) { TeamChatView(channelId: channelId) }
        .navigationDestination(isPresented: $showMembers) { ChannelMembersView(channelId: channelId) }
        .sheet(isPresented: $langsSheet) { PostLanguagesSheet(mainLang: $postLang, versions: $postLangs) }
        // Editing a post: its text and, in a multilingual channel, its other-language versions (Android EditPostDialog).
        .sheet(item: Binding(get: { editingPost.flatMap { PollSpec.parse(json: $0.poll) == nil ? $0 : nil } }, set: { if $0 == nil { editingPost = nil } })) { p in
            EditPostSheet(post: p, multiLang: store.channel(channelId)?.multiLang == true || !(p.langs ?? [:]).isEmpty) { text, lang, langs in
                // Too big: the sheet stays open with the changes.
                if ChannelLong.tooLarge(text: text, lang: lang, langs: langs, files: p.files.count) {
                    Toast.shared.show(String(localized: "This post is too long. Shorten the text or remove a language.", bundle: AppLanguage.bundle)); return false
                }
                editingPost = nil
                Task { if !(await ChannelCreator.editPost(channelId, postId: p.id, text: text, lang: lang, langs: langs)) { Toast.shared.show("⚠ Unstable connection — try again") } }
                return true
            }
        }
        .navigationDestination(item: $page) { p in
            switch p {
            case "stats": ChannelStatsView(channelId: channelId)
            // Android ChannelShareModal: the QR code and the link, not the bare share sheet.
            case "share": ChannelShareView(channelId: channelId)
            default: ChannelFingerprintView(channelId: channelId)
            }
        }
        .overlay {
            if confirmClear {
                ChannelClearDialog(channelId: channelId, creator: mine) { confirmClear = false }
            }
            if confirmDelete {
                DeleteConfirmDialog(title: "Delete channel", message: "The channel and its posts will disappear for all subscribers too. This cannot be undone.",
                                    onCancel: { confirmDelete = false }) {
                    confirmDelete = false
                    Task { await ChannelCreator.closeChannel(channelId); dismiss() }
                }
            }
        }
        .navigationDestination(isPresented: $showInfo) { ChannelInfoView(channelId: channelId, onRemoved: { dismiss() }, onSearch: { searching = true }) }
        .onAppear {
            if ChannelOpen.infoFor == channelId { ChannelOpen.infoFor = nil; showInfo = true }
            // Draft, as in a conversation (Android getChannelDraft): restored on open.
            if draft.isEmpty { draft = Drafts.shared.text(channelId) }
        }
        .sheet(isPresented: Binding(get: { sharing != nil }, set: { if !$0 { sharing = nil } })) {
            ActivityView(items: [sharing ?? ""]).presentationDetents([.medium, .large])
        }
        .photosPicker(isPresented: $picking, selection: $picked, maxSelectionCount: 20, matching: .any(of: [.images, .videos]))
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            Task { for item in items { if let x = await loadPicked(item) { pending.append(PendingFile(data: x.0, name: x.1, mime: x.2)) } } }
        }
        .fileImporter(isPresented: $pickingDocs, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                for u in urls {
                    let scoped = u.startAccessingSecurityScopedResource()
                    defer { if scoped { u.stopAccessingSecurityScopedResource() } }
                    if FileLimit.fits(u), let d = try? Data(contentsOf: u) { pending.append(PendingFile(data: d, name: u.lastPathComponent, mime: FileSender.mime(for: u), original: true)) }
                }
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker(onDone: { d, n, m in showCamera = false; pending.append(PendingFile(data: d, name: n, mime: m)) }, onCancel: { showCamera = false })
        }
        .fullScreenCover(item: $viewOnceOpen) { s in
            ViewOnceView(url: s.url, kind: s.kind) { ChannelViewOnce.closed(channelId, s); viewOnceOpen = nil }
        }
        .overlay {
            if attaching {
                AttachSheet(onPick: { id in
                    attaching = false
                    switch id {
                    case "gallery": picking = true
                    case "files": pickingDocs = true
                    case "camera": showCamera = true
                    case "poll": newPoll = true
                    default: break
                    }
                }, onClose: { attaching = false })
            }
        }
        .photosPicker(isPresented: $pickingPicture, selection: $pictureItem, matching: .images)
        .onChange(of: pictureItem) { _, item in
            guard let item else { return }
            pictureItem = nil
            Task { if let d = try? await item.loadTransferable(type: Data.self), let img = UIImage(data: d) { pictureCrop = img } else { Toast.shared.show("⛔ Loading error") } }
        }
        .fullScreenCover(isPresented: Binding(get: { pictureCrop != nil }, set: { if !$0 { pictureCrop = nil } })) {
            if let src = pictureCrop {
                ProfilePhotoCropView(source: src, onCancel: { pictureCrop = nil }) { cropped in
                    pictureCrop = nil
                    guard let sk = account.privateKey() else { return }
                    Task { if !(await ChannelPictures.set(channelId, image: cropped, accountSk: sk)) { Toast.shared.show(String(localized: "Could not send the picture. Check your connection.", bundle: AppLanguage.bundle)) } }
                }
            }
        }
        .fullScreenCover(item: Binding(get: { editingPost.flatMap { PollSpec.parse(json: $0.poll) == nil ? nil : $0 } }, set: { if $0 == nil { editingPost = nil } })) { p in
            NewPollView(showHideNames: true, initial: PollSpec.parse(json: p.poll), multiLang: store.channel(channelId)?.multiLang == true,
                        lockMain: polls.votes("ch:" + channelId, p.id).contains { !$0.choices.isEmpty || $0.other },
                        onDismiss: { editingPost = nil }) { spec in
                editingPost = nil
                Task { if !(await ChannelCreator.editPoll(channelId, postId: p.id, spec: spec)) { Toast.shared.show(String(localized: "Upload failed", bundle: AppLanguage.bundle)) } }
            }
        }
        .fullScreenCover(isPresented: $newPoll) {
            NewPollView(showHideNames: true, multiLang: store.channel(channelId)?.multiLang == true, onDismiss: { newPoll = false }) { spec in
                newPoll = false
                Task { if !(await ChannelCreator.publishItem(channelId, text: "", poll: spec)) { Toast.shared.show("⚠ Unstable connection — try again") } }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            sendDocuments(urls)
        }
        .onDisappear {
            ChatSearchHighlight.shared.set("")
            ExpandedTexts.shared.forget()
            // Left unsent: "Draft: …" in the list (Android saveChannelDraft).
            Drafts.shared.set(draft, for: channelId)
            if Notifier.shared.openConversation == channelId { Notifier.shared.openConversation = nil }
            // What was seen here goes in the next receipt (§5.9).
            let id = channelId
            Task { await ChannelViews.send(id) }
        }
    }

    @ViewBuilder private var overlays: some View {
        let c = store.channel(channelId)
        if menu {
            let commentsOn = c?.commentsOpen ?? true
            DropdownMenuView(items: menuItems(c),
                             danger: ["leave"], onClose: { menu = false }) { id in
                menu = false
                if id == "share" { page = "share" }
                if id == "members" { showMembers = true }
                if id == "file" { importing = true }
                if id == "inbox" { showInbox = true }
                if id == "approve" { let on = ChannelCreator.own(channelId)?.approve != true; if on { Toast.shared.show("People who open a link first ask to join, and read only once you accept them. Current subscribers are not affected.") }; Task { await ChannelCreator.setApproval(channelId, on: on) } }
                if id == "mute", var ch = c { ch.muted.toggle(); store.upsert(ch) }
                if id == "comments" { Task { await ChannelCreator.setComments(channelId, open: !commentsOn) } }
                if id == "leave" { confirmLeave = true }
                if id == "search" { searching = true }
                if id == "info" { showInfo = true }
                if id == "stats" || id == "fingerprint" { page = id }
                if id == "clear" { confirmClear = true }
                if id == "delete" { confirmDelete = true }
            }
        }
        if let p = postMenu {
            let poll = PollSpec.parse(json: p.poll)
            // A poll is edited on its own page, as long as nobody voted (iOS has no languages page to
            // offer once votes are counted).
            let pollEditable = poll != nil && (c?.multiLang == true || !polls.votes("ch:" + channelId, p.id).contains(where: { !$0.choices.isEmpty || $0.other }))
            DropdownMenuView(items: ((poll == nil || pollEditable) && (p.author ?? channelId) == (c.map { ChannelSocial.me($0) } ?? channelId) ? [("edit", "Edit")] : []) + [("delete", "Delete")]
                             + (poll != nil && poll?.closedAt == nil ? [("close", "Close the poll")] : [])
                             + (poll == nil && c?.isRoom != true ? [("comments", p.commentsClosed == true ? "Open comments" : "Close comments")] : [])
                             + [("pin", (c?.pinnedIds ?? []).contains(p.id) ? "Unpin" : "Pin")],
                             danger: ["delete"], onClose: { postMenu = nil }) { id in
                postMenu = nil
                if id == "delete" { deleteAsk = p.id }
                if id == "edit" { editingPost = p }
                if id == "close" { confirmClosePoll = p.id }
                if id == "comments" { Task { await ChannelCreator.setPostComments(channelId, postId: p.id, open: p.commentsClosed == true) } }
                if id == "pin" {
                    if (c?.pinnedIds ?? []).contains(p.id) { Task { await ChannelCreator.pinPost(channelId, postId: p.id, pinned: false) } }
                    else { pinAsk = p.id }
                }
            }
        }
        if let p = readerMenu {
            let canReact = p.poll == nil && (c?.reactionsOpen ?? true) && c?.joinState == "member"
            DropdownMenuView(items: (canReact ? [("react", "Reactions")] : []) + [("hide", "Delete for me")],
                             onClose: { readerMenu = nil }) { id in
                readerMenu = nil
                if id == "react" { reacting = p }
                // Gone from this device only; the row stays, so a later sync does not bring it back.
                if id == "hide", var ch = store.channel(channelId), let i = ch.posts.firstIndex(where: { $0.id == p.id }) {
                    ch.posts[i].deleted = true
                    ch.posts[i].text = ""
                    for f in ch.posts[i].files { if let n = f.local { FileTransfer.remove(n) } }
                    ch.posts[i].files = []
                    store.upsert(ch)
                }
            }
        }
        if let id = pinAsk {
            PinDurationDialog(title: "How long should this post stay pinned?", note: "ctx.pin.notePost", onDismiss: { pinAsk = nil }) { dur in
                pinAsk = nil
                Task { await ChannelCreator.pinPost(channelId, postId: id, pinned: true, dur: dur) }
            }
        }
        if let p = reacting, let c {
            ZStack(alignment: .bottom) {
                Color.black.opacity(0.3).ignoresSafeArea().onTapGesture { reacting = nil }
                HStack(spacing: 0) {
                    ForEach(ChannelSocial.reactions(c), id: \.self) { e in
                        Text(e).font(.system(size: 26)).padding(.horizontal, 6).padding(.vertical, 8)
                            .onTapGesture {
                                reacting = nil
                                let current = social.reactions(channelId, post: p.id)[ChannelSocial.me(c)]?.e
                                Task { await ChannelSocial.react(channelId, post: p.id, emoji: current == e ? "" : e) }
                            }
                    }
                }
                .padding(.horizontal, 8)
                .background(Capsule().fill(Palette.bgDark2))
                .padding(.bottom, 80)
            }
        }
        if let pid = deleteAsk {
            DeleteConfirmDialog(title: "Delete?", onCancel: { deleteAsk = nil }) {
                deleteAsk = nil
                Task { await ChannelCreator.deletePost(channelId, postId: pid) }
            }
        }

        // Closing a poll asks first (Android confirmClosePoll).
        if let pid = confirmClosePoll {
            DeleteConfirmDialog(title: "Close the poll?", message: "Nobody will be able to vote any more. The results stay visible.",
                                confirmLabel: "Close the poll", onCancel: { confirmClosePoll = nil }) {
                confirmClosePoll = nil
                Task { await ChannelCreator.closePoll(channelId, postId: pid) }
            }
        }
        if confirmLeave {
            DeleteConfirmDialog(title: "Leave channel", confirmLabel: "Confirm", onCancel: { confirmLeave = false }) {
                confirmLeave = false
                Task { await ChannelEngine.leave(channelId) }
                ChannelSocialStore.shared.forget(channelId)
                dismiss()
            }
        }
    }

    @ViewBuilder
    private func postBubble(_ p: ChannelPost, _ c: ChannelRec) -> some View {
        let commentCount = social.comments(channelId, post: p.id).count
        let showComments = p.status == nil && (ChannelSocial.canComment(c, p) || commentCount > 0)
        // Android canReact / showReactions: the chips and "+" inside the post, never under a poll.
        let canReact = p.status == nil && (c.reactionsOpen ?? true) && c.closedByMe != true && (mine || c.joinState == "member")
        let hasReactions = social.reactions(channelId, post: p.id).contains { !$0.value.e.isEmpty }
        let showReactions = p.poll == nil && (canReact || hasReactions)
        // As wide as its text, like a conversation bubble; with a bottom row, a poll or files, the whole feed width.
        let wide = showComments || showReactions || p.poll != nil || !p.files.isEmpty
        let size = MessageFontSize.size(settings.messageFontSize)
        HStack(spacing: 0) {
            PostColumn(wide: wide) {
                if let spec = PollSpec.parse(json: p.poll) {
                    PollCard(spec: spec.localized(c.preferredLang ?? AppLanguage.locale.language.languageCode?.identifier), votes: polls.votes("ch:" + channelId, p.id), myId: ChannelSocial.me(c), isAuthor: (p.author ?? channelId) == ChannelSocial.me(c),
                             shuffleSeed: p.id + ChannelSocial.me(c),
                             laterMember: !mine && c.pollsForEarlierMembers && (c.myJoinDay ?? 0) > p.ts,
                             canSeeVoters: mine || c.iAmAdmin) { choices, other, text in
                        Task { await ChannelSocial.vote(channelId, post: p.id, choices: choices, other: other, otherText: text) }
                    }
                    .padding(12)
                } else if !p.files.isEmpty {
                    // Android ChannelMediaPost: the files across the card, each with its time, the
                    // caption with the last one.
                    mediaFiles(p, c)
                } else {
                    if !p.text.isEmpty {
                        // The conversation's text: its size from Appearance, line height 1.6× (Android PostBubble).
                        FoldedText(text: linkified(p.shown(c.preferredLang).text, sent: false), key: p.shown(c.preferredLang).text, font: roboto(size),
                                   color: Palette.textWhite, lineSpacing: size * (1.6 - 1.17))
                            .padding(.vertical, size * (1.6 - 1.17) / 2)
                            .padding(.horizontal, 12).padding(.top, 8)
                        if let lp = p.preview { LinkPreviewCard(preview: lp).padding(.horizontal, 12).padding(.top, 4) }
                        // The rest of a long post, from a server its author chose: on a tap.
                        if p.longRef != nil {
                            Button { ChannelLong.fetch(channelId, post: p.id, tapped: true) } label: {
                                Label("Download", systemImage: "arrow.down.circle").font(roboto(13, .semibold)).foregroundStyle(Palette.accentBlue)
                            }
                            .buttonStyle(.plain).padding(.horizontal, 12).padding(.top, 4)
                            .onAppear { ChannelLong.fetch(channelId, post: p.id, tapped: false) }
                        }
                    }
                }
                // Android's bottom-right row: language, signature, "edited", views, time, ticks. A post
                // of files keeps only the first three here: its time is with each file.
                let dim = Palette.textWhite.opacity(0.55)
                let filesPost = !p.files.isEmpty && p.poll == nil
                let signed = c.sign == true && p.author != nil && p.author != channelId
                if !filesPost || p.versions.count >= 2 || signed || p.editedAt != nil {
                HStack(spacing: 0) {
                    // A multilingual post: the language shown; a tap lists every version.
                    if p.versions.count >= 2 {
                        LanguageChip(versions: p.versions.map(\.code), shown: p.shown(c.preferredLang).code) { code in
                            if var ch = ChannelStore.shared.channel(channelId) { ch.preferredLang = code; ChannelStore.shared.upsert(ch) }
                        }
                        .padding(.trailing, 6)
                    }
                    // Signed posts (§5.7): "— Name" in italics, its pseudonym when it has no name.
                    if c.sign == true, let a = p.author, a != channelId {
                        let n = c.admins?.first(where: { $0.pk == a })?.name.flatMap { $0.isEmpty ? nil : $0 } ?? channelPseudonym(a, channelId: channelId)
                        Text("— " + n).font(roboto(11)).italic().foregroundStyle(dim).padding(.trailing, 6)
                    }
                    if p.editedAt != nil { Text("edited").font(roboto(11)).foregroundStyle(dim).padding(.trailing, 4) }
                    if !filesPost {
                        postMeta(p, c, color: dim)
                    }
                }
                .padding(.horizontal, filesPost ? 10 : 7).padding(.bottom, filesPost ? 6 : 3)
                .frame(maxWidth: .infinity, alignment: .trailing)
                }
                if showReactions {
                    PostReactionsRow(channel: c, post: p, canReact: canReact && selected.isEmpty)
                }
                if showComments {
                    commentsRow(p, c, count: commentCount)
                }
            }
            // A post of files is one card with round corners (Android ChannelMediaPost); a text post
            // the conversation's received bubble.
            .background(Group {
                if !p.files.isEmpty && p.poll == nil { RoundedRectangle(cornerRadius: 12).fill(Palette.bubbleReceived) }
                else { UnevenRoundedRectangle(topLeadingRadius: 8, bottomLeadingRadius: 2, bottomTrailingRadius: 8, topTrailingRadius: 8).fill(Palette.bubbleReceived) }
            })
            .clipShape(RoundedRectangle(cornerRadius: !p.files.isEmpty && p.poll == nil ? 12 : 2))
            .onAppear { ChannelViews.markSeen(channelId, post: p.id) }
            // Drawn over the post: selected, or just reached from the pinned banner (Android 0x40 / 0x29 2563eb).
            .overlay(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0x2563eb).opacity(selected.contains(p.id) ? 0.25 : highlightPost == p.id ? 0.16 : 0)).allowsHitTesting(false))
            .contentShape(Rectangle())
            .onTapGesture {
                guard !selected.isEmpty else { return }
                if selected.contains(p.id) { selected.remove(p.id) } else { selected.insert(p.id) }
            }
            .onLongPressGesture(minimumDuration: 0.4) {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                if selected.isEmpty { selected.insert(p.id) }
            }
            Spacer(minLength: 0)
        }
    }

    // The post's bottom row, as wide as it (Android CommentsRow): "Leave a comment", or the number of
    // comments with the last commenters' pictures; the whole row opens the comments.
    private func commentsRow(_ p: ChannelPost, _ c: ChannelRec, count: Int) -> some View {
        // A lighter blue than the accent, so the row stays discreet under the post.
        let blue = scheme == .dark ? Color(hex: 0x6AB0F3) : Color(hex: 0x3A8EE6)
        var seen = Set<String>()
        let faces = social.comments(channelId, post: p.id).filter { !$0.deleted }.sorted { $0.ts > $1.ts }
            .filter { seen.insert($0.author).inserted }.prefix(3)
        return VStack(spacing: 0) {
            Rectangle().fill(Palette.textWhite.opacity(0.10)).frame(height: 0.5)
            Button { commentsFor = p.id } label: {
                HStack(spacing: 10) {
                    if count == 0 || faces.isEmpty {
                        Image("ic_comment_round").renderingMode(.template).resizable().frame(width: 20, height: 20).foregroundStyle(blue)
                    } else {
                        // Overlapping, the most recent in front.
                        ZStack(alignment: .leading) {
                            ForEach(Array(faces.reversed().enumerated()), id: \.offset) { i, cm in
                                Group {
                                    if cm.author == channelId { ChannelAvatarView(channel: c, name: c.name, size: 21) }
                                    else { MemberAvatar(pk: cm.author, name: cm.name ?? channelPseudonym(cm.author, channelId: channelId), size: 21) }
                                }
                                    .padding(1.5).background(Circle().fill(Palette.bubbleReceived))
                                    .padding(.leading, CGFloat(faces.count - 1 - i) * 14)
                            }
                        }
                    }
                    Text(count > 0 ? String(format: count == 1 ? String(localized: "%lld comment", bundle: AppLanguage.bundle) : String(localized: "%lld comments", bundle: AppLanguage.bundle), count)
                                   : String(localized: "Leave a comment", bundle: AppLanguage.bundle))
                        .font(roboto(15, .medium)).foregroundStyle(blue)
                    Spacer()
                    Image("mi_keyboard_arrow_right").renderingMode(.template).resizable().frame(width: 24, height: 24).foregroundStyle(blue)
                }
                .padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 9).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("postComments")
        }
    }

    // Views (for the staff), time and the author's ticks, in that order (Android PostViewsInline,
    // TimeText, PostTickInline).
    @ViewBuilder private func postMeta(_ p: ChannelPost, _ c: ChannelRec, color: Color) -> some View {
        if (mine || staff) && p.status == nil, let v = p.seenCount {
            Image("mo_visibility").renderingMode(.template).resizable().frame(width: 13, height: 13).foregroundStyle(color)
            Text(v >= 10000 ? String(v / 1000) + "k" : String(v)).font(roboto(11)).foregroundStyle(color).padding(.leading, 2).padding(.trailing, 16)
        }
        pinAwareText(((c.pinnedIds.contains(p.id)) ? "📌 " : "") + messageTime(p.ts * 1000), size: 11).font(roboto(11)).foregroundStyle(color)
        if mine || (staff && p.author == c.memberPk) { PostTicks(post: p).padding(.leading, 3) }
    }

    // A post's files (Android ChannelMediaPost): two photos or videos or more in one grid across the
    // card, the rest one under the other at the card's width (voice, audio, document, view-once);
    // each shows its time, on the picture without a caption; the caption goes with the last file,
    // the time then on its own line under it.
    @ViewBuilder private func mediaFiles(_ p: ChannelPost, _ c: ChannelRec) -> some View {
        let width = UIScreen.main.bounds.width - 56
        let caption = p.shown(c.preferredLang).text
        let visual = p.files.indices.filter { (p.files[$0].kind == "image" || p.files[$0].kind == "video") && p.files[$0].viewOnce != true }
        let grid = visual.count >= 2 ? visual : []
        let rest = p.files.indices.filter { !grid.contains($0) }
        // A post going out (local, Android "local-"): its files with their upload circle.
        let going = p.status == "pending" || p.status == "failed"
        let msg = { (i: Int) in ChatStore.Message(id: p.id + "-" + String(i), text: "", ts: p.ts * 1000, sent: going,
                                                   status: p.status == "failed" ? "error" : going ? "sending" : "received", file: p.files[i]) }
        let dim = Palette.textWhite.opacity(0.6)
        VStack(alignment: .leading, spacing: 0) {
            if !grid.isEmpty {
                let cells = grid.map(msg)
                MediaGridBubble(msgs: cells, onOpen: { cm in if let k = cells.firstIndex(where: { $0.id == cm.id }) { open(p, grid[k]) } },
                                showMeta: false, width: width)
                    .overlay(alignment: .bottomTrailing) { if rest.isEmpty && caption.isEmpty { timePills(p, c) } }
            }
            ForEach(rest, id: \.self) { i in
                let f = p.files[i]
                let withCaption = (i == rest.last) && !caption.isEmpty
                Group {
                    if f.viewOnce == true {
                        ViewOnceBubble(message: { var m = msg(i); m.opened = f.opened; return m }(), file: f, onOpen: { open(p, i) }, showTime: !withCaption)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                    } else if f.kind == "image" || f.kind == "video" {
                        let ratio: CGFloat = (f.width ?? 0) > 0 && (f.height ?? 0) > 0 ? CGFloat(f.height!) / CGFloat(f.width!) : 0.75
                        MediaBubble(message: msg(i), file: f, onOpen: { open(p, i) }, cell: CGSize(width: width, height: width * ratio))
                            .overlay(alignment: .bottomTrailing) { if !withCaption { timePills(p, c) } }
                    } else if f.kind == "audio" {
                        // A voice post: the channel's picture beside the waveform.
                        VoiceBubble(message: msg(i), file: f, avatarId: channelId, avatarName: c.name, onDownload: { open(p, i) })
                            .padding(.horizontal, 4)
                    } else if f.kind == "audiofile" {
                        AudioFileBubble(message: msg(i), file: f, onDownload: { open(p, i) }).padding(.horizontal, 4)
                    } else {
                        Button { open(p, i) } label: {
                            // A full-width card (Android WideDocumentHeader): larger icon, the name on two lines, "size · EXT".
                            HStack(spacing: 12) {
                                FileTypeIcon(type: FileKind.type(name: f.name, mime: f.mime), size: 44)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(f.name.isEmpty ? String(localized: "File", bundle: AppLanguage.bundle) : f.name).font(roboto(15, .semibold)).foregroundStyle(Palette.textWhite).lineLimit(2)
                                    Text([f.size > 0 ? formatSize(f.size) : "", (f.name as NSString).pathExtension.uppercased()].filter { !$0.isEmpty }.joined(separator: " · "))
                                        .font(roboto(12)).foregroundStyle(Palette.textWhite.opacity(0.6)).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                if !withCaption {
                                    HStack(spacing: 0) { postMeta(p, c, color: Palette.textWhite.opacity(0.45)) }.frame(maxHeight: .infinity, alignment: .bottom)
                                }
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 14).padding(.vertical, 12)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if !caption.isEmpty {
                // The caption across the card, views and time on their own line under it (Android CaptionWithMeta).
                VStack(alignment: .trailing, spacing: 2) {
                    Text(linkified(caption, sent: false)).font(roboto(16)).foregroundStyle(Palette.textWhite.opacity(0.9)).tint(linkGreen)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 0) { postMeta(p, c, color: dim) }
                }
                .padding(.horizontal, 10).padding(.top, 4).padding(.bottom, 6)
            }
        }
        .frame(width: width, alignment: .leading)
    }

    // Over a picture without a caption: the views in their own dark pill, then the time (Android).
    @ViewBuilder private func timePills(_ p: ChannelPost, _ c: ChannelRec) -> some View {
        HStack(spacing: 6) {
            if (mine || staff) && p.status == nil, let v = p.seenCount {
                HStack(spacing: 2) {
                    Image("mo_visibility").renderingMode(.template).resizable().frame(width: 13, height: 13)
                    Text(v >= 10000 ? String(v / 1000) + "k" : String(v)).font(roboto(11))
                }
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.5)))
            }
            HStack(spacing: 0) {
                pinAwareText(((c.pinnedIds.contains(p.id)) ? "📌 " : "") + messageTime(p.ts * 1000), size: 11).font(roboto(11))
                if mine || (staff && p.author == c.memberPk) { PostTicks(post: p).padding(.leading, 3) }
            }
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.5)))
        }
        .foregroundStyle(.white)
        .padding(4)
    }

    // A text post, in its language and its other versions when the channel is multilingual.
    private func postText() {
        // Waiting files: one post with them, the text as its caption (Android).
        if !pending.isEmpty {
            // Photos and videos first, then the other files (Android ChannelComposer.sendNow).
            let isVisual = { (f: PendingFile) in f.mime.hasPrefix("image/") || f.mime.hasPrefix("video/") }
            let files = pending.filter(isVisual) + pending.filter { !isVisual($0) }
            pending = []
            let caption = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            draft = ""
            sendLoaded(files.map { ($0.data, $0.name, $0.mime) }, caption: caption)
            return
        }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        let langs = postLangs.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let lang = store.channel(channelId)?.multiLang == true ? postLang : nil
        if ChannelLong.tooLarge(text: text, lang: lang, langs: langs) {
            draft = text
            Toast.shared.show(String(localized: "This post is too long. Shorten the text or remove a language.", bundle: AppLanguage.bundle)); return
        }
        postLangs = [:]
        Task { if !(await ChannelCreator.publishItem(channelId, text: text, lang: lang, langs: langs)) { Toast.shared.show("⚠ Unstable connection — try again") } }
    }

    // Photos and videos picked for a post: prepared (metadata gone) and uploaded, then one post.
    private func sendFiles(_ items: [PhotosPickerItem]) {
        let caption = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = ""
        Task {
            var loaded: [(Data, String, String)] = []
            for item in items { if let x = await loadPicked(item) { loaded.append(x) } }
            sendLoaded(loaded, caption: caption)
        }
    }

    // Files of one post (a voice message: its length); view-once when the switch is on (Android).
    private func sendLoaded(_ loaded: [(Data, String, String)], caption: String, voiceSeconds: Int? = nil) {
        guard let sk = account.privateKey(), !loaded.isEmpty else { return }
        let once = viewOnceMode
        viewOnceMode = false
        sending = true
        let cid = channelId
        Task {
            defer { sending = false }
            var prepared: [Attachment] = []
            for x in loaded {
                guard var a = await FileSender.prepare(x.0, name: x.1, mime: x.2, id: UUID().uuidString.lowercased(), voiceSeconds: voiceSeconds) else { continue }
                if once && ViewOnce.kinds.contains(a.kind) { a.viewOnce = true; a.thumb = nil }
                prepared.append(a)
            }
            guard !prepared.isEmpty else { return }
            // At most 20 files per post, as receivers read them; the caption with the last post
            // (Android MAX_POST_FILES).
            let chunks = stride(from: 0, to: prepared.count, by: 20).map { Array(prepared[$0..<min($0 + 20, prepared.count)]) }
            for (n, chunk) in chunks.enumerated() {
                let text = n == chunks.count - 1 ? caption : ""
                // The post shows at once, each file with its upload circle (Android addPendingFilesPost).
                let localId = "local-" + UUID().uuidString.lowercased()
                if var c = ChannelStore.shared.channel(cid) {
                    var post = ChannelPost(id: localId, text: text, files: chunk, ts: max(ChannelEngine.now(), (c.posts.last?.ts ?? 0) + 1))
                    post.status = "pending"
                    c.posts.append(post)
                    ChannelStore.shared.upsert(c)
                }
                var uploaded: [Attachment] = []
                for (i, a) in chunk.enumerated() {
                    guard let up = await FileSender.upload(a, accountSk: sk, progressId: localId + "-" + String(i)) else { break }
                    uploaded.append(up)
                }
                let ok = uploaded.count == chunk.count
                if ok, var c = ChannelStore.shared.channel(cid) {
                    c.posts.removeAll { $0.id == localId }
                    ChannelStore.shared.upsert(c)
                }
                let published = ok ? await ChannelCreator.publishItem(cid, text: text, files: uploaded) : false
                if !published {
                    // Kept with its error, as Android's failed post.
                    if !ok, var c = ChannelStore.shared.channel(cid), let k = c.posts.firstIndex(where: { $0.id == localId }) {
                        c.posts[k].status = "failed"
                        ChannelStore.shared.upsert(c)
                    }
                    Toast.shared.show("⚠ Unstable connection — try again"); return
                }
            }
        }
    }

    // A voice post, disguised as chosen for this channel (Android sendChannelVoice).
    private func sendVoice(_ data: Data, _ secs: Int) {
        let mode = VoiceDisguise.sendMode(channelId)
        guard mode != VoiceDisguise.off else { sendLoaded([(data, "voice.aac", "audio/aac")], caption: "", voiceSeconds: secs); return }
        Task.detached {
            let out = VoiceDisguise.apply(data, mode: mode)
            await MainActor.run {
                guard let out else { Toast.shared.show(String(localized: "Couldn't disguise the voice: the message was not sent.", bundle: AppLanguage.bundle)); return }
                sendLoaded([(out, "voice.aac", "audio/aac")], caption: "", voiceSeconds: secs)
            }
        }
    }

    private func sendDocuments(_ urls: [URL]) {
        guard let sk = account.privateKey() else { return }
        sending = true
        Task {
            defer { sending = false }
            var files: [Attachment] = []
            for u in urls {
                let scoped = u.startAccessingSecurityScopedResource()
                defer { if scoped { u.stopAccessingSecurityScopedResource() } }
                guard FileLimit.fits(u), let data = try? Data(contentsOf: u),
                      let a = await FileSender.prepare(data, name: u.lastPathComponent, mime: FileSender.mime(for: u), id: UUID().uuidString.lowercased(), original: true),
                      let up = await FileSender.upload(a, accountSk: sk) else { continue }
                files.append(up)
            }
            guard !files.isEmpty, await ChannelCreator.publishItem(channelId, text: "", files: files) else {
                Toast.shared.show("⚠ Unstable connection — try again"); return
            }
        }
    }

    // A file of a post: fetched, then a photo or a video opens here; a view-once one, once.
    // A file post that could not go out: a tap on it sends it again (Android onRetry), its files
    // still on this phone.
    private func retryPost(_ p: ChannelPost) {
        guard let sk = account.privateKey() else { return }
        let cid = channelId
        func mark(_ status: String) {
            guard var c = ChannelStore.shared.channel(cid), let k = c.posts.firstIndex(where: { $0.id == p.id }) else { return }
            c.posts[k].status = status
            ChannelStore.shared.upsert(c)
        }
        mark("pending")
        Task {
            var uploaded: [Attachment] = []
            for (i, a) in p.files.enumerated() {
                guard let up = await FileSender.upload(a, accountSk: sk, progressId: p.id + "-" + String(i)) else { break }
                uploaded.append(up)
            }
            guard uploaded.count == p.files.count else { mark("failed"); Toast.shared.show("⚠ Unstable connection — try again"); return }
            if var c = ChannelStore.shared.channel(cid) { c.posts.removeAll { $0.id == p.id }; ChannelStore.shared.upsert(c) }
            if !(await ChannelCreator.publishItem(cid, text: p.text, files: uploaded)) { Toast.shared.show("⚠ Unstable connection — try again") }
        }
    }

    private func open(_ p: ChannelPost, _ i: Int) {
        if p.status == "failed" { retryPost(p); return }
        if p.status == "pending" { return }
        if ChannelViewOnce.open(channelId, post: p, index: i, mine: mine, show: { viewOnceOpen = ChannelViewOnce.Shown(post: p.id, index: i, url: $0, kind: $1) }) { return }
        let f = p.files[i]
        if let u = f.localURL, FileManager.default.fileExists(atPath: u.path) {
            if f.kind != "audio" { viewer = viewerFor(p, i) }
            return
        }
        let cid = channelId
        MediaDownloads.shared.fetch(f, message: p.id + "-\(i)") { done in
            guard var c = ChannelStore.shared.channel(cid), let pi = c.posts.firstIndex(where: { $0.id == p.id }), i < c.posts[pi].files.count else { return }
            c.posts[pi].files[i] = done
            ChannelStore.shared.upsert(c)
            if done.kind == "image" || done.kind == "video", let np = c.posts.first(where: { $0.id == p.id }) { viewer = viewerFor(np, i) }
        }
    }

    // The files of a post as the viewer's pages: its photos and videos together, any other alone.
    private func viewerFor(_ p: ChannelPost, _ i: Int) -> ViewerState {
        let page = { (k: Int) in ChatStore.Message(id: p.id + "-\(k)", text: "", ts: p.ts * 1000, sent: mine, status: "sent", file: p.files[k]) }
        let media = { (k: Int) in p.files[k].kind == "image" || p.files[k].kind == "video" }
        let who = store.channel(channelId)?.name ?? ""
        guard media(i) else { return ViewerState(items: [page(i)], index: 0, title: who) }
        let ks = p.files.indices.filter { media($0) && p.files[$0].viewOnce != true && p.files[$0].localURL != nil }
        if p.files[i].kind == "video" || ks.count < 2 { return ViewerState(items: [page(i)], index: 0, title: who) }
        return ViewerState(items: ks.map(page), index: ks.firstIndex(of: i) ?? 0, feed: true, title: who)
    }
}

// Under a multilingual post (Android LanguageChip): "🌐 FR", a globe (languages, not an online
// translation tool). A tap lists every version by its own name; the one picked stays for the channel.
struct LanguageChip: View {
    let versions: [String]
    let shown: String
    let onPick: (String) -> Void
    @State private var open = false
    var body: some View {
        Button { open = true } label: {
            HStack(spacing: 3) {
                Image(systemName: "globe").font(.system(size: 13)).foregroundStyle(Palette.accentBlue)
                Text((shown.isEmpty ? "?" : shown).uppercased()).font(roboto(11, .bold)).foregroundStyle(Palette.accentBlue)
            }
            .padding(.horizontal, 5).padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .confirmationDialog(String(localized: "Languages of the post", bundle: AppLanguage.bundle), isPresented: $open, titleVisibility: .visible) {
            ForEach(versions, id: \.self) { code in
                Button((code == shown ? "✓ " : "") + Self.ownName(code)) { if code != shown { onPick(code) } }
            }
        } message: { Text("Translations made by the channel.") }
    }
    // A language by its own name (Français, Русский, English), as a reader of it recognizes it.
    static func ownName(_ code: String) -> String {
        guard !code.isEmpty else { return "?" }
        let l = Locale(identifier: code)
        return (l.localizedString(forLanguageCode: code) ?? code).capitalized(with: l)
    }
}

// Editing a post (Android EditPostDialog): its main text and every other-language version, which can
// be changed, added or removed; empty ones are dropped. onSave false: kept open (too big).
struct EditPostSheet: View {
    let post: ChannelPost
    let multiLang: Bool
    let onSave: (String, String?, [String: String]) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var lang = AppLanguage.locale.language.languageCode?.identifier ?? "en"
    @State private var langs: [String: String] = [:]
    @State private var langsSheet = false
    @State private var editingLang: String?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                // The main version's language over its text, once there are others (Android).
                if multiLang && (!langs.isEmpty || !(post.lang ?? "").isEmpty) {
                    Text(PostLanguagesSheet.name(lang)).font(roboto(14, .semibold)).foregroundStyle(Palette.textWhite)
                }
                TextEditor(text: $text).font(roboto(16)).foregroundStyle(Palette.textWhite)
                    .scrollContentBackground(.hidden)
                    .padding(8).background(RoundedRectangle(cornerRadius: 12).fill(Palette.surfaceBg))
                    .accessibilityIdentifier("editPostText")
                if multiLang {
                    // One line per other version, its text behind the pencil.
                    ForEach(PostLanguagesSheet.codes.filter { langs[$0] != nil }, id: \.self) { code in
                        Button { editingLang = code } label: {
                            HStack {
                                Text(PostLanguagesSheet.name(code)).font(roboto(15)).foregroundStyle(Palette.textWhite)
                                Spacer()
                                Image(systemName: "pencil").font(.system(size: 17)).foregroundStyle(Palette.textMuted)
                            }
                            .padding(.vertical, 8).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    let free = PostLanguagesSheet.codes.filter { langs[$0] == nil && $0 != lang }
                    if !free.isEmpty {
                        Menu {
                            ForEach(free, id: \.self) { c in Button(PostLanguagesSheet.name(c)) { editingLang = c } }
                        } label: { Text("+ Add a language").font(roboto(15, .medium)).foregroundStyle(Palette.appAccent) }
                    }
                }
            }
            .padding(16)
            .background(Palette.bgDark.ignoresSafeArea())
            .navigationTitle(Text("Edit post"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !clean.isEmpty else { return }
                        let kept = langs.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                        if onSave(clean, multiLang ? lang : nil, kept) { dismiss() }
                    }
                }
            }
        }
        .sheet(isPresented: $langsSheet) { PostLanguagesSheet(mainLang: $lang, versions: $langs) }
        .sheet(isPresented: Binding(get: { editingLang != nil }, set: { if !$0 { editingLang = nil } })) {
            if let code = editingLang {
                LanguageTextSheet(code: code, initial: langs[code] ?? "", exists: langs[code] != nil) { value in
                    if let value { langs[code] = value.isEmpty ? nil : value } else { langs[code] = nil }
                    editingLang = nil
                } onCancel: { editingLang = nil }
            }
        }
        .onAppear {
            text = post.text
            if let l = post.lang, !l.isEmpty { lang = l }
            langs = post.langs ?? [:]
        }
    }
}

// One language's text in its own editor (Android LanguageTextDialog): kept when not empty, Delete
// removes the language. onDone(nil) = delete.
struct LanguageTextSheet: View {
    let code: String
    let initial: String
    let exists: Bool
    let onDone: (String?) -> Void
    let onCancel: () -> Void
    @State private var text = ""
    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                ZStack(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(String(format: String(localized: "Text in %@", bundle: AppLanguage.bundle), PostLanguagesSheet.name(code)))
                            .font(roboto(16)).foregroundStyle(Palette.textMuted).padding(.horizontal, 13).padding(.vertical, 16)
                    }
                    TextEditor(text: $text).font(roboto(16)).foregroundStyle(Palette.textWhite)
                        .scrollContentBackground(.hidden).padding(8)
                }
                .background(RoundedRectangle(cornerRadius: 12).fill(Palette.surfaceBg))
                if exists {
                    Button { onDone(nil) } label: { Text("Delete").font(roboto(15, .medium)).foregroundStyle(Palette.danger) }
                }
            }
            .padding(16)
            .background(Palette.bgDark.ignoresSafeArea())
            .navigationTitle(Text(PostLanguagesSheet.name(code)))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onCancel) }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { onDone(text.trimmingCharacters(in: .whitespacesAndNewlines)) } }
            }
        }
        .onAppear { text = initial }
    }
}

// A post's column (Android PostBubble): as wide as its widest piece of content, up to the space
// available; the whole width once it has a bottom row, a poll or files. Every piece gets that width,
// so the time row sits at the right edge.
struct PostColumn: Layout {
    var wide: Bool
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = width(proposal, subviews)
        let h = subviews.reduce(CGFloat(0)) { $0 + $1.sizeThatFits(ProposedViewSize(width: w, height: nil)).height }
        return CGSize(width: w, height: h)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for v in subviews {
            let s = v.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            v.place(at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: bounds.width, height: s.height))
            y += s.height
        }
    }
    private func width(_ proposal: ProposedViewSize, _ subviews: Subviews) -> CGFloat {
        let avail = proposal.width ?? .infinity
        if wide && avail.isFinite { return avail }
        let ideal = subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        return min(avail, ideal)
    }
}
