import Foundation

// One-to-one messages to a COURA ID, built exactly as the Android app builds them
// (CouraInitializer.sendMessage → SignalSessionManager → NostrMessageManager.sendMessage):
// 1. the ID's public key, from its signed directory entry (checked against the ID);
// 2. its Signal bundle, from its signed anonymized gift wrap;
// 3. the text encrypted by a Signal session ("SIG3.<3|1>.<base64>");
// 4. the message payload, in a NIP-59 gift wrap (rumor kind 14 → seal kind 13 → wrap kind 1059,
//    with the post-quantum envelope when the recipient published its envelope key).
enum Messenger {
    enum Failure: Error, CustomStringConvertible {
        case idNotFound, keysNotFound, notPublished, ambiguous, noAnswer
        var description: String {
            switch self {
            case .ambiguous: return "Several accounts match this ID"
            case .noAnswer: return "No relay answered"
            case .idNotFound: return "ID not found"
            case .keysNotFound: return "Keys not found for this ID"
            case .notPublished: return "No relay accepted the message"
            }
        }
    }

    struct Peer { let pubkeyHex: String; let bundle: LsBundle; let envKem: Data? }

    // The ID's key: newest directory entry whose author is the announced key and whose key derives
    // to this ID (same checks as NostrMessageManager.resolveAliasFromRelays).
    // strict: several distinct authenticated keys for the ID are refused instead of taking the
    // newest (Android AliasCollisionException), when a conversation is about to start with it.
    // The exact key a QR code or link carries next to the ID ("<ID>/<key>", Android pinPubkey):
    // checked against the ID, kept, and used for that ID from then on instead of the directory, so
    // another key claiming the same ID is never reached. nil without a key; false when it does not
    // match the ID.
    static func pinFromCode(_ code: String) -> Bool? {
        let parts = code.trimmingCharacters(in: .whitespaces).split(separator: "/").map(String.init)
        guard parts.count >= 2 else { return nil }
        let key = parts[1].lowercased()
        guard key.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil, let bytes = Data(hexString: key),
              let derived = try? couraGenerateCouraId(pubkeyXOnly: bytes),
              derived.caseInsensitiveCompare(parts[0]) == .orderedSame else { return false }
        AccountSpace.current.defaults.set(key, forKey: "coura.pin." + derived.uppercased())
        return true
    }

    static func resolve(_ alias: String, relays: RelayPool, strict: Bool = false) async throws -> String {
        if let pinned = AccountSpace.current.defaults.string(forKey: "coura.pin." + alias.uppercased()) { return pinned }
        // The key found for this ID before (Android keyManager.getCachedPubkey): an ID derives from
        // its key, so it never changes; another key claiming the ID later is never reached.
        let cacheKey = "coura.peerKey." + alias.uppercased()
        if let known = AccountSpace.current.defaults.string(forKey: cacheKey) { return known }
        let filter: [String: Any] = ["kinds": [Publisher.kindDirectory], "#d": [alias], "limit": 5]
        var r = await relays.queryCounted(filter)
        // Nothing while some relays refused or stayed silent (rate limits right after the app
        // opens): asked again a little later rather than saying "not found" too soon.
        for delay: UInt64 in [2, 4] where r.events.isEmpty && r.answered < r.total {
            clog("LOOKUP", "\(alias): nothing, \(r.answered)/\(r.total) relays answered, again in \(delay) s")
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            r = await relays.queryCounted(filter)
        }
        let events = r.events
        // No relay answered: not "not found", which would be false.
        if events.isEmpty && r.answered == 0 { throw Failure.noAnswer }
        let verified: [(Int, String)] = events.compactMap { e in
            guard let pub = e["pubkey"] as? String, let content = e["content"] as? String,
                  let obj = try? JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any],
                  obj["pubkey"] as? String == pub,
                  let bytes = Data(hexString: pub),
                  let derived = try? couraGenerateCouraId(pubkeyXOnly: bytes),
                  derived.caseInsensitiveCompare(alias) == .orderedSame else { return nil }
            return ((e["created_at"] as? Int) ?? 0, pub)
        }
        guard let best = verified.max(by: { $0.0 < $1.0 }) else { throw Failure.idNotFound }
        // Several authenticated keys for one ID: refused rather than risk the wrong person (Android
        // AliasCollisionException, on every lookup).
        if Set(verified.map { $0.1 }).count > 1 { throw Failure.ambiguous }
        AccountSpace.current.defaults.set(best.1, forKey: cacheKey)
        return best.1
    }

    // The ID's Signal bundle: copies signed by its account key only, the newest wins (same as
    // NostrMessageManager.fetchSignalBundleChecked / openSignedBundle).
    static func fetchPeer(_ alias: String, relays: RelayPool, strict: Bool = false) async throws -> Peer {
        let pub = try await resolve(alias, relays: relays, strict: strict)
        let index = hex(sha256(Data(pub.utf8)))
        let keysFilter: [String: Any] = ["kinds": [Publisher.kindMessage], "#h": [index], "limit": 20]
        var kr = await relays.queryCounted(keysFilter)
        // Same as the directory: nothing while some relays refused, asked again a little later.
        for delay: UInt64 in [2, 4] where kr.events.isEmpty && kr.answered < kr.total {
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            kr = await relays.queryCounted(keysFilter)
        }
        let events = kr.events
        var best: (Int64, [String: Any])? = nil
        for e in events {
            guard let envelopePub = e["pubkey"] as? String, let content = e["content"] as? String,
                  let tags = e["tags"] as? [[String]],
                  let ephPriv = tags.first(where: { $0.first == "e-priv" && $0.count > 1 })?[1],
                  let innerText = try? couraNip44Decrypt(ciphertextB64: content, recipientPrivkeyHex: ephPriv, senderPubkeyHex: pub),
                  let inner = try? JSONSerialization.jsonObject(with: Data(innerText.utf8)) as? [String: Any],
                  let payload = inner["payload"] as? String, let sigHex = inner["sig"] as? String,
                  let sig = Data(hexString: sigHex), let pubBytes = Data(hexString: pub),
                  couraVerifySchnorr(eventHash: sha256(Data("coura-prekeys-v1|\(envelopePub)|\(payload)".utf8)),
                                     signature: sig, pubkey: pubBytes),
                  let p = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                  (p["alias"] as? String)?.caseInsensitiveCompare(alias) == .orderedSame,
                  (p["v"] as? Int) == 3 else { continue }
            let ts = (p["timestamp"] as? NSNumber)?.int64Value ?? 0
            if best == nil || ts > best!.0 { best = (ts, p) }
        }
        guard let p = best?.1,
              let identity = (p["identityKey"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let spk = p["signedPreKey"] as? [String: Any], let kpk = p["kyberPreKey"] as? [String: Any],
              let spkPub = (spk["publicKey"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let spkSig = (spk["signature"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let kpkPub = (kpk["publicKey"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let kpkSig = (kpk["signature"] as? String).flatMap({ Data(base64Encoded: $0) }) else {
            throw Failure.keysNotFound
        }
        let bundle = LsBundle(identityKey: identity,
                              signedPrekeyId: UInt32((spk["keyId"] as? Int) ?? 0), signedPrekeyPub: spkPub, signedPrekeySig: spkSig,
                              kyberPrekeyId: UInt32((kpk["keyId"] as? Int) ?? 0), kyberPrekeyPub: kpkPub, kyberPrekeySig: kpkSig)
        try couraLsVerifyBundle(bundle: bundle)
        return Peer(pubkeyHex: pub, bundle: bundle, envKem: (p["envKem"] as? String).flatMap { Data(base64Encoded: $0) })
    }

    // Peers already looked up in this session: a group message goes to every member, and the
    // directory and keys of each are not fetched again for every message.
    private static let peerCache = PeerCache()

    // A contact's keys looked up again next time (their session was reset).
    static func forget(_ alias: String) async { await peerCache.forget(alias) }

    static func peer(_ alias: String, relays: RelayPool) async throws -> Peer {
        do {
            return try await peerCache.lookup(alias) { try await fetchPeer(alias, relays: relays) }
        } catch Failure.ambiguous {
            // A send to an ID several accounts claim: said, nothing goes (Android send_ambiguous_id).
            await MainActor.run { Toast.shared.show("⚠ Several accounts match this ID — check the security fingerprint before going on") }
            throw Failure.ambiguous
        }
    }

    // A text encrypted for an ID by its Signal session: "SIG3.<3|1>.<base64>" (3 carries the
    // session setup), as SignalSessionManager.encryptMessage.
    static func signalEncrypt(_ text: String, to alias: String, myId: String, store: FileKeyValueStore,
                              relays: RelayPool) async throws -> String {
        let p = try await peer(alias, relays: relays)
        let nowMs = UInt64(TrustedClock.now * 1000)
        let c = try SignalLock.run({ try couraLsEncrypt(store: store, ns: Publisher.ns, local: myId, peer: alias, bundle: p.bundle,
                                   plaintext: Data(text.utf8), nowMs: nowMs) })
        if c.prekey { SafetyPin.check(alias, store: store) }
        return "SIG3.\(c.prekey ? 3 : 1).\(c.body.base64EncodedString())"
    }

    // Any payload to an ID, in a NIP-59 gift wrap (NostrMessageManager.sendMessage). Returns how
    // many relays took it.
    @discardableResult
    // A group's administrators and relays as its info announces them (Android sendGroupCreatedNotif):
    // the relays it has, or mine for a group I run that has none yet.
    @MainActor static func groupAnnounce(_ gid: String) -> (admins: [String], relays: [String]) {
        let g = Accounts.shared.session(AccountSpace.current.id).groups.group(gid)
        return (g?.admins ?? [], g?.relays ?? GroupStore.ownRelays)
    }
    @MainActor static func groupRelayTargets(_ gid: String) -> [String]? {
        Accounts.shared.session(AccountSpace.current.id).groups.relayTargets(gid)
    }
    // Group messages that may reach someone not listening on the group's relays yet, or any more:
    // sent both ways (Android NostrMessageManager.GROUP_BOTH_WAYS).
    static let groupBothWays: Set<String> = ["group_created", "group-join-request", "group-join-approved", "group-join-denied",
                                             "group-join-cancel", "group-kicked", "group-left-rejected", "group-add-rejected",
                                             "group-info-request"]

    static func sendPayload(_ payload: [String: Any], to alias: String, myPubkeyHex: String, privkey: Data,
                            relays: RelayPool, caller: String = #fileID, line: Int = #line) async throws -> Int {
        // A link conversation: the payload (a call signal, an instruction) as the message's text.
        if LinkEngine.isLink(alias) {
            guard await LinkEngine.shared.sendText(alias, text: jsonString(payload), id: UUID().uuidString.lowercased(),
                                                   ts: Int64(TrustedClock.now * 1000)) else { throw Failure.notPublished }
            return 1
        }
        let p = try await peer(alias, relays: relays)
        let wrap = try giftWrap(jsonString(payload), senderPrivkey: privkey, senderPubkeyHex: myPubkeyHex,
                                recipientPubkeyHex: p.pubkeyHex, recipientKem: p.envKem)
        // A group's traffic goes to that group's relays (GROUPS.md §5); what may reach someone not
        // listening there goes the one-to-one way as well.
        let gid = payload["groupId"] as? String ?? ""
        let targets = gid.isEmpty ? nil : await groupRelayTargets(gid)
        let oneToOne = targets == nil || groupBothWays.contains(payload["type"] as? String ?? "")
        let onGroup = targets.map { RelayPool(relays: $0) }
        let event = Publisher.eventJson(wrap)
        let sentGroup = onGroup == nil ? 0 : await onGroup!.publish(event, caller: caller, line: line)
        let sentOwn = oneToOne ? await relays.publish(event, caller: caller, line: line) : 0
        let sent = max(sentGroup, sentOwn)
        if sent == 0 { throw Failure.notPublished }
        return sent
    }

    // Sends a text to an ID. Returns how many relays took it.
    @discardableResult
    static func sendText(_ text: String, to alias: String, myId: String, myPubkeyHex: String, privkey: Data,
                         store: FileKeyValueStore, relays: RelayPool,
                         messageId: String = UUID().uuidString.lowercased(), ts: Int64? = nil,
                         replyTo: String? = nil, ttl: Int64? = nil, poll: [String: Any]? = nil,
                         preview: LinkPreview? = nil, isKeyed: Bool = false,
                         keyedFileUrl: String? = nil, caller: String = #fileID, line: Int = #line) async throws -> Int {
        // Too large for the relays: uploaded, a marker goes instead (LongText).
        guard let text = isKeyed ? text : await LongText.prepare(text, accountSk: privkey) else { throw Failure.notPublished }
        // A link conversation: on its own channel (LinkMessenger.send).
        if LinkEngine.isLink(alias) {
            guard await LinkEngine.shared.sendText(alias, text: text, id: messageId, ts: ts ?? Int64(TrustedClock.now * 1000),
                                                   replyTo: replyTo, ttl: ttl, poll: poll, preview: preview) else { throw Failure.notPublished }
            return 1
        }
        let encrypted = try await signalEncrypt(text, to: alias, myId: myId, store: store, relays: relays)
        var payload: [String: Any] = [
            "from": myId, "to": alias, "encrypted": encrypted, "id": messageId,
            "ts": ts ?? Int64(TrustedClock.now * 1000), "type": "message", "nokey": true, "sent": false,
            "hasFile": false, "allowReceipts": AccountSpace.current.defaults.bool(forKey: "coura.pref.readReceipts"),
        ]
        if let replyTo { payload["replyTo"] = replyTo }
        if let ttl { payload["ttl"] = ttl }
        if let poll { payload["poll"] = poll }
        if let preview { for (k, v) in preview.fields { payload[k] = v } }
        if isKeyed { payload["isKeyedText"] = true }
        if let keyedFileUrl { payload["keyedFile"] = true; payload["keyedFileUrl"] = keyedFileUrl }
        return try await sendPayload(payload, to: alias, myPubkeyHex: myPubkeyHex, privkey: privkey, relays: relays, caller: caller, line: line)
    }

    // NIP-59 gift wrap, as NostrCrypto.wrapEvent on Android.
    static func giftWrap(_ content: String, senderPrivkey: Data, senderPubkeyHex: String,
                         recipientPubkeyHex: String, recipientKem: Data?) throws -> Event {
        let now = UInt64(TrustedClock.now)
        let rumorTags = [["p", recipientPubkeyHex]]
        let rumorId = hex(couraComputeEventId(pubkeyHex: senderPubkeyHex, createdAt: now, kind: 14,
                                              tags: rumorTags, content: content))
        let rumor = jsonString(["id": rumorId, "kind": 14, "content": content, "created_at": now,
                                "pubkey": senderPubkeyHex, "tags": rumorTags])
        // Seal: the rumor encrypted sender → recipient, signed by the sender, time shifted back.
        let sealContent = try couraNip44Encrypt(plaintext: rumor, senderPrivkeyHex: hex(senderPrivkey),
                                                recipientPubkeyHex: recipientPubkeyHex)
        let seal = try couraSignEvent(pubkeyHex: senderPubkeyHex, createdAt: now - UInt64.random(in: 0..<172800),
                                      kind: 13, tags: [], content: sealContent, privkey: senderPrivkey)
        let sealJson = couraEventToJson(event: seal)
        // Wrap: the seal encrypted from a throwaway key, signed by it.
        let ephemeral = try couraGenerateRandomIdentity()
        let wrapContent: String
        if let kem = recipientKem, !kem.isEmpty {
            wrapContent = try couraEnvelopeEncrypt(plaintext: sealJson, senderSk: ephemeral.privkey,
                                                   recipientPubkeyHex: recipientPubkeyHex, kemPk: kem)
        } else {
            wrapContent = try couraNip44Encrypt(plaintext: sealJson, senderPrivkeyHex: hex(ephemeral.privkey),
                                                recipientPubkeyHex: recipientPubkeyHex)
        }
        return try couraSignEvent(pubkeyHex: ephemeral.pubkeyHex, createdAt: now - UInt64.random(in: 0..<172800),
                                  kind: Publisher.kindMessage, tags: [["p", recipientPubkeyHex]],
                                  content: wrapContent, privkey: ephemeral.privkey)
    }
}

extension Data {
    init?(hexString: String) {
        guard hexString.count % 2 == 0 else { return nil }
        var data = Data(capacity: hexString.count / 2)
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            guard let byte = UInt8(hexString[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        self = data
    }
}

actor PeerCache {
    private var peers: [String: Messenger.Peer] = [:]
    private var inflight: [String: Task<Messenger.Peer, Error>] = [:]
    private var failed: [String: (at: Date, error: Error)] = [:]
    func get(_ alias: String) -> Messenger.Peer? { peers[alias.uppercased()] }
    func set(_ alias: String, _ peer: Messenger.Peer) { peers[alias.uppercased()] = peer }
    func forget(_ alias: String) { peers[alias.uppercased()] = nil; failed[alias.uppercased()] = nil }

    // One lookup per ID at a time: what asks meanwhile (a burst of receipts after a backlog) waits for
    // it instead of opening its own connections; an ID just failed is not asked again for 15 s. Without
    // this, each failure brought more lookups, until the relays refused the device altogether.
    func lookup(_ alias: String, _ fetch: @escaping @Sendable () async throws -> Messenger.Peer) async throws -> Messenger.Peer {
        let k = alias.uppercased()
        if let p = peers[k] { return p }
        if let f = failed[k], Date().timeIntervalSince(f.at) < 15 { throw f.error }
        if let t = inflight[k] { return try await t.value }
        let t = Task { try await fetch() }
        inflight[k] = t
        do {
            let p = try await t.value
            inflight[k] = nil
            peers[k] = p
            failed[k] = nil
            return p
        } catch {
            inflight[k] = nil
            failed[k] = (Date(), error)
            throw error
        }
    }
}
