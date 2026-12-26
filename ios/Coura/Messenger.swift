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
        case idNotFound, keysNotFound, notPublished
        var description: String {
            switch self {
            case .idNotFound: return "ID not found"
            case .keysNotFound: return "Keys not found for this ID"
            case .notPublished: return "No relay accepted the message"
            }
        }
    }

    struct Peer { let pubkeyHex: String; let bundle: LsBundle; let envKem: Data? }

    // The ID's key: newest directory entry whose author is the announced key and whose key derives
    // to this ID (same checks as NostrMessageManager.resolveAliasFromRelays).
    static func resolve(_ alias: String, relays: RelayPool) async throws -> String {
        let events = await relays.query(["kinds": [Publisher.kindDirectory], "#d": [alias], "limit": 5])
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
        return best.1
    }

    // The ID's Signal bundle: copies signed by its account key only, the newest wins (same as
    // NostrMessageManager.fetchSignalBundleChecked / openSignedBundle).
    static func fetchPeer(_ alias: String, relays: RelayPool) async throws -> Peer {
        let pub = try await resolve(alias, relays: relays)
        let index = hex(sha256(Data(pub.utf8)))
        let events = await relays.query(["kinds": [Publisher.kindMessage], "#h": [index], "limit": 20])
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

    // Sends a text to an ID. Returns how many relays took it.
    @discardableResult
    static func sendText(_ text: String, to alias: String, myId: String, myPubkeyHex: String, privkey: Data,
                         store: FileKeyValueStore, relays: RelayPool,
                         messageId: String = UUID().uuidString.lowercased()) async throws -> Int {
        let peer = try await fetchPeer(alias, relays: relays)
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let c = try couraLsEncrypt(store: store, ns: Publisher.ns, local: myId, peer: alias, bundle: peer.bundle,
                                   plaintext: Data(text.utf8), nowMs: nowMs)
        let encrypted = "SIG3.\(c.prekey ? 3 : 1).\(c.body.base64EncodedString())"
        let payload = jsonString([
            "from": myId, "to": alias, "encrypted": encrypted, "id": messageId,
            "ts": Int64(nowMs), "type": "message", "nokey": true, "sent": false, "hasFile": false,
            "allowReceipts": false,
        ])
        let wrap = try giftWrap(payload, senderPrivkey: privkey, senderPubkeyHex: myPubkeyHex,
                                recipientPubkeyHex: peer.pubkeyHex, recipientKem: peer.envKem)
        let sent = await relays.publish(Publisher.eventJson(wrap))
        if sent == 0 { throw Failure.notPublished }
        return sent
    }

    // NIP-59 gift wrap, as NostrCrypto.wrapEvent on Android.
    static func giftWrap(_ content: String, senderPrivkey: Data, senderPubkeyHex: String,
                         recipientPubkeyHex: String, recipientKem: Data?) throws -> Event {
        let now = UInt64(Date().timeIntervalSince1970)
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
