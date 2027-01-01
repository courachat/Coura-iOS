import SwiftUI

// What readers add to a channel's posts (CHANNELS.md §5.5, Android ChannelManager postComment /
// react / vote / syncCommentsBatch): comments, reactions and poll votes, each signed with the
// reader's pseudonym (the channel key for the creator), encrypted with the current key and
// published under the post's comment tag. A member's item carries its attestation (§7.4), so only
// admitted members count.
struct ChannelComment: Codable, Identifiable, Equatable {
    let id: String
    let postId: String
    let author: String
    var name: String?
    var text: String
    var replyTo: String?
    let ts: Int64            // seconds
    var editedAt: Int64? = nil
    var deleted = false
}

struct ChannelReaction: Codable, Equatable { var e: String; var at: Int64 }

@MainActor
final class ChannelSocialStore: ObservableObject {
    // This account's own (AccountSpace).
    static var shared: ChannelSocialStore { AccountSpace.current.object(ChannelSocialStore.self) { ChannelSocialStore() } }
    let space = AccountSpace.current
    struct State: Codable { var comments: [ChannelComment] = []; var reactions: [String: [String: ChannelReaction]] = [:] }
    @Published private(set) var byChannel: [String: State] = [:]
    private var url: URL { space.dir.appendingPathComponent("channel_social.json") }

    init() {
        if let d = Sealed.read(url), let s = try? JSONDecoder().decode([String: State].self, from: d) { byChannel = s }
    }
    private func save() {
        if let d = try? JSONEncoder().encode(byChannel) { try? Sealed.write(d, to: url) }
    }
    func reset() { byChannel = [:]; save() }
    func forget(_ channel: String) { byChannel[channel] = nil; save() }
    func restore(_ channel: String, _ s: State) { byChannel[channel] = s; save() }

    func comments(_ channel: String, post: String) -> [ChannelComment] {
        (byChannel[channel]?.comments ?? []).filter { $0.postId == post && !$0.deleted }.sorted { $0.ts < $1.ts }
    }
    func comment(_ channel: String, _ id: String) -> ChannelComment? { byChannel[channel]?.comments.first { $0.id == id } }
    func upsert(_ channel: String, _ c: ChannelComment) {
        var s = byChannel[channel] ?? State()
        if let i = s.comments.firstIndex(where: { $0.id == c.id }) { s.comments[i] = c } else { s.comments.append(c) }
        byChannel[channel] = s; save()
    }
    // A reader's latest reaction (empty: taken back); never an older one over a newer one.
    @discardableResult
    func react(_ channel: String, post: String, who: String, e: String, at: Int64) -> Bool {
        var s = byChannel[channel] ?? State()
        var r = s.reactions[post] ?? [:]
        if let cur = r[who], cur.at >= at { return false }
        r[who] = ChannelReaction(e: e, at: at)
        s.reactions[post] = r
        byChannel[channel] = s; save()
        return true
    }
    func setReaction(_ channel: String, post: String, who: String, _ r: ChannelReaction?) {
        var s = byChannel[channel] ?? State()
        s.reactions[post, default: [:]][who] = r
        byChannel[channel] = s; save()
    }
    func reactions(_ channel: String, post: String) -> [String: ChannelReaction] { byChannel[channel]?.reactions[post] ?? [:] }
}

@MainActor
enum ChannelSocial {
    static let defaultReactions = ["👍", "❤️", "🔥", "👏", "🎉", "😂", "😢", "🙏"]

    private static func pool(_ c: ChannelRec) -> RelayPool { RelayPool(relays: c.relays.isEmpty ? RelayPool.defaultRelays : Array(c.relays.prefix(5))) }

    // The key this account signs with here: the channel's for its creator, else its pseudonym.
    static func signer(_ c: ChannelRec) -> Data { ChannelCreator.own(c.id)?.channelSk ?? c.memberSk }
    static func me(_ c: ChannelRec) -> String { ChannelCreator.isMine(c.id) ? c.id : c.memberPk }

    static func reactions(_ c: ChannelRec) -> [String] {
        let set = (c.reactionSet ?? []).filter { Reactions.choices.contains($0) }
        return set.isEmpty ? defaultReactions : Array(set.prefix(8))
    }

    // A member's item carries its attestation for the key it is written with (§7.4).
    private static func attested(_ c: ChannelRec, _ g: Int, _ item: [String: Any]) -> [String: Any]? {
        if ChannelCreator.isMine(c.id) { return item }
        guard let a = c.atts?[String(g)], let bar = a.firstIndex(of: "|") else { return nil }
        var out = item
        out["att"] = String(a[..<bar]); out["att_j"] = Int64(a[a.index(after: bar)...]) ?? 0
        return out
    }

    // Wraps an item under a post's comment tag, with the current key; published on the channel.
    private static func publishOnPost(_ c: ChannelRec, post: ChannelPost, item: [String: Any], at: Int64) async -> (id: String, sent: Bool)? {
        guard let key = c.keys.max(by: { $0.g < $1.g }), let ck = try? couraChannelContentKeys(contentKey: key.key),
              let body = attested(c, key.g, item) else { return nil }
        guard let tag = try? couraChannelCommentTag(tagKey: ck.tagKey, postIdHex: post.id) else { return nil }
        let exp = postExpiration(c, post)
        let sk = signer(c), content = jsonString(body), published = UInt64(ChannelEngine.now()), encKey = ck.encKey, expU = exp.map { UInt64($0) }
        guard let w = try? couraChannelWrap(signingSk: sk, content: content, createdAt: UInt64(at), publishedAt: published,
                                            convKey: encKey, tag: tag, expiration: expU, kemCt: nil, staffTagKey: nil, powBits: 0)
        else { return nil }
        // The same item with proof of work when a flooded relay asks for it (§7.5).
        let sent = await pool(c).publish(Publisher.eventJson(w.outer)) { bits in
            (try? couraChannelWrap(signingSk: sk, content: content, createdAt: UInt64(at), publishedAt: published,
                                   convKey: encKey, tag: tag, expiration: expU, kemCt: nil, staffTagKey: nil, powBits: bits)).map { Publisher.eventJson($0.outer) }
        } > 0
        return (w.inner.id, sent)
    }

    private static func postExpiration(_ c: ChannelRec, _ p: ChannelPost) -> Int64? {
        if let end = c.endsAt { return end }
        return ChannelCreator.retentionSecs(c.retention).map { p.ts + $0 }
    }

    static func canComment(_ c: ChannelRec, _ p: ChannelPost) -> Bool {
        !c.isRoom && (c.commentsOpen ?? true) && p.commentsClosed != true && p.poll == nil
    }

    // A comment (§5.5): at most 2000 characters, one level of replies.
    static func comment(_ channelId: String, post: String, text: String, replyTo: String? = nil, name: String? = nil) async -> Bool {
        guard let c = ChannelStore.shared.channel(channelId), let p = c.posts.first(where: { $0.id == post }), canComment(c, p) else { return false }
        let clean = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2000))
        guard !clean.isEmpty else { return false }
        var item: [String: Any] = ["t": "comment", "post": post, "text": clean]
        if let replyTo { item["reply_to"] = replyTo }
        if let name, !name.isEmpty { item["name"] = String(name.prefix(32)) }
        let t = ChannelEngine.now()
        guard let r = await publishOnPost(c, post: p, item: item, at: t) else { return false }
        ChannelSocialStore.shared.upsert(channelId, ChannelComment(id: r.id, postId: post, author: me(c), name: name, text: clean, replyTo: replyTo, ts: t))
        return r.sent
    }

    // My own comment changed, within the edit window (Android editComment, "comment_edit").
    static func editComment(_ channelId: String, _ cm: ChannelComment, text: String) async -> Bool {
        guard let c = ChannelStore.shared.channel(channelId), let p = c.posts.first(where: { $0.id == cm.postId }),
              cm.author == me(c), !cm.deleted else { return false }
        let clean = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2000))
        guard !clean.isEmpty, Int64(TrustedClock.now * 1000) - cm.ts * 1000 < Reactions.editWindowMs else { return false }
        let t = max(ChannelEngine.now(), (cm.editedAt ?? cm.ts) + 1)
        guard let r = await publishOnPost(c, post: p, item: ["t": "comment_edit", "target": cm.id, "text": clean], at: t), r.sent else { return false }
        var changed = cm; changed.text = clean; changed.editedAt = t
        ChannelSocialStore.shared.upsert(channelId, changed)
        return true
    }

    // Its author, the channel or an administrator deletes a comment.
    static func deleteComment(_ channelId: String, _ cm: ChannelComment) async {
        guard let c = ChannelStore.shared.channel(channelId), let p = c.posts.first(where: { $0.id == cm.postId }) else { return }
        var gone = cm; gone.deleted = true; gone.text = ""
        ChannelSocialStore.shared.upsert(channelId, gone)
        _ = await publishOnPost(c, post: p, item: ["t": "delete", "target": cm.id], at: ChannelEngine.now())
    }

    // A reaction, or taking it back (""); shown at once, put back if it could not go out.
    static func react(_ channelId: String, post: String, emoji: String) async {
        guard let c = ChannelStore.shared.channel(channelId), let p = c.posts.first(where: { $0.id == post }), p.poll == nil,
              c.reactionsOpen ?? true, emoji.isEmpty || reactions(c).contains(emoji) || (c.isRoom && Reactions.choices.contains(emoji)) else { return }
        let who = me(c)
        let previous = ChannelSocialStore.shared.reactions(channelId, post: post)[who]
        let t = max(ChannelEngine.now(), (previous?.at ?? 0) + 1)
        ChannelSocialStore.shared.setReaction(channelId, post: post, who: who, ChannelReaction(e: emoji, at: t))
        let r = await publishOnPost(c, post: p, item: ["t": "react", "post": post, "e": emoji], at: t)
        if r?.sent != true { ChannelSocialStore.shared.setReaction(channelId, post: post, who: who, previous) }
    }

    // A vote (empty choices and no "Other": taken back); an "Other" text sealed to the staff key.
    static func vote(_ channelId: String, post: String, choices: [Int], other: Bool, otherText: String) async {
        guard let c = ChannelStore.shared.channel(channelId), let p = c.posts.first(where: { $0.id == post }),
              let spec = PollSpec.parse(json: p.poll) else { return }
        let t = ChannelEngine.now()
        var item: [String: Any] = ["t": "vote", "post": post, "c": choices]
        let withOther = other && spec.other
        if withOther { item["o"] = true }
        let text = String(otherText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(PollSpec.maxOther))
        if withOther, !text.isEmpty, let staff = c.staffPk {
            let throwaway = couraChannelRandomKeypair()
            if let sealed = try? couraNip44Encrypt(plaintext: text, senderPrivkeyHex: throwaway.secret.map { String(format: "%02x", $0) }.joined(),
                                                  recipientPubkeyHex: staff) {
                item["x"] = ["k": throwaway.publicHex, "c": sealed]
            }
        }
        PollStore.shared.apply("ch:" + channelId, msg: post, poll: spec, voter: me(c), choices: choices, other: withOther,
                               otherText: text, at: t * 1000)
        _ = await publishOnPost(c, post: p, item: item, at: t)
    }

    // Comments, reactions and votes of the latest posts, in one request (syncCommentsBatch).
    static func sync(_ channelId: String) async {
        guard let c = ChannelStore.shared.channel(channelId), !c.keys.isEmpty else { return }
        let posts = Array(c.posts.filter { !$0.deleted }.suffix(30))
        guard !posts.isEmpty else { return }
        let keys = c.keys.sorted { $0.from < $1.from }
        var tagTo: [String: (key: Data, post: String, g: Int)] = [:]
        for k in keys {
            guard let ck = try? couraChannelContentKeys(contentKey: k.key) else { continue }
            for p in posts { if let tag = try? couraChannelCommentTag(tagKey: ck.tagKey, postIdHex: p.id) { tagTo[tag] = (ck.encKey, p.id, k.g) } }
        }
        let tags = Array(tagTo.keys)
        let since = (posts.map(\.ts).min() ?? 0) - 600
        var events: [[String: Any]] = []
        for chunk in stride(from: 0, to: tags.count, by: 20) {
            events += await pool(c).query(["kinds": [1059], "#h": Array(tags[chunk..<min(chunk + 20, tags.count)]), "since": since, "limit": 500], timeout: 8)
        }
        var inners: [(Event, String)] = []
        for e in events {
            guard let tag = (e["tags"] as? [[String]])?.first(where: { $0.first == "h" && $0.count > 1 })?[1], let t = tagTo[tag],
                  let ev = try? couraEventFromJson(json: jsonString(e)), let inner = try? couraChannelUnwrap(outer: ev, convKey: t.key),
                  Int64(inner.createdAt) <= ChannelEngine.now() + ChannelEngine.day,
                  let item = try? JSONSerialization.jsonObject(with: Data(inner.content.utf8)) as? [String: Any] else { continue }
            // Written by the channel, or by a member it admitted for this key (§7.4).
            if inner.pubkey != channelId {
                guard let att = (item["att"] as? String).flatMap({ Data(base64Encoded: $0) }), let day = (item["att_j"] as? NSNumber)?.int64Value,
                      couraChannelAttestVerify(channelPkHex: channelId, memberPkHex: inner.pubkey, generation: UInt32(t.g), joinedDay: UInt64(day), sig: att)
                else { continue }
            }
            inners.append((inner, t.post))
        }
        let store = ChannelSocialStore.shared
        let blocked = Set(c.blocked ?? [])
        let postTs = Dictionary(c.posts.map { ($0.id, $0.ts) }, uniquingKeysWith: { a, _ in a })
        for (inner, postId) in inners.sorted(by: { $0.0.createdAt < $1.0.createdAt }) {
            guard let item = try? JSONSerialization.jsonObject(with: Data(inner.content.utf8)) as? [String: Any] else { continue }
            let at = Int64(inner.createdAt)
            // Dated before the post it answers: not taken (Android).
            if let pts = postTs[postId], at < pts { continue }
            let kind = item["t"] as? String
            // A blocked pseudonym's comments, votes and reactions are not taken (Android).
            if ["comment", "vote", "react"].contains(kind ?? ""), blocked.contains(inner.pubkey) { continue }
            switch kind {
            case "comment":
                guard item["post"] as? String == postId, store.comment(channelId, inner.id) == nil else { continue }
                let text = String((item["text"] as? String ?? "").prefix(2000))
                guard !text.isEmpty else { continue }
                store.upsert(channelId, ChannelComment(id: inner.id, postId: postId, author: inner.pubkey,
                                                       name: (item["name"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(32)) },
                                                       text: text, replyTo: item["reply_to"] as? String, ts: at))
            case "react":
                guard item["post"] as? String == postId else { continue }
                let e = item["e"] as? String ?? ""
                guard e.isEmpty || Reactions.choices.contains(e) else { continue }
                store.react(channelId, post: postId, who: inner.pubkey, e: e, at: at)
            case "vote":
                guard item["post"] as? String == postId, let p = ChannelStore.shared.channel(channelId)?.posts.first(where: { $0.id == postId }),
                      let spec = PollSpec.parse(json: p.poll) else { continue }
                // A member admitted after the poll does not count in an open channel (§7.4).
                if inner.pubkey != channelId, ChannelStore.shared.channel(channelId)?.pollsForEarlierMembers == true,
                   let j = (item["att_j"] as? NSNumber)?.int64Value, j > p.ts { continue }
                let choices = (item["c"] as? [NSNumber])?.map(\.intValue) ?? []
                var otherText: String?
                if item["o"] as? Bool == true, let x = item["x"] as? [String: Any], let staffSk = ChannelCreator.own(channelId)?.staffSk {
                    otherText = try? couraNip44Decrypt(ciphertextB64: x["c"] as? String ?? "", recipientPrivkeyHex: staffSk.map { String(format: "%02x", $0) }.joined(),
                                                       senderPubkeyHex: x["k"] as? String ?? "")
                }
                PollStore.shared.apply("ch:" + channelId, msg: postId, poll: spec, voter: inner.pubkey, choices: choices,
                                       other: item["o"] as? Bool == true, otherText: otherText, at: at * 1000)
            case "comment_edit":
                guard var target = store.comment(channelId, item["target"] as? String ?? ""), !target.deleted, target.author == inner.pubkey,
                      target.postId == postId, (target.editedAt ?? 0) < at, let text = item["text"] as? String, !text.isEmpty,
                      // Within 24 h of writing it, and not dated in the future (Android).
                      (at - target.ts) * 1000 <= Reactions.editWindowMs + Reactions.editClockMarginMs,
                      at * 1000 <= Int64(Date().timeIntervalSince1970 * 1000) + Reactions.editClockMarginMs else { continue }
                target.text = String(text.prefix(2000)); target.editedAt = at
                store.upsert(channelId, target)
            case "delete":
                guard var target = store.comment(channelId, item["target"] as? String ?? ""),
                      inner.pubkey == target.author || inner.pubkey == channelId
                      // An administrator at that time deletes any comment too (Android adminAt).
                      || ChannelStore.shared.channel(channelId)?.adminAt(inner.pubkey, Int64(inner.createdAt)) == true else { continue }
                target.deleted = true; target.text = ""
                store.upsert(channelId, target)
            default: break
            }
        }
    }
}

// Reactions inside a post (Android ReactionsRow): one chip per emoji used with its total (mine
// highlighted; tapping it takes it back, another switches to it), then a button to add one from the
// channel's set.
struct PostReactionsRow: View {
    let channel: ChannelRec
    let post: ChannelPost
    let canReact: Bool
    @ObservedObject var social = ChannelSocialStore.shared
    @State private var picking = false

    var body: some View {
        let all = social.reactions(channel.id, post: post.id).filter { !$0.value.e.isEmpty }
        let mine = all[ChannelSocial.me(channel)]?.e
        var counts: [String: Int] = [:]
        for r in all.values { counts[r.e, default: 0] += 1 }
        let offered = ChannelSocial.reactions(channel)
        var order: [String] = []
        for e in offered + Reactions.choices where counts[e] != nil && !order.contains(e) { order.append(e) }
        for e in counts.keys.sorted() where !order.contains(e) { order.append(e) }
        return FlowLayout(spacing: 6) {
            ForEach(order, id: \.self) { e in
                let isMine = e == mine
                let n = counts[e] ?? 0
                HStack(spacing: 4) {
                    Text(e).font(.system(size: 14))
                    Text(n >= 10000 ? "\(n / 1000)k" : "\(n)").font(roboto(12, .medium)).foregroundStyle(Palette.textWhite.opacity(0.85))
                }
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 14).fill(isMine ? Palette.accentBlue.opacity(0.22) : Palette.textWhite.opacity(0.08)))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Palette.accentBlue.opacity(isMine ? 0.6 : 0), lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 14))
                .onTapGesture {
                    guard canReact, isMine || offered.contains(e) else { return }
                    Task { await ChannelSocial.react(channel.id, post: post.id, emoji: isMine ? "" : e) }
                }
            }
            if canReact {
                Button { picking = true } label: {
                    Image("mo_add_reaction").renderingMode(.template).resizable().frame(width: 18, height: 18)
                        .foregroundStyle(Palette.textWhite.opacity(0.7))
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 14).fill(Palette.textWhite.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("addReaction")
                // Rounded like the conversations' reaction bar; one line, at most 8.
                .popover(isPresented: $picking) {
                    HStack(spacing: 0) {
                        ForEach(offered, id: \.self) { e in
                            Text(e).font(.system(size: 24)).padding(.horizontal, 5).padding(.vertical, 8)
                                .background(Circle().fill(e == mine ? Palette.accentBlue.opacity(0.22) : .clear))
                                .onTapGesture {
                                    picking = false
                                    Task { await ChannelSocial.react(channel.id, post: post.id, emoji: e == mine ? "" : e) }
                                }
                        }
                    }
                    .padding(.horizontal, 4)
                    .background(RoundedRectangle(cornerRadius: 28).fill(Palette.dialogBg))
                    .presentationCompactAdaptation(.popover)
                    .presentationBackground(Palette.dialogBg)
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }
}

// A post's comments (Android CommentsOverlay): the post as it looks in the channel, then its
// comments in time order (a reply shows "↪" and the start of the comment it answers), and the box to
// write while comments are open.
struct ChannelCommentsView: View {
    let channelId: String
    let postId: String
    @ObservedObject var social = ChannelSocialStore.shared
    @ObservedObject var store = ChannelStore.shared
    @EnvironmentObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var replyTo: ChannelComment?
    @State private var menuFor: ChannelComment?
    @State private var editing: ChannelComment?
    // The optional name (§5.5), kept out of the way: one small line, a thin field once tapped.
    @State private var commentName = ""
    @State private var editingName = false

    var body: some View {
        let c = store.channel(channelId)
        let p = c?.posts.first { $0.id == postId }
        let all = social.comments(channelId, post: postId)
            .filter { !$0.deleted && !(c?.blocked ?? []).contains($0.author) }
            .sorted { $0.ts < $1.ts }
        let open = c.flatMap { ch in p.map { ChannelSocial.canComment(ch, $0) && ch.closedByMe != true && ch.joinState != "refused" } } ?? false
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                // "Comments (3)" (Android channel_comments_count), blocked people's left out.
                Text(String(format: String(localized: "Comments (%lld)", bundle: AppLanguage.bundle), all.count))
                    .font(roboto(17, .bold)).foregroundStyle(Palette.textWhite)
                Spacer()
            }
            .padding(8)
            .background(Palette.bgDark2.ignoresSafeArea(edges: .top))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    // The post being commented, as it looks in the channel; it scrolls with its comments.
                    if let p, let c, !p.shownText.isEmpty { postBubble(p, c).padding(.horizontal, 4).padding(.bottom, 6) }
                    ForEach(all) { cm in row(cm, c, all, open: open) }
                }
                .padding(12)
            }
            .background(ChatBackground().ignoresSafeArea())
            if let c, open {
                if let r = replyTo {
                    HStack(spacing: 0) {
                        Text("↪ " + String(r.text.prefix(60))).font(roboto(12)).foregroundStyle(Palette.textMuted).lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button { replyTo = nil } label: {
                            Image(systemName: "xmark").font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.textMuted).frame(width: 16, height: 16)
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Palette.bgDark2)
                }
                if !ChannelCreator.isMine(channelId) {
                    if editingName {
                        HStack(spacing: 0) {
                            TextField("", text: $commentName, prompt: Text("Your name in this channel (optional)").foregroundColor(Palette.textMuted))
                                .font(roboto(13)).foregroundStyle(Palette.textWhite).tint(Palette.accentBlue)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Palette.border, lineWidth: 1))
                                .onChange(of: commentName) { _, v in if v.count > 32 { commentName = String(v.prefix(32)) } }
                            Button { editingName = false } label: {
                                Image("mi_check").renderingMode(.template).resizable().frame(width: 20, height: 20).foregroundStyle(Palette.accentBlue)
                            }
                            .padding(.leading, 8)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 4)
                    } else {
                        let shown = commentName.trimmingCharacters(in: .whitespaces).isEmpty ? channelPseudonym(c.memberPk, channelId: channelId) : commentName.trimmingCharacters(in: .whitespaces)
                        Button { editingName = true } label: {
                            HStack(spacing: 4) {
                                Text(String(format: String(localized: "Commenting as %@", bundle: AppLanguage.bundle), shown)).font(roboto(12)).foregroundStyle(Palette.textMuted)
                                Image("coura_edit").renderingMode(.template).resizable().frame(width: 13, height: 13).foregroundStyle(Palette.textMuted)
                            }
                            .padding(.horizontal, 16).padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if let e = editing {
                    HStack(spacing: 0) {
                        Image("coura_edit").renderingMode(.template).resizable().frame(width: 16, height: 16).foregroundStyle(Palette.accentBlue)
                        Text(String(e.text.prefix(60))).font(roboto(12)).foregroundStyle(Palette.textMuted).lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 8)
                        Button { editing = nil; draft = "" } label: {
                            Image(systemName: "xmark").font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.textMuted).frame(width: 16, height: 16)
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Palette.bgDark2)
                }
                CommentInputBar(text: $draft, hint: "Write a comment…", maxLength: 2000) { text in
                    if let e = editing {
                        editing = nil
                        if text != e.text { Task { if !(await ChannelSocial.editComment(channelId, e, text: text)) { Toast.shared.show("Upload failed") } } }
                        return
                    }
                    let reply = replyTo?.id, name = commentName.trimmingCharacters(in: .whitespaces)
                    replyTo = nil
                    Task { if !(await ChannelSocial.comment(channelId, post: postId, text: text, replyTo: reply, name: name.isEmpty ? nil : name)) { Toast.shared.show("⚠ Unstable connection — try again") } }
                }
            } else {
                Text("Comments are closed").font(roboto(13)).foregroundStyle(Palette.textMuted)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                    .background(Palette.bgDark2.ignoresSafeArea(edges: .bottom))
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .task { await ChannelSocial.sync(channelId) }
        .overlay {
            if let cm = menuFor, let c = store.channel(channelId) {
                DropdownMenuView(items: commentMenu(cm, c, open: open), danger: ["delete", "block"], onClose: { menuFor = nil }) { id in
                    menuFor = nil
                    switch id {
                    case "edit": replyTo = nil; editing = cm; draft = cm.text
                    case "delete": Task { await ChannelSocial.deleteComment(channelId, cm) }
                    case "block": Task { await ChannelCreator.block(channelId, member: cm.author); await ChannelSocial.sync(channelId) }
                    default: break
                    }
                }
            }
        }
    }

    // The post as in the channel (Android PostBubble without its bottom rows): text, "edited", time.
    private func postBubble(_ p: ChannelPost, _ c: ChannelRec) -> some View {
        let size = MessageFontSize.size(settings.messageFontSize)
        let dim = Palette.textWhite.opacity(0.55)
        return HStack(spacing: 0) {
            PostColumn(wide: false) {
                FoldedText(text: linkified(p.shown(c.preferredLang).text, sent: false), key: p.shown(c.preferredLang).text, font: roboto(size),
                           color: Palette.textWhite, lineSpacing: size * (1.6 - 1.17))
                    .padding(.vertical, size * (1.6 - 1.17) / 2)
                    .padding(.horizontal, 12).padding(.top, 8)
                HStack(spacing: 0) {
                    if p.editedAt != nil { Text("edited").font(roboto(11)).foregroundStyle(dim).padding(.trailing, 4) }
                    Text(messageTime(p.ts * 1000)).font(roboto(11)).foregroundStyle(dim)
                }
                .padding(.horizontal, 7).padding(.bottom, 3)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .background(UnevenRoundedRectangle(topLeadingRadius: 8, bottomLeadingRadius: 2, bottomTrailingRadius: 8, topTrailingRadius: 8).fill(Palette.bubbleReceived))
            Spacer(minLength: 0)
        }
    }

    // Android's comment menu: Edit my own within the edit window while comments are open; Delete mine,
    // or any for the creator and administrators; Block a reader (never the channel or an administrator).
    private func commentMenu(_ cm: ChannelComment, _ c: ChannelRec, open: Bool) -> [(String, String)] {
        let isCreator = ChannelCreator.isMine(channelId), isAdmin = ChannelCreator.isStaff(c)
        let mineComment = cm.author == ChannelSocial.me(c)
        var items: [(String, String)] = []
        if mineComment && open && Int64(TrustedClock.now * 1000) - cm.ts * 1000 < Reactions.editWindowMs { items.append(("edit", "Edit")) }
        if mineComment || isCreator || isAdmin { items.append(("delete", "Delete")) }
        if isCreator && cm.author != channelId && !(c.admins ?? []).contains(where: { $0.pk == cm.author && $0.until == nil }) { items.append(("block", "Block")) }
        return items
    }

    private func authorName(_ cm: ChannelComment, _ c: ChannelRec?) -> String {
        if cm.author == channelId { return c?.name ?? "" }
        // The creator's own name for this member wins (only on the creator's device).
        if let n = ChannelNicknames.all(channelId)[cm.author], !n.isEmpty { return n }
        if let n = cm.name, !n.isEmpty { return n }
        return channelPseudonym(cm.author, channelId: channelId)
    }

    private func row(_ cm: ChannelComment, _ c: ChannelRec?, _ all: [ChannelComment], open: Bool) -> some View {
        let fromChannel = cm.author == channelId
        let name = authorName(cm, c)
        return HStack(alignment: .top, spacing: 10) {
            if fromChannel { ChannelAvatarView(channel: c, name: c?.name ?? "", size: 34) } else { MemberAvatar(pk: cm.author, name: name, size: 34) }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Text(name).font(roboto(14, .semibold)).foregroundStyle(fromChannel ? Palette.accentBlue : Palette.textWhite)
                    if (c?.admins ?? []).contains(where: { $0.pk == cm.author && $0.until == nil }) {
                        Text("Admin").font(roboto(11)).foregroundStyle(Palette.accentBlue)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Palette.accentBlue.opacity(0.12)))
                    }
                }
                // The comment it answers (Android "↪ …").
                if let rid = cm.replyTo, let parent = all.first(where: { $0.id == rid }) {
                    Text("↪ " + String(parent.text.prefix(60))).font(roboto(12)).foregroundStyle(Palette.textMuted).lineLimit(1)
                }
                Text(linkified(cm.text, sent: false)).font(roboto(14)).foregroundStyle(Palette.textWhite).tint(linkGreen).lineSpacing(3.6)
                if cm.editedAt != nil { Text("edited").font(roboto(11)).foregroundStyle(Palette.textMuted) }
                if open {
                    Text("Reply").font(roboto(12)).foregroundStyle(Palette.textMuted)
                        .padding(.top, 2)
                        .onTapGesture { replyTo = cm }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
        .onLongPressGesture(minimumDuration: 0.4) {
            guard let c, !commentMenu(cm, c, open: open).isEmpty else { return }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            menuFor = cm
        }
    }
}

// A member's pseudonym (Android MemberAvatar): its colored initial, never the megaphone.
struct MemberAvatar: View {
    let pk: String
    let name: String
    var size: CGFloat = 40
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let dark = scheme == .dark
        ZStack {
            Circle().fill(AvatarColors.background(pk, dark: dark))
            Text(String(name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased())
                .font(roboto(size * 0.4, .bold)).foregroundStyle(AvatarColors.text(pk, dark: dark))
        }
        .frame(width: size, height: size)
    }
}

// The comments' input (Android ChatInputBar): the conversation's field and a 48 pt send button,
// light grey while empty in dark mode.
struct CommentInputBar: View {
    @Binding var text: String
    let hint: LocalizedStringKey
    let maxLength: Int
    let onSend: (String) -> Void
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let dark = scheme == .dark
        let has = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        HStack(alignment: .bottom, spacing: 6) {
            TextField("", text: Binding(get: { text }, set: { text = String($0.prefix(maxLength)) }),
                      prompt: Text(hint).foregroundColor(Palette.textMuted.opacity(0.5)).font(roboto(15)), axis: .vertical)
                .font(roboto(16)).foregroundStyle(Palette.textWhite).tint(Palette.textWhite).lineLimit(1...5)
                .frame(minHeight: 36)
                .padding(.horizontal, 14).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 20).fill(dark ? Palette.surfaceBg2 : Palette.bgDark))
            Button {
                let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !t.isEmpty else { return }
                text = ""
                onSend(t)
            } label: {
                SendGlyph().fill(has || !dark ? Color.white : Color(hex: 0x0d1117)).frame(width: 20, height: 20)
                    .frame(width: 48, height: 48)
                    .background(Circle().fill(dark ? (has ? Palette.appAccent : Color(hex: 0xE8EAF0)) : Palette.appAccent))
            }
            .disabled(!has)
            .accessibilityIdentifier("sendComment")
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
    }
}
