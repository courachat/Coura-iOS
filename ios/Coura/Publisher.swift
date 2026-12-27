import Foundation
import CryptoKit

// What makes this account reachable, published exactly as the Android app does
// (NostrMessageManager.publishProfile / publishSignalPrekeys), so an Android phone finds an iPhone's
// ID and can start a conversation with it:
// - the directory entry (kind 30079): "this ID is this public key", signed by the account;
// - the Signal bundle, as an anonymized gift wrap (kind 1059): throwaway author, opaque index
//   sha256(pubkey hex), signed by the account inside, kept 24 h by the relays.
enum Publisher {
    static let kindDirectory: UInt32 = 30079
    static let kindMessage: UInt32 = 1059
    // Key namespace of the account in the core store (as SignalKeyManager.NS on Android).
    static let ns = "main"

    struct Result { let directory: Int; let prekeys: Int }

    static func publishIdentity(couraId: String, pubkeyHex: String, privkey: Data, store: FileKeyValueStore,
                                relays: RelayPool) async throws -> Result {
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        // Creates the Signal identity and prekeys if missing; never replaces existing ones.
        try couraLsInitKeys(store: store, ns: ns, nowMs: nowMs)

        let directory = try directoryEvent(couraId: couraId, pubkeyHex: pubkeyHex, privkey: privkey)
        let prekeys = try prekeyEvent(couraId: couraId, pubkeyHex: pubkeyHex, privkey: privkey, store: store, nowMs: nowMs)
        async let d = relays.publish(eventJson(directory))
        async let p = relays.publish(eventJson(prekeys))
        return Result(directory: await d, prekeys: await p)
    }

    // The directory entry alone, again: after a change of Privacy → Messages.
    static func publishDirectory(couraId: String, pubkeyHex: String, privkey: Data, relays: RelayPool) async -> Int {
        guard let e = try? directoryEvent(couraId: couraId, pubkeyHex: pubkeyHex, privkey: privkey) else { return 0 }
        return await relays.publish(eventJson(e))
    }

    // Not discoverable (Privacy → Messages set to My contacts or Nobody): the entry stays, without
    // the key, so the ID no longer leads to it (Android publishProfile).
    static func directoryEvent(couraId: String, pubkeyHex: String, privkey: Data,
                               discoverable: Bool = PrivacyPrefs.idPrivacy == "everyone") throws -> Event {
        let content = jsonString(["alias": couraId, "pubkey": discoverable ? pubkeyHex : ""])
        let tags = [["d", couraId], ["alias", couraId], ["client", "COURA"]]
        return try couraSignEvent(pubkeyHex: pubkeyHex, createdAt: UInt64(Date().timeIntervalSince1970),
                                  kind: kindDirectory, tags: tags, content: content, privkey: privkey)
    }

    static func prekeyEvent(couraId: String, pubkeyHex: String, privkey: Data, store: FileKeyValueStore,
                            nowMs: UInt64) throws -> Event {
        let b = try couraLsBundle(store: store, ns: ns)
        // The bundle as Android publishes it (SignalPublicBundle.toJson, "v": 3), with the alias, the
        // time and the envelope key (post-quantum gift-wrap layer, CRYPTO_SPEC §5.5).
        let payloadObject: [String: Any] = [
            "v": 3,
            "identityKey": b.identityKey.base64EncodedString(),
            "signedPreKey": ["keyId": Int(b.signedPrekeyId), "publicKey": b.signedPrekeyPub.base64EncodedString(),
                             "signature": b.signedPrekeySig.base64EncodedString()],
            "kyberPreKey": ["keyId": Int(b.kyberPrekeyId), "publicKey": b.kyberPrekeyPub.base64EncodedString(),
                            "signature": b.kyberPrekeySig.base64EncodedString()],
            "alias": couraId,
            "timestamp": Int64(nowMs),
            "envKem": try couraEnvelopeKemPublic(accountSk: privkey).base64EncodedString(),
        ]
        let payload = jsonString(payloadObject)

        // Throwaway author. The envelope's own encryption authenticates nothing (its private key is
        // published in e-priv), so the payload is Schnorr-signed with the account key.
        let ephemeral = try couraGenerateRandomIdentity()
        let signingHash = sha256(Data("coura-prekeys-v1|\(ephemeral.pubkeyHex)|\(payload)".utf8))
        let inner = jsonString(["payload": payload,
                                "sig": hex(try couraSignSchnorr(eventHash: signingHash, privkey: privkey))])
        // Reversed ECDH: account key → ephemeral public key; readers open it with the ephemeral
        // private key and the account's public key.
        let encrypted = try couraNip44Encrypt(plaintext: inner, senderPrivkeyHex: hex(privkey),
                                              recipientPubkeyHex: ephemeral.pubkeyHex)
        let now = UInt64(nowMs / 1000)
        let tags = [["h", hex(sha256(Data(pubkeyHex.utf8)))],
                    ["e-priv", hex(ephemeral.privkey)],
                    ["expiration", String(now + 86400)]]
        // Timestamp shifted into the past (NIP-59), like every gift wrap.
        let createdAt = now - UInt64.random(in: 0..<172800)
        return try couraSignEvent(pubkeyHex: ephemeral.pubkeyHex, createdAt: createdAt, kind: kindMessage,
                                  tags: tags, content: encrypted, privkey: ephemeral.privkey)
    }

    // An event as relays take it (NIP-01).
    static func eventJson(_ e: Event) -> [String: Any] {
        ["id": e.id, "pubkey": e.pubkey, "created_at": e.createdAt, "kind": e.kind,
         "tags": e.tags, "content": e.content, "sig": e.sig]
    }
}

func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }
func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
func jsonString(_ object: Any) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? Data()
    return String(data: data, encoding: .utf8) ?? "{}"
}
