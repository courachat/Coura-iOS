import Foundation

// Incoming one-to-one messages, opened as the Android app opens them
// (NostrCrypto.unwrapEvent → CouraInitializer message handling → SignalSessionManager.decryptMessage):
// gift wrap (envelope or NIP-44) → seal → rumor, the rumor's author checked against the seal's,
// the sender's ID checked against the seal's key, then the Signal session.
@MainActor
final class Inbox: ObservableObject {
    struct Message: Identifiable { let id: String; let from: String; let text: String; let ts: Int64 }

    @Published private(set) var messages: [Message] = []
    // Messages of mine the peer confirmed receiving (their automatic delivery receipts).
    @Published private(set) var delivered = Set<String>()
    // Wraps already opened: a Signal message can be decrypted only once.
    private var handled = Set<String>()

    // Reads the gift wraps addressed to this account and opens the new ones. Gift wraps carry a
    // time shifted up to 48 h into the past, so the window starts further back.
    func refresh(myId: String, myPubkeyHex: String, privkey: Data, store: FileKeyValueStore, relays: RelayPool) async {
        let since = Int(Date().timeIntervalSince1970) - 3 * 24 * 3600
        let events = await relays.query(["kinds": [Publisher.kindMessage], "#p": [myPubkeyHex], "since": since], timeout: 6)
        for e in events {
            guard let id = e["id"] as? String, !handled.contains(id) else { continue }
            handled.insert(id)
            guard let m = Inbox.open(e, myId: myId, privkey: privkey, store: store) else { continue }
            // A delivery receipt is a control message, not a text: {"isDeliveryReceipt":true,"messageId":…}.
            if let obj = try? JSONSerialization.jsonObject(with: Data(m.text.utf8)) as? [String: Any],
               obj["isDeliveryReceipt"] as? Bool == true {
                if let mid = obj["messageId"] as? String { delivered.insert(mid) }
                continue
            }
            messages.append(m)
            messages.sort { $0.ts < $1.ts }
        }
    }

    nonisolated static func open(_ e: [String: Any], myId: String, privkey: Data, store: FileKeyValueStore) -> Message? {
        guard let id = e["id"] as? String, let wrapPub = e["pubkey"] as? String, let wrapContent = e["content"] as? String,
              let sealText = try? couraEnvelopeDecrypt(content: wrapContent, recipientSk: privkey, senderPubkeyHex: wrapPub),
              let seal = try? JSONSerialization.jsonObject(with: Data(sealText.utf8)) as? [String: Any],
              let sealPub = seal["pubkey"] as? String, let sealContent = seal["content"] as? String,
              let rumorText = try? couraNip44Decrypt(ciphertextB64: sealContent, recipientPrivkeyHex: hex(privkey), senderPubkeyHex: sealPub),
              let rumor = try? JSONSerialization.jsonObject(with: Data(rumorText.utf8)) as? [String: Any],
              (rumor["pubkey"] as? String ?? sealPub) == sealPub,
              let payloadText = rumor["content"] as? String,
              let payload = try? JSONSerialization.jsonObject(with: Data(payloadText.utf8)) as? [String: Any],
              payload["type"] as? String == "message",
              let from = payload["from"] as? String, let encrypted = payload["encrypted"] as? String
        else { return nil }
        // Only the seal's key is authenticated: the claimed sender ID must derive from it.
        guard let sealBytes = Data(hexString: sealPub),
              let derived = try? couraGenerateCouraId(pubkeyXOnly: sealBytes),
              derived.caseInsensitiveCompare(from) == .orderedSame else { return nil }
        // "SIG3.<3|1>.<base64>": 3 carries the session setup.
        let parts = encrypted.split(separator: ".", maxSplits: 2).map(String.init)
        guard parts.count == 3, parts[0] == "SIG3", let type = Int(parts[1]), type == 3 || type == 1,
              let body = Data(base64Encoded: parts[2]),
              let plain = try? couraLsDecrypt(store: store, ns: Publisher.ns, local: myId, peer: from, prekey: type == 3, body: body),
              let text = String(data: plain, encoding: .utf8) else { return nil }
        let ts = (payload["ts"] as? NSNumber)?.int64Value ?? 0
        return Message(id: id, from: from, text: text, ts: ts)
    }
}
