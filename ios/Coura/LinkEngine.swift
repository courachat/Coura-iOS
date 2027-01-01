import Foundation
import CryptoKit
import SwiftUI

// Link conversations (Android InviteManager + LinkHandshakeManager + LinkMessenger): a one-time
// link or QR code connects two people without IDs. Each conversation has its own Signal identity
// ("link/<conv>" namespace, "me" / "peer"); its messages are Signal-encrypted, then sealed with the
// conversation secret and published under the week's tag by a throwaway key. The conversation shows
// as "LNK-…" in the chat list, under the name the other side declared.
struct LinkConv: Codable, Equatable {
    var id: String
    var state: String                 // "awaiting" | "active"
    var inviteTag: String
    var myIdentityKey: Data?
    var replySecret: Data?
    var replyTag: String?
    var outboxTag: String?
    var outboxContent: String?
    var channelSecret: Data?
    var peerIdentityKey: Data?
    var declaredName: String
    var createdAt: Int64
    var establishedAt: Int64?
    var handshakeConfirmed: Bool
    var handshakeAckSent: Bool
    var lastInboundAt: Int64 = 0
}

struct PendingInvite: Codable, Equatable {
    var channelTag: String
    var ephPriv: Data
    var ephPubHex: String
    var link: String
    var createdAt: Int64
    var expiresAt: Int64
    var kind: String                  // "screen" | "shared"
    var status = "waiting"            // "waiting" | "received"
    var sealedPacket: String?
}

// What a link conversation brought in, handed to the session like the Inbox's own results.
struct LinkIncoming {
    var messages: [Inbox.Message] = []
    var controls: [Inbox.Control] = []
    var delivered: [String] = []
    var cleared: [String] = []
    var callSignals: [(from: String, payload: [String: Any])] = []
    // A link preview sent after its text (Android LinkMessenger "link_preview_update").
    var previewUpdates: [(from: String, target: String, preview: LinkPreview)] = []
    // Read receipts from the contact, and my received messages whose sender allows them.
    var seen: [String] = []
    var allowReceipts: [String] = []
}

@MainActor
final class LinkEngine: ObservableObject {
    // This account's own (AccountSpace).
    static var shared: LinkEngine { AccountSpace.current.object(LinkEngine.self) { LinkEngine() } }
    let space = AccountSpace.current
    static let prefix = "LNK-"
    static let sharedValidityMs: Int64 = 24 * 3600 * 1000
    static let screenValidityMs: Int64 = 5 * 60 * 1000
    static let screenRotateMs: Int64 = 60 * 1000
    static let packetTtl: Int64 = 2 * 24 * 3600
    static let replyTtl: Int64 = 7 * 24 * 3600
    static let messageTtl: Int64 = 30 * 24 * 3600
    static let lookback: UInt64 = 30 * 24 * 3600

    @Published private(set) var convs: [LinkConv] = []
    @Published private(set) var invites: [PendingInvite] = []
    // Privacy → Ask for my approval: requests waiting (link tag, the name they gave).
    @Published private(set) var requests: [(tag: String, name: String)] = []
    var store: FileKeyValueStore?
    private var handled = Set<String>()

    nonisolated static func isLink(_ id: String) -> Bool { id.hasPrefix("LNK-") }

    private var fileURL: URL {
        space.dir.appendingPathComponent("links.json")
    }

    init() {
        if let d = Sealed.read(fileURL), let o = try? JSONDecoder().decode(Saved.self, from: d) {
            convs = o.convs; invites = o.invites
        }
    }
    private struct Saved: Codable { var convs: [LinkConv]; var invites: [PendingInvite] }
    private func save() {
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(Saved(convs: convs, invites: invites)) {
            try? Sealed.write(d, to: fileURL)
        }
    }
    func reset() { convs = []; invites = []; save() }
    // A link contact deleted (Android deleteLinkContact): its secure session goes with it.
    func remove(_ id: String) { convs.removeAll { $0.id == id }; save() }

    func conv(_ id: String) -> LinkConv? { convs.first { $0.id == id } }
    // A link contact shows among the contacts once the other side confirmed the connection
    // (Android ContactsScreen, handshakeConfirmed); before that it is only a conversation.
    func isConfirmedContact(_ id: String) -> Bool { conv(id).map { $0.state == "active" && $0.handshakeConfirmed } ?? false }
    // Names a link contact announced: (conversation, previous name, new name).
    private var nameChanges: [(String, String, String)] = []
    func takeNameChanges() -> [(String, String, String)] { defer { nameChanges = [] }; return nameChanges }
    private func update(_ c: LinkConv) { if let i = convs.firstIndex(where: { $0.id == c.id }) { convs[i] = c; save() } }

    static func ns(_ conv: String) -> String { "link/" + conv }

    private static var myName: String {
        AccountSpace.current.defaults.string(forKey: "coura.linkDisplayName") ?? ""
    }

    private static func newConvId() -> String {
        var b = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, 8, &b)
        return prefix + b.map { String(format: "%02x", $0) }.joined()
    }

    private static func nowMs() -> Int64 { Int64(TrustedClock.now * 1000) }

    // HKDF-SHA256 of the reply secret and the inviter's channel seed (LinkSession.channelSecret).
    static func channelSecret(_ replySecret: Data, _ seed: Data) -> Data {
        let prk = HMAC<SHA256>.authenticationCode(for: replySecret + seed, using: SymmetricKey(data: Data("COURA-link-channel-v4".utf8)))
        let out = HMAC<SHA256>.authenticationCode(for: Data("COURA-LINK-CHANNEL-SECRET".utf8) + Data([1]), using: SymmetricKey(data: Data(prk)))
        return Data(out)
    }

    private static func shortId(_ key: Data?) -> String {
        guard let key else { return "" }
        return SHA256.hash(data: key).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    // An event under an opaque tag, signed by a throwaway key (publishAnonymousToTag).
    static func publish(tag: String, content: String, ttl: Int64) async -> Bool {
        guard let throwaway = try? couraGenerateRandomIdentity() else { return false }
        let now = UInt64(TrustedClock.now)
        guard let e = try? couraSignEvent(pubkeyHex: throwaway.pubkeyHex, createdAt: now, kind: UInt32(Publisher.kindMessage),
                                          tags: [["h", tag], ["expiration", String(now + UInt64(ttl))]], content: content,
                                          privkey: throwaway.privkey) else { return false }
        return await RelayPool().publish(Publisher.eventJson(e)) > 0
    }

    // MARK: inviter

    // The profile QR: the last one if under a minute old, else a new one valid 5 minutes.
    func screenInvite() -> PendingInvite? {
        let now = Self.nowMs()
        if let i = invites.last(where: { $0.kind == "screen" && $0.status == "waiting" && now - $0.createdAt < Self.screenRotateMs }) { return i }
        return create(kind: "screen")
    }

    // A link to send: always a new one, valid 24 h.
    func sharedInvite() -> PendingInvite? { create(kind: "shared") }

    private func create(kind: String) -> PendingInvite? {
        let i = couraInviteGenerate()
        let now = Self.nowMs()
        let invite = PendingInvite(channelTag: i.channelTag, ephPriv: i.ephPriv, ephPubHex: i.ephPubHex,
                                   link: "https://\(CouraLink.host)/invite/" + i.token, createdAt: now,
                                   expiresAt: now + (kind == "screen" ? Self.screenValidityMs : Self.sharedValidityMs), kind: kind)
        invites.append(invite)
        // At most 8 screen and 10 shared links waiting.
        let max = kind == "screen" ? 8 : 10
        let waiting = invites.filter { $0.kind == kind && $0.status == "waiting" }
        if waiting.count > max { let drop = Set(waiting.prefix(waiting.count - max).map(\.channelTag)); invites.removeAll { drop.contains($0.channelTag) } }
        save()
        return invite
    }

    private func acceptPacket(_ inv: PendingInvite) async {
        guard let store, let sealed = inv.sealedPacket else { return }
        defer { invites.removeAll { $0.channelTag == inv.channelTag }; save() }
        if convs.contains(where: { $0.inviteTag == inv.channelTag }) { return }
        do {
            let opened = try couraInviteOpen(ephPriv: inv.ephPriv, sealed: sealed)
            guard let j = try JSONSerialization.jsonObject(with: opened.payload) as? [String: Any], (j["v"] as? Int) == 4,
                  let ik = (j["ik"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  let spk = (j["spk"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  let spkSig = (j["spkSig"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  let kpk = (j["kpk"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  let kpkSig = (j["kpkSig"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return }
            let bundle = LsBundle(identityKey: ik, signedPrekeyId: UInt32((j["spkId"] as? NSNumber)?.intValue ?? 0),
                                  signedPrekeyPub: spk, signedPrekeySig: spkSig,
                                  kyberPrekeyId: UInt32((j["kpkId"] as? NSNumber)?.intValue ?? 0), kyberPrekeyPub: kpk, kyberPrekeySig: kpkSig)
            try couraLsVerifyBundle(bundle: bundle)
            let convId = Self.newConvId()
            let ns = Self.ns(convId)
            try couraLsInitKeys(store: store, ns: ns, nowMs: UInt64(Self.nowMs()))
            var seed = Data(count: 32)
            _ = seed.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
            let hello = jsonString(["type": "link_hello", "name": Self.myName, "cs": seed.base64EncodedString()])
            let enc = try SignalLock.run({ try couraLsEncrypt(store: store, ns: ns, local: "me", peer: "peer", bundle: bundle,
                                         plaintext: Data(hello.utf8), nowMs: UInt64(Self.nowMs())) })
            let reply = try couraInviteReplySeal(replySecret: opened.replySecret,
                                                 payload: Data(jsonString(["v": 4, "msg": enc.body.base64EncodedString()]).utf8))
            let now = Self.nowMs()
            let c = LinkConv(id: convId, state: "active", inviteTag: inv.channelTag, myIdentityKey: try couraLsIdentityPublic(store: store, ns: ns),
                             replySecret: nil, replyTag: nil, outboxTag: opened.replyTag, outboxContent: reply,
                             channelSecret: Self.channelSecret(opened.replySecret, seed), peerIdentityKey: ik,
                             declaredName: Self.sanitize(j["name"] as? String ?? ""), createdAt: now, establishedAt: now,
                             handshakeConfirmed: false, handshakeAckSent: false)
            convs.append(c)
            save()
            established.append(c)
            await flushOutbox(c)
        } catch { }
    }

    // Accepted: the conversation opens on both sides; declined: the link is destroyed and the other
    // side learns nothing (Android approve / decline).
    func approve(_ tag: String) {
        requests.removeAll { $0.tag == tag }
        guard let inv = invites.first(where: { $0.channelTag == tag }) else { return }
        Task { await acceptPacket(inv) }
    }

    func decline(_ tag: String) {
        requests.removeAll { $0.tag == tag }
        invites.removeAll { $0.channelTag == tag }
        save()
    }

    // MARK: scanner

    // sent: published now, or kept to go once the network is back (published false).
    enum ScanResult { case sent(String, published: Bool), alreadyUsed(String), own, invalid, failed }

    func scan(_ link: String) async -> ScanResult {
        guard let store else { return .failed }
        let normalized = CouraLink.strip(link, type: "invite") ?? link
        guard let parsed = try? couraInviteParse(linkOrToken: normalized) else { return .invalid }
        if invites.contains(where: { $0.channelTag == parsed.channelTag }) { return .own }
        if let c = convs.first(where: { $0.inviteTag == parsed.channelTag }) { return .alreadyUsed(c.id) }
        do {
            let convId = Self.newConvId()
            let ns = Self.ns(convId)
            try couraLsInitKeys(store: store, ns: ns, nowMs: UInt64(Self.nowMs()))
            let b = try couraLsBundle(store: store, ns: ns)
            let packet: [String: Any] = ["v": 4, "name": Self.myName, "ik": b.identityKey.base64EncodedString(),
                                         "spkId": Int(b.signedPrekeyId), "spk": b.signedPrekeyPub.base64EncodedString(),
                                         "spkSig": b.signedPrekeySig.base64EncodedString(), "kpkId": Int(b.kyberPrekeyId),
                                         "kpk": b.kyberPrekeyPub.base64EncodedString(), "kpkSig": b.kyberPrekeySig.base64EncodedString()]
            let sealed = try couraInviteSeal(ephPubHex: parsed.ephPubHex, payload: Data(jsonString(packet).utf8))
            let c = LinkConv(id: convId, state: "awaiting", inviteTag: parsed.channelTag, myIdentityKey: b.identityKey,
                             replySecret: sealed.replySecret, replyTag: sealed.replyTag, outboxTag: parsed.channelTag,
                             outboxContent: sealed.sealed, channelSecret: nil, peerIdentityKey: nil, declaredName: "",
                             createdAt: Self.nowMs(), establishedAt: nil, handshakeConfirmed: false, handshakeAckSent: false)
            convs.append(c)
            save()
            await flushOutbox(c)
            return .sent(convId, published: conv(convId)?.outboxContent == nil)
        } catch { return .failed }
    }

    private func handleReply(_ c: LinkConv, content: String) {
        guard let store, let secret = c.replySecret,
              let opened = try? couraInviteReplyOpen(replySecret: secret, sealed: content),
              let j = try? JSONSerialization.jsonObject(with: opened) as? [String: Any], (j["v"] as? Int) == 4,
              let msg = (j["msg"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let hello = try? SignalLock.run({ try couraLsDecrypt(store: store, ns: Self.ns(c.id), local: "me", peer: "peer", prekey: true, body: msg) }),
              let h = try? JSONSerialization.jsonObject(with: hello) as? [String: Any], h["type"] as? String == "link_hello",
              let seed = (h["cs"] as? String).flatMap({ Data(base64Encoded: $0) }), seed.count == 32 else { return }
        var done = c
        done.state = "active"
        done.channelSecret = Self.channelSecret(secret, seed)
        done.peerIdentityKey = (try? couraLsPeerIdentity(store: store, ns: Self.ns(c.id), peer: "peer")) ?? nil
        done.declaredName = Self.sanitize(h["name"] as? String ?? "")
        done.replySecret = nil; done.replyTag = nil
        done.establishedAt = Self.nowMs()
        done.handshakeConfirmed = true
        update(done)
        established.append(done)
    }

    private func flushOutbox(_ c: LinkConv) async {
        guard let tag = c.outboxTag, let content = c.outboxContent else { return }
        let ok = await Self.publish(tag: tag, content: content, ttl: c.state == "awaiting" ? Self.packetTtl : Self.replyTtl)
        if ok, var now = conv(c.id), now.outboxContent == content { now.outboxTag = nil; now.outboxContent = nil; update(now) }
    }

    // A typed or received name, as Android MyDisplayName.sanitize: every space or line break becomes
    // one space, control characters and the invisible ones that can disguise a name (direction
    // overrides, zero-width spaces; ZWJ kept, some emojis need it) go, spaces collapse, and the
    // length is capped at 32 (UTF-16, as Android counts) without splitting a character.
    static let nameMaxLength = 32
    private static let invisibleScalars: Set<UInt32> = [0x200B, 0x200E, 0x200F, 0x061C, 0xFEFF,
                                                        0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
                                                        0x2066, 0x2067, 0x2068, 0x2069]
    static func sanitize(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        for s in name.unicodeScalars {
            if s.properties.isWhitespace { scalars.append(" ") }
            else if s.properties.generalCategory == .control || invisibleScalars.contains(s.value) { continue }
            else { scalars.append(s) }
        }
        var collapsed = String(scalars)
        while collapsed.contains("  ") { collapsed = collapsed.replacingOccurrences(of: "  ", with: " ") }
        collapsed = collapsed.trimmingCharacters(in: .whitespaces)
        guard collapsed.utf16.count > nameMaxLength else { return collapsed }
        var out = ""
        for ch in collapsed {
            if out.utf16.count + String(ch).utf16.count > nameMaxLength { break }
            out.append(ch)
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    // Conversations that just got established (both sides), for the chat list.
    var established: [LinkConv] = []
    func takeEstablished() -> [LinkConv] { defer { established = [] }; return established }

    // MARK: messages

    // One message on the conversation's channel (LinkMessenger.send / sendFile).
    func send(_ convId: String, inner body: [String: Any]) async -> Bool {
        guard let store, let c = conv(convId), c.state == "active", let secret = c.channelSecret else { return false }
        var inner = body
        // Read receipts allowed as set in Privacy, as for an ID contact (Android LinkMessenger.send).
        inner["allowReceipts"] = AccountSpace.current.defaults.bool(forKey: "coura.pref.readReceipts")
        guard let enc = try? SignalLock.run({ try couraLsEncrypt(store: store, ns: Self.ns(convId), local: "me", peer: "peer", bundle: nil,
                                            plaintext: Data(jsonString(inner).utf8), nowMs: UInt64(Self.nowMs())) }) else { return false }
        var outer: [String: Any] = ["to": Self.shortId(c.peerIdentityKey), "m": enc.body.base64EncodedString()]
        if enc.prekey { outer["p"] = 1 }
        guard let sealed = try? couraInviteReplySeal(replySecret: secret, payload: Data(jsonString(outer).utf8)),
              let tag = try? couraInviteConvTag(channelSecret: secret, nowSecs: UInt64(TrustedClock.now)) else { return false }
        return await Self.publish(tag: tag, content: sealed, ttl: Self.messageTtl)
    }

    func sendText(_ convId: String, text: String, id: String, ts: Int64, replyTo: String? = nil, ttl: Int64? = nil,
                  poll: [String: Any]? = nil, preview: LinkPreview? = nil) async -> Bool {
        var inner: [String: Any] = ["id": id, "ts": ts, "text": text]
        if let preview { for (k, v) in preview.fields { inner[k] = v } }
        if let poll { inner["poll"] = poll }
        if let replyTo { inner["replyTo"] = replyTo }
        if let ttl { inner["ttl"] = ttl }
        return await send(convId, inner: inner)
    }

    // MARK: polling

    // Reads the relays for waiting links, replies and the conversations' tags (Android keeps live
    // subscriptions; here every round of the session).
    func poll() async -> LinkIncoming {
        var out = LinkIncoming()
        guard store != nil else { return out }
        let now = Self.nowMs()
        // Links expired more than a day ago go; requests unanswered for a week go.
        invites.removeAll { $0.status == "waiting" && $0.expiresAt < now - Self.sharedValidityMs }
        convs.removeAll { $0.state == "awaiting" && now - $0.createdAt > 7 * 86_400_000 }
        // A connection never confirmed within a day, the life of a shared link, never will be
        // (Android deleteUnconfirmedLinkConversationsOlderThan).
        convs.removeAll { !$0.handshakeConfirmed && now - $0.createdAt > 86_400_000 }
        for c in convs where c.outboxContent != nil { await flushOutbox(c) }

        let waiting = invites.filter { $0.status == "waiting" }
        let awaiting = convs.filter { $0.state == "awaiting" && $0.replyTag != nil }
        let active = convs.filter { $0.state == "active" && $0.channelSecret != nil }
        var tagToConv: [String: String] = [:]
        for c in active {
            for t in (try? couraInviteConvTags(channelSecret: c.channelSecret!, nowSecs: UInt64(now / 1000), lookbackSecs: Self.lookback)) ?? [] {
                tagToConv[t] = c.id
            }
        }
        let tags = waiting.map(\.channelTag) + awaiting.compactMap(\.replyTag) + Array(tagToConv.keys)
        guard !tags.isEmpty else { return out }
        var starts: [Int64] = waiting.map { $0.createdAt } + awaiting.map { $0.createdAt }
        for c in active {
            let start: Int64 = c.lastInboundAt > 0 ? c.lastInboundAt * 1000 - 2 * 86_400_000 : (c.establishedAt ?? c.createdAt) - 3_600_000
            starts.append(start)
        }
        let earliest: Int64 = starts.min() ?? now
        let floor: Int64 = now / 1000 - Int64(Self.lookback)
        let since = Int(max(earliest / 1000, floor))
        let filter: [String: Any] = ["kinds": [Publisher.kindMessage], "#h": tags, "since": since, "limit": 500]
        let events = await RelayPool().query(filter, timeout: 6)
        for e in events.sorted(by: { ($0["created_at"] as? Int ?? 0) < ($1["created_at"] as? Int ?? 0) }) {
            guard let content = e["content"] as? String, let tagList = e["tags"] as? [[String]] else { continue }
            let hTag: [String]? = tagList.first { (t: [String]) -> Bool in t.count > 1 && t[0] == "h" }
            guard let tag = hTag?[1] else { continue }
            let key = String(content.suffix(48))
            if handled.contains(key) { continue }
            handled.insert(key)
            let createdMs = Int64(e["created_at"] as? Int ?? 0) * 1000
            if let inv = invites.first(where: { $0.channelTag == tag && $0.status == "waiting" }) {
                guard createdMs <= inv.expiresAt, (try? couraInviteOpen(ephPriv: inv.ephPriv, sealed: content)) != nil else { continue }
                var r = inv; r.status = "received"; r.sealedPacket = content
                if let i = invites.firstIndex(where: { $0.channelTag == tag }) { invites[i] = r; save() }
                if space.defaults.bool(forKey: "coura.pref.linkApproval") {
                    let name = (try? couraInviteOpen(ephPriv: r.ephPriv, sealed: content)).flatMap {
                        (try? JSONSerialization.jsonObject(with: $0.payload) as? [String: Any])?["name"] as? String
                    } ?? ""
                    requests.append((tag, Self.sanitize(name)))
                    Notifier.shared.linkRequest(name: Self.sanitize(name))
                } else {
                    await acceptPacket(r)
                }
            } else if let c = convs.first(where: { $0.state == "awaiting" && $0.replyTag == tag }) {
                handleReply(c, content: content)
            } else if let convId = tagToConv[tag] {
                receive(convId, content: content, createdSecs: Int64(e["created_at"] as? Int ?? 0), into: &out)
            }
        }
        // The scanner confirms it got the reply (handshake_ack).
        for c in convs where c.state == "active" && c.handshakeConfirmed && !c.handshakeAckSent {
            if await sendText(c.id, text: jsonString(["type": "handshake_ack"]), id: UUID().uuidString.lowercased(), ts: Self.nowMs()),
               var u = conv(c.id) { u.handshakeAckSent = true; update(u) }
        }
        return out
    }

    private func receive(_ convId: String, content: String, createdSecs: Int64, into out: inout LinkIncoming) {
        guard let store, var c = conv(convId), let secret = c.channelSecret,
              BlockList.shared.contacts[convId] == nil,
              let opened = try? couraInviteReplyOpen(replySecret: secret, sealed: content),
              let outer = try? JSONSerialization.jsonObject(with: opened) as? [String: Any] else { return }
        // My own message, sent back by the relays.
        if outer["to"] as? String == Self.shortId(c.peerIdentityKey) { return }
        guard let m = (outer["m"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let plain = try? SignalLock.run({ try couraLsDecrypt(store: store, ns: Self.ns(convId), local: "me", peer: "peer",
                                              prekey: (outer["p"] as? Int) == 1, body: m) }),
              let inner = try? JSONSerialization.jsonObject(with: plain) as? [String: Any] else { return }
        c.lastInboundAt = max(c.lastInboundAt, createdSecs)
        update(c)
        guard let msgId = inner["id"] as? String, !msgId.isEmpty else { return }
        let ts = (inner["ts"] as? NSNumber)?.int64Value ?? Self.nowMs()
        let ttl = (inner["ttl"] as? NSNumber)?.int64Value
        if inner["hasFile"] as? Bool == true {
            if inner["allowReceipts"] as? Bool != false { out.allowReceipts.append(msgId) }
            out.messages.append(Inbox.Message(id: msgId, from: convId, text: inner["caption"] as? String ?? "", ts: ts,
                                              replyTo: inner["replyTo"] as? String, ttl: ttl, file: Attachment.from(inner)))
            return
        }
        let text = inner["text"] as? String ?? ""
        if text.hasPrefix("{"), let j = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
            let type = j["type"] as? String ?? ""
            if ["call-offer", "call-answer", "ice-candidate", "call-end", "call-reject", "call-timeout"].contains(type) {
                out.callSignals.append((convId, j)); return
            }
            if type == "handshake_ack" {
                if !c.handshakeConfirmed { c.handshakeConfirmed = true; update(c) }
                return
            }
            // This contact's photo and name for me ("My profile for this contact" on their side):
            // never a message, only how the conversation shows.
            if type == "link_photo_set" {
                let data = j["data"] as? String ?? ""
                let pure = data.components(separatedBy: "base64,").last ?? data
                ProfilePhotos.shared.setStored(convId, jpeg: Data(base64Encoded: pure))
                return
            }
            if type == "link_photo_removed" { ProfilePhotos.shared.setStored(convId, jpeg: nil); return }
            if type == "link_name_set" {
                let name = Self.sanitize(j["data"] as? String ?? "")
                if !name.isEmpty && name != c.declaredName {
                    nameChanges.append((convId, c.declaredName, name))
                    c.declaredName = name; update(c)
                }
                return
            }
            if type == "link_preview_update" {
                if let t = j["targetMsgId"] as? String, !t.isEmpty, let p = LinkPreview.from(j) { out.previewUpdates.append((convId, t, p)) }
                return
            }
            if type == "wake_info" || type.hasPrefix("link_") { return }
            if type == "clear_conv" { out.cleared.append(convId); return }
            if ["deleted", "edited", "react", "pin", "poll_vote", "poll_close", "conversation-ttl-update"].contains(type) {
                out.controls.append(Inbox.Control(from: convId, type: type, body: j, ts: ts)); return
            }
            if j["isDeliveryReceipt"] as? Bool == true { if let id = j["messageId"] as? String { out.delivered.append(id) }; return }
            if j["isViewOnceOpenedReceipt"] as? Bool == true { out.controls.append(Inbox.Control(from: convId, type: "viewOnceOpened", body: j, ts: ts)); return }
            // Read by the contact: the "seen" ticks, as for an ID contact (Android LinkMessenger).
            if j["isReadReceipt"] as? Bool == true { out.seen += (j["messageIds"] as? [String]) ?? []; return }
        }
        // Its sender allows read receipts unless it says otherwise (Android: permissive default).
        if inner["allowReceipts"] as? Bool != false { out.allowReceipts.append(msgId) }
        out.messages.append(Inbox.Message(id: msgId, from: convId, text: text, ts: ts, replyTo: inner["replyTo"] as? String, ttl: ttl,
                                          poll: PollSpec.parse(inner["poll"] as? [String: Any])?.json, preview: LinkPreview.from(inner)))
    }
}
