import Foundation
import CryptoKit

// The account's channels kept on the relays (CHANNELS.md §9, Android ChannelManager.backupJson /
// publishBackup / restoreFromBackup / moveBackup): every channel made or followed — keys, links,
// members, settings — encrypted to the account key in replaceable events (kind 30078, one "d" per
// part), so a recovery on a new device (iPhone or Android) brings them back. Posts are not in it:
// they come back from the relays. Same JSON as Android, both ways.
@MainActor
enum ChannelBackup {
    static let restoreKey = "coura.channelRestore"
    private static let hashKey = "coura.channelBackupHash"
    private static var running = Set<String>()
    private static var lastTry: [String: Date] = [:]

    // A recovery on this device: the channels are read back at the next round.
    static func markRestore(_ d: UserDefaults) { d.set(TrustedClock.now, forKey: restoreKey) }

    private static func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
    private static func unhex(_ s: Any?) -> Data? { (s as? String).flatMap { $0.isEmpty ? nil : Data(hexString: $0) } }

    // Every channel of this account, as Android writes it.
    static func json() -> [String: Any] {
        let d = AccountSpace.current.defaults
        var list: [[String: Any]] = []
        for c in ChannelStore.shared.channels {
            let own = ChannelCreator.own(c.id)
            var o: [String: Any] = [
                "id": c.id, "role": own != nil ? "creator" : "member", "name": c.name, "about": c.about,
                "aboutLangs": c.aboutLangs.map { jsonString($0) } ?? "",
                "retention": c.retention, "since": c.since,
                "comments": c.commentsOpen ?? own?.commentsOpen ?? true, "reactions": c.reactionsOpen ?? true,
                "reaction_set": c.reactionSet.map { jsonString($0) } ?? "",
                "blocked": c.blocked ?? [], "closed": c.closedByMe ?? false,
                "relays": c.relays, "joinState": c.joinState, "muted": c.muted, "pinned": false, "createdAt": c.createdAt,
                "keys": c.keys.map { ["g": $0.g, "key": hex($0.key), "from": $0.from] },
                "admins": (c.admins ?? []).map { a -> [String: Any] in
                    var x: [String: Any] = ["pk": a.pk, "from": a.from]
                    if let u = a.until { x["until"] = u }
                    if let n = a.name { x["name"] = n }
                    return x
                },
                "protect": c.protect ?? false, "sign": c.sign ?? false, "approve": c.approve ?? own?.approve ?? false,
                "dm": c.allowDm ?? false, "dmVoice": c.dmVoice ?? false, "share": c.share ?? false, "showSubs": c.showSubs ?? false,
                "multiLang": c.multiLang ?? false,
            ]
            if let p = c.picture { o["picture"] = jsonString(ChannelCreator.fileRef(p)) }
            if let own {
                o["sk"] = hex(own.channelSk)
                o["staffSk"] = hex(own.staffSk)
                o["staffPk"] = own.staffPk
                o["links"] = own.links.map { l -> [String: Any] in
                    ["pk": l.invitePk, "sk": hex(l.inviteSk), "kind": l.kind, "expiresAt": l.expiresAt, "closed": l.closed,
                     "usedBy": l.usedBy ?? "", "madeBy": "", "relays": [String](), "createdAt": l.createdAt ?? 0]
                }
                if let r = own.removed, !r.isEmpty { o["removed"] = r }
                let blocked = Set(c.blocked ?? [])
                let dmBlocked = Set(own.dmBlocked ?? [])
                o["members"] = own.members.map { m -> [String: Any] in
                    ["pk": m.pk, "joinedAt": m.joinedAt, "blocked": blocked.contains(m.pk), "dmBlocked": dmBlocked.contains(m.pk), "pq": hex(m.pq)]
                }
            } else {
                // A member's own pseudonym key, its post-quantum key with the creator, its attestations.
                o["memberSk"] = hex(c.memberSk)
                if let pq = Sealed.fromDefaults(d.data(forKey: "coura.channelPq." + c.id)) { o["memberPq"] = hex(pq) }
                if let atts = c.atts, !atts.isEmpty {
                    var all: [String: Any] = [:]
                    for (g, v) in atts {
                        let parts = v.split(separator: "|", maxSplits: 1).map(String.init)
                        guard parts.count == 2 else { continue }
                        all[g] = ["a": parts[0], "j": Int64(parts[1]) ?? 0]
                    }
                    o["memberAtt"] = jsonString(all)
                }
                if let s = c.staffSk { o["staffSk"] = hex(s) }
                if let p = c.staffPk { o["staffPk"] = p }
                if let l = c.adminLink { o["permanentLink"] = l }
            }
            if let end = c.endsAt { o["endsAt"] = end; o["maxMembers"] = c.maxMembers ?? 0; o["roomVoice"] = c.voice ?? true }
            list.append(o)
        }
        return ["channels": list]
    }

    // Published under the account key, in parts small enough for one event each; part 0 says how many.
    static func publish(accountSk: Data, json given: [String: Any]? = nil) async -> Bool {
        let text = jsonString(given ?? json())
        var chunks: [String] = []
        var rest = Substring(text)
        while !rest.isEmpty { chunks.append(String(rest.prefix(6000))); rest = rest.dropFirst(6000) }
        if chunks.isEmpty { chunks = [""] }
        let t = UInt64(TrustedClock.now)
        var ok = true
        for (i, chunk) in chunks.enumerated() {
            let part = jsonString(["n": chunks.count, "i": i, "data": chunk])
            guard let ev = try? couraChannelBackupEvent(accountSk: accountSk, part: UInt32(i), plaintext: part, createdAt: t) else { return false }
            ok = await RelayPool().publish(Publisher.eventJson(ev)) > 0 && ok
        }
        return ok
    }

    // Reads the account's backup and puts its channels back. How many came back.
    static func restore(accountSk: Data) async -> Int {
        guard let pk = try? couraChannelPublicKey(secret: accountSk) else { return 0 }
        func part(_ i: Int) async -> [String: Any]? {
            guard let dTag = try? couraChannelBackupD(accountSk: accountSk, part: UInt32(i)) else { return nil }
            var best: (Int, [String: Any])?
            for e in await RelayPool().query(["kinds": [30078], "authors": [pk], "#d": [dTag], "limit": 5]) {
                guard let ev = try? couraEventFromJson(json: jsonString(e)),
                      let plain = try? couraChannelBackupOpen(accountSk: accountSk, part: UInt32(i), event: ev),
                      let o = try? JSONSerialization.jsonObject(with: Data(plain.utf8)) as? [String: Any] else { continue }
                let at = e["created_at"] as? Int ?? 0
                if best == nil || at > best!.0 { best = (at, o) }
            }
            return best?.1
        }
        guard let first = await part(0) else { return 0 }
        var text = first["data"] as? String ?? ""
        let n = (first["n"] as? NSNumber)?.intValue ?? 1
        if n > 1 {
            for i in 1..<n {
                guard let p = await part(i), let d = p["data"] as? String else { return 0 }
                text += d
            }
        }
        guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let channels = root["channels"] as? [[String: Any]] else { return 0 }
        var restored = 0
        let d = AccountSpace.current.defaults
        for o in channels {
            guard let id = o["id"] as? String, id.count == 64, ChannelStore.shared.channel(id) == nil else { continue }
            let creator = o["role"] as? String == "creator"
            // A creator's pseudonym key is derived from the account (Android keeps none); a member's is in the backup.
            let memberSk: Data
            if !creator, let s = unhex(o["memberSk"]) { memberSk = s }
            else if let m = try? couraChannelMemberKeypair(accountSk: accountSk, channelPkHex: id) { memberSk = m.secret }
            else { continue }
            guard let memberPk = try? couraChannelPublicKey(secret: memberSk) else { continue }
            let keys = ((o["keys"] as? [[String: Any]]) ?? []).compactMap { k -> ChannelKey? in
                guard let g = (k["g"] as? NSNumber)?.intValue, let key = unhex(k["key"]) else { return nil }
                return ChannelKey(g: g, key: key, from: (k["from"] as? NSNumber)?.int64Value ?? 0)
            }
            let now = Int64(TrustedClock.now)
            var c = ChannelRec(id: id, name: o["name"] as? String ?? "", about: o["about"] as? String ?? "", memberSk: memberSk, memberPk: memberPk,
                               keys: keys, relays: (o["relays"] as? [String]) ?? [], joinState: o["joinState"] as? String ?? "member",
                               createdAt: (o["createdAt"] as? NSNumber)?.int64Value ?? now)
            c.since = (o["since"] as? NSNumber)?.int64Value ?? 0
            c.retention = (o["retention"] as? NSNumber)?.intValue ?? 3
            c.muted = o["muted"] as? Bool ?? false
            c.commentsOpen = o["comments"] as? Bool
            c.reactionsOpen = o["reactions"] as? Bool
            if let rs = o["reaction_set"] as? String, let data = rs.data(using: .utf8), let set = try? JSONSerialization.jsonObject(with: data) as? [String], !set.isEmpty { c.reactionSet = set }
            if let al = o["aboutLangs"] as? String, let data = al.data(using: .utf8), let m = try? JSONSerialization.jsonObject(with: data) as? [String: String] { c.aboutLangs = m }
            c.blocked = o["blocked"] as? [String]
            c.closedByMe = (o["closed"] as? Bool) == true ? true : nil
            c.admins = ((o["admins"] as? [[String: Any]]) ?? []).compactMap { a in
                guard let pk = a["pk"] as? String else { return nil }
                return ChannelAdmin(pk: pk, from: (a["from"] as? NSNumber)?.int64Value ?? 0, until: (a["until"] as? NSNumber)?.int64Value, name: a["name"] as? String)
            }
            c.protect = o["protect"] as? Bool; c.sign = o["sign"] as? Bool; c.approve = o["approve"] as? Bool
            c.allowDm = o["dm"] as? Bool; c.dmVoice = o["dmVoice"] as? Bool; c.showSubs = o["showSubs"] as? Bool
            c.multiLang = o["multiLang"] as? Bool
            c.staffPk = o["staffPk"] as? String
            if !creator { c.staffSk = unhex(o["staffSk"]).flatMap { $0.count == 32 ? $0 : nil } }
            c.adminLink = (o["permanentLink"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if let pic = (o["picture"] as? String).flatMap({ $0.data(using: .utf8) }).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) {
                c.picture = ChannelEngine.attachment(pic)
            }
            if let end = (o["endsAt"] as? NSNumber)?.int64Value, end > 0 {
                c.endsAt = end
                let mm = (o["maxMembers"] as? NSNumber)?.intValue ?? 0
                c.maxMembers = mm > 0 ? mm : nil
                c.voice = o["roomVoice"] as? Bool ?? true
            }
            if let att = (o["memberAtt"] as? String).flatMap({ $0.data(using: .utf8) }).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) {
                var atts: [String: String] = [:]
                for (g, v) in att { if let x = v as? [String: Any], let a = x["a"] as? String { atts[g] = a + "|" + String((x["j"] as? NSNumber)?.int64Value ?? 0) } }
                if !atts.isEmpty { c.atts = atts }
            }
            if let pq = unhex(o["memberPq"]), let sealed = Sealed.inDefaults(pq) { d.set(sealed, forKey: "coura.channelPq." + id) }
            if creator, let sk = unhex(o["sk"]) {
                let staffSk = unhex(o["staffSk"]) ?? Data()
                let links = ((o["links"] as? [[String: Any]]) ?? []).compactMap { l -> OwnLink? in
                    guard let pk = l["pk"] as? String, let lsk = unhex(l["sk"]) else { return nil }
                    let used = (l["usedBy"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    return OwnLink(inviteSk: lsk, invitePk: pk, kind: l["kind"] as? String ?? "permanent",
                                   expiresAt: (l["expiresAt"] as? NSNumber)?.int64Value ?? 0, closed: l["closed"] as? Bool ?? false,
                                   usedBy: used, createdAt: (l["createdAt"] as? NSNumber)?.int64Value)
                }
                var dmBlocked: [String] = []
                let members = ((o["members"] as? [[String: Any]]) ?? []).compactMap { m -> OwnMember? in
                    guard let pk = m["pk"] as? String, let pq = unhex(m["pq"]) else { return nil }
                    if m["dmBlocked"] as? Bool == true { dmBlocked.append(pk) }
                    let joined = (m["joinedAt"] as? NSNumber)?.int64Value ?? 0
                    return OwnMember(pk: pk, joinedAt: joined, pq: pq, kemCt: Data(), joinTs: joined)
                }
                var own = ChannelOwn(channelSk: sk, staffSk: staffSk, staffPk: o["staffPk"] as? String ?? "", links: links, members: members,
                                     commentsOpen: o["comments"] as? Bool ?? true, approve: o["approve"] as? Bool)
                own.removed = (o["removed"] as? [String: Any])?.compactMapValues { ($0 as? NSNumber)?.int64Value }
                own.dmBlocked = dmBlocked.isEmpty ? nil : dmBlocked
                ChannelCreator.save(id, own)
            }
            ChannelStore.shared.upsert(c)
            restored += 1
        }
        clog("CHANNEL", "restored \(restored) channel(s) from the backup")
        return restored
    }

    // Each round: the backup read back after a recovery; otherwise published again when the channels changed.
    static func tick(account: Account) async {
        let space = account.space
        guard !running.contains(space.id), !Net.blocked, let sk = account.privateKey() else { return }
        running.insert(space.id)
        defer { running.remove(space.id) }
        // Tried again (relays unreachable, backup not there yet) for a day after the recovery.
        let since = space.defaults.double(forKey: restoreKey)
        if since > 0, Date().timeIntervalSince(lastTry[space.id + "|r"] ?? .distantPast) > 60 {
            lastTry[space.id + "|r"] = Date()
            let n = await restore(accountSk: sk)
            if n > 0 || TrustedClock.now - since > 86_400 { space.defaults.removeObject(forKey: restoreKey) }
            if n > 0 { for c in ChannelStore.shared.channels { await ChannelEngine.sync(c.id) } }
            // Nothing published over a backup not read yet.
            if n == 0 && TrustedClock.now - since <= 86_400 { return }
        }
        // At most every 2 minutes, and only when something changed.
        guard Date().timeIntervalSince(lastTry[space.id] ?? .distantPast) > 120 else { return }
        lastTry[space.id] = Date()
        let body = json()
        guard let list = body["channels"] as? [Any], !list.isEmpty || space.defaults.string(forKey: hashKey) != nil else { return }
        // Same content, same digest, from one start to the next (keys in a fixed order).
        let sorted = (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
        let hash = SHA256.hash(data: sorted).map { String(format: "%02x", $0) }.joined()
        guard space.defaults.string(forKey: hashKey) != hash else { return }
        if await publish(accountSk: sk, json: body) { space.defaults.set(hash, forKey: hashKey) }
    }

    // A new ID (Android moveBackup): the channels go under the new key, then the old backup is emptied,
    // so the old recovery code no longer reveals any channel.
    static func move(oldSk: Data, newSk: Data) async {
        guard await publish(accountSk: newSk) else { return }
        _ = await publish(accountSk: oldSk, json: ["channels": [Any]()])
    }
}
