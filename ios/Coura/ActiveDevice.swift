import Foundation

// An account lives on one device (Android syncActiveDevice / buildActiveDeviceEvent): a recovery
// publishes a replaceable marker (kind 30078, d "coura-active-device"), its content encrypted to the
// account itself — this device's id and since when — and signed by the account key, so a relay can
// neither read nor forge it. Each device checks it at most hourly: a newer marker from another
// device, set after the account came here, means it was recovered elsewhere, and the account leaves
// this phone (that account only). It covers a phone offline longer than the 30 days the recovery's
// wipe command stays on relays.
@MainActor
enum ActiveDevice {
    static let kind: UInt32 = 30078
    static let tag = "coura-active-device"
    static let claimKey = "coura.activeClaim"
    private static var checkedAt: [String: Date] = [:]
    private static var running = Set<String>()

    // A recovery on this device: the marker goes out at the next check.
    static func claim(_ defaults: UserDefaults) {
        defaults.set(Int64(TrustedClock.now * 1000), forKey: claimKey)
    }

    private static func relays() -> RelayPool {
        RelayPool(relays: Array(NSOrderedSet(array: RelaySettings.active + RelayPool.defaultRelays)) as? [String])
    }

    // True when the account left this device.
    static func sync(account: Account, chats: ChatStore, groups: GroupStore, floor: Int64) async -> Bool {
        let space = account.space
        let d = space.defaults
        let since = (d.object(forKey: claimKey) as? NSNumber)?.int64Value ?? 0
        guard since > 0 || Date().timeIntervalSince(checkedAt[space.id] ?? .distantPast) > 3600,
              !running.contains(space.id), !Net.blocked,
              let pub = account.pubkeyHex, let sk = account.privateKey() else { return false }
        running.insert(space.id)
        defer { running.remove(space.id) }
        let me = DeviceId.current
        let skHex = sk.map { String(format: "%02x", $0) }.joined()
        if since > 0,
           let content = try? couraNip44Encrypt(plaintext: jsonString(["device": me, "since": since]), senderPrivkeyHex: skHex, recipientPubkeyHex: pub),
           let ev = try? couraSignEvent(pubkeyHex: pub, createdAt: UInt64(TrustedClock.now), kind: kind, tags: [["d", tag]], content: content, privkey: sk),
           await relays().publish(Publisher.eventJson(ev)) > 0 {
            d.removeObject(forKey: claimKey)
            clog("SECURITY", "active-device marker published")
        }
        var newest: (device: String, since: Int64)?
        for e in await relays().query(["kinds": [kind], "authors": [pub], "#d": [tag], "limit": 5]) {
            guard e["pubkey"] as? String == pub, (e["kind"] as? NSNumber)?.uint32Value == kind,
                  let ev = try? couraEventFromJson(json: jsonString(e)), (try? couraVerifyEvent(event: ev)) == true,
                  let content = e["content"] as? String,
                  let plain = try? couraNip44Decrypt(ciphertextB64: content, recipientPrivkeyHex: skHex, senderPubkeyHex: pub),
                  let o = try? JSONSerialization.jsonObject(with: Data(plain.utf8)) as? [String: Any],
                  let device = o["device"] as? String, !device.isEmpty,
                  let s = (o["since"] as? NSNumber)?.int64Value else { continue }
            if newest == nil || s > newest!.since { newest = (device, s) }
        }
        checkedAt[space.id] = Date()
        guard let claim = newest, claim.device != me, claim.since > floor else { return false }
        clog("SECURITY", "account recovered on another device: it leaves this one")
        wipeEverything(account: account, chats: chats, groups: groups)
        return true
    }
}
