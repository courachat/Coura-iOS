import Foundation

// A lost Signal session (Android requestSessionReset / handleSessionResetRequest): when a contact
// recovered their account or reinstalled, their new keys no longer match our session and what one
// side writes cannot be read. Relays cannot tell, so the side that fails to read asks for a new
// session ("session_reset_request", sent in the envelope only); the other side starts a fresh one on
// the asker's current keys and sends again what was never acknowledged, with the same ids, and its
// group keys for the groups they share. A copy already read (relays replay for days) or a message
// older than this feature asks nothing; one request per contact every 30 s at most.
@MainActor
enum SessionReset {
    static let type = "session_reset_request"
    private static let throttle: TimeInterval = 30
    private static let fresh: TimeInterval = 120
    private static var requestedAt: [String: Date] = [:]
    private static var handledAt: [String: Date] = [:]
    private static var setupAt: [String: Date] = [:]
    private static var deferred = Set<String>()
    private static let readKey = "coura.signalRead", sinceKey = "coura.signalReadSince"

    private static func key(_ space: AccountSpace, _ peer: String) -> String { space.id + "|" + peer.uppercased() }

    // A message read here: never mistaken later for a lost session when relays hand it again.
    static func markRead(_ id: String, space: AccountSpace) {
        guard !id.isEmpty else { return }
        var l = space.defaults.stringArray(forKey: readKey) ?? []
        if l.contains(id) { return }
        l.append(id)
        space.defaults.set(Array(l.suffix(4000)), forKey: readKey)
    }

    // When this phone started keeping those marks: anything older asks nothing.
    private static func readSince(_ space: AccountSpace) -> Int64 {
        if let v = (space.defaults.object(forKey: sinceKey) as? NSNumber)?.int64Value { return v }
        let now = Int64(TrustedClock.now * 1000)
        space.defaults.set(now, forKey: sinceKey)
        return now
    }

    // A new session set up by this contact was just accepted here.
    static func noteSetup(_ peer: String, space: AccountSpace) { setupAt[key(space, peer)] = Date() }
    private static func freshSetup(_ peer: String, _ space: AccountSpace) -> Bool {
        Date().timeIntervalSince(setupAt[key(space, peer)] ?? .distantPast) < fresh
    }

    // Reader side: a message from this contact could not be decrypted.
    static func unreadable(from peer: String, messageId: String, ts: Int64, account: Account, chats: ChatStore) {
        let space = account.space
        _ = readSince(space)
        if (space.defaults.stringArray(forKey: readKey) ?? []).contains(messageId) { return }
        if chats.conversation(peer)?.messages.contains(where: { $0.id == messageId }) == true { return }
        if ts > 0 && ts < readSince(space) { return }
        // Their fresh session is in place: what still fails is left from older ones.
        if freshSetup(peer, space) { return }
        let k = key(space, peer)
        guard Date().timeIntervalSince(requestedAt[k] ?? .distantPast) > throttle,
              let me = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        requestedAt[k] = Date()
        clog("SIGNAL", "unreadable message, new session asked")
        let request: [String: Any] = ["type": type, "from": me, "to": peer, "ts": Int64(TrustedClock.now * 1000), "id": UUID().uuidString.lowercased()]
        Task { _ = try? await Messenger.sendPayload(request, to: peer, myPubkeyHex: pub, privkey: sk, relays: RelayPool()) }
    }

    // Writer side: the contact asked for a new session.
    static func handle(from peer: String, account: Account, chats: ChatStore, groups: GroupStore) async {
        let space = account.space
        let hasConversation = chats.conversation(peer).map { !$0.messages.isEmpty } ?? false
        let shared = groups.groups.filter { $0.removedMe != true && $0.members.contains(peer) }
        guard hasConversation || !shared.isEmpty, let me = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        let k = key(space, peer)
        // They just set up a session with me: it works both ways; what they missed goes over it.
        if freshSetup(peer, space) {
            await resend(peer, account: account, chats: chats)
            return
        }
        let wait = throttle - Date().timeIntervalSince(handledAt[k] ?? .distantPast)
        if wait > 0 {
            // Too soon after the last one: handled once the window is over, not dropped.
            guard deferred.insert(k).inserted else { return }
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            deferred.remove(k)
            await handle(from: peer, account: account, chats: chats, groups: groups)
            return
        }
        handledAt[k] = Date()
        clog("SIGNAL", "new session asked by a contact: resending")
        try? SignalLock.run({ try couraLsResetSession(store: account.store, ns: Publisher.ns, peer: peer) })
        await Messenger.forget(peer)
        if hasConversation { await resend(peer, account: account, chats: chats) }
        // My group keys sent over the lost session never got through either.
        let identity = GroupMessenger.Identity(id: me, pubkeyHex: pub, privkey: sk, store: account.store)
        for g in shared { _ = await GroupMessenger.shareKey(groupId: g.id, to: peer, me: identity) }
    }

    // My latest messages the contact never acknowledged (30 at most), again with their ids and times.
    private static func resend(_ peer: String, account: Account, chats: ChatStore) async {
        guard let me = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        let now = Int64(TrustedClock.now * 1000)
        let mine = (chats.conversation(peer)?.messages ?? [])
            .filter { $0.sent && $0.status == "sent" && $0.isSystem != true && $0.trace != true && ($0.expiresAt ?? .max) > now }
            .sorted { $0.ts < $1.ts }.suffix(30)
        for m in mine {
            let ttl = m.expiresAt.map { ($0 - m.ts) / 1000 }
            if let f = m.file {
                guard f.url != nil else { continue }
                var fields = f.fields(caption: m.text)
                if f.isVoice { fields["fileSize"] = nil }
                _ = try? await Messenger.sendFile(fields, to: peer, myId: me, myPubkeyHex: pub, privkey: sk, store: account.store,
                                                  relays: RelayPool(), messageId: m.id, ts: m.ts, replyTo: m.replyTo, ttl: ttl)
            } else {
                _ = try? await Messenger.sendText(m.keyed ?? m.text, to: peer, myId: me, myPubkeyHex: pub, privkey: sk, store: account.store,
                                                  relays: RelayPool(), messageId: m.id, ts: m.ts, replyTo: m.replyTo, ttl: ttl,
                                                  poll: PollSpec.parse(json: m.poll)?.dict, preview: m.keyed == nil ? m.preview : nil,
                                                  isKeyed: m.keyed != nil)
            }
        }
    }
}
