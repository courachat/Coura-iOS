import Foundation

// My messages that could not go out (offline, relays refusing, app closed mid-send), sent again
// on their own, as Android's retryFailedMessages: with their own id and time, so a contact or
// member who got the first attempt keeps a single copy, in its place. Texts (keyed texts and polls
// included); a file keeps its tap to send again. A disappearing message past its end is not sent.
// One pass at a time, at most every 30 s, and only while something can go out.
@MainActor
enum Outbox {
    // Per account: each one's pass runs on its own.
    private static var running = Set<String>()
    private static var lastPass: [String: Date] = [:]
    private static var voiceTriedAt: [String: Date] = [:]

    // Failed, or still "sending" two minutes on (the app was closed mid-send): a text goes in seconds.
    private static func stuck(_ status: String, _ ts: Int64, _ now: Int64) -> Bool {
        status == "error" || (status == "sending" && now - ts > 120_000)
    }

    static func retry(account: Account, chats: ChatStore, groups: GroupStore) {
        let sid = account.space.id
        guard !running.contains(sid), !Net.blocked, Date().timeIntervalSince(lastPass[sid] ?? .distantPast) > 30,
              let myId = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        let now = Int64(TrustedClock.now * 1000)
        let failed = chats.conversations.flatMap { c in
            c.messages.filter { $0.sent && stuck($0.status, $0.ts, now) && $0.file == nil && $0.keyedFileUrl == nil
                && ($0.expiresAt ?? .max) > now }.map { (c.id, $0) }
        }
        let failedGroup = groups.groups.filter { $0.removedMe != true }.flatMap { g in
            g.messages.filter { $0.sent && stuck($0.status, $0.ts, now) && $0.file == nil && ($0.expiresAt ?? .max) > now }.map { (g, $0) }
        }
        // Voice messages too, uploaded again when needed (Android retryFailedMessages "audio"); other
        // files keep their tap.
        let failedVoice = chats.conversations.flatMap { c in
            c.messages.filter { $0.sent && stuck($0.status, $0.ts, now) && $0.file?.isVoice == true && $0.file?.local != nil
                && ($0.expiresAt ?? .max) > now }.map { (c.id, $0) }
        }
        let failedGroupVoice = groups.groups.filter { $0.removedMe != true }.flatMap { g in
            g.messages.filter { $0.sent && stuck($0.status, $0.ts, now) && $0.file?.isVoice == true && $0.file?.local != nil
                && ($0.expiresAt ?? .max) > now }.map { (g.id, $0) }
        }
        // One try per voice message every 10 minutes: a resend still going stays "sending".
        let fresh: (String) -> Bool = { id in
            guard Date().timeIntervalSince(voiceTriedAt[id] ?? .distantPast) > 600 else { return false }
            voiceTriedAt[id] = Date(); return true
        }
        for (peer, m) in failedVoice where fresh(m.id) { retryFile(m, peer: peer, account: account, chats: chats) }
        for (gid, m) in failedGroupVoice where fresh(m.id) { retryFile(m, group: gid, account: account, groups: groups) }
        // A first message published but never confirmed (Android getStuckUnconfirmedFirstMessages):
        // still "sent" two minutes on, to someone with no other confirmed activity (nothing from them,
        // none of mine delivered or seen). Sent again on a fresh session (the one kept here may never
        // have reached them), three tries at most: at once, then 10 min, then 1 h after the previous.
        let gaps: [Int64] = [0, 600_000, 3_600_000]
        let d = account.space.defaults
        let stuckFirst: [(String, ChatStore.Message)] = chats.conversations.filter { !LinkEngine.isLink($0.id) }.flatMap { c -> [(String, ChatStore.Message)] in
            let confirmed = c.messages.contains { m in (!m.sent && m.isSystem != true) || (m.sent && ["delivered", "seen", "read"].contains(m.status)) }
            guard !confirmed else { return [] }
            return c.messages.filter { m in
                guard m.sent, m.status == "sent", now - m.ts > 120_000, m.file == nil, m.keyedFileUrl == nil, (m.expiresAt ?? .max) > now else { return false }
                let t = (d.string(forKey: "coura.stuckTries." + m.id) ?? "").split(separator: "|")
                let count = t.first.flatMap { Int($0) } ?? 0
                let last = t.count > 1 ? Int64(t[1]) ?? 0 : 0
                return count < gaps.count && now - last >= gaps[count]
            }.map { (c.id, $0) }
        }
        for (_, m) in stuckFirst {
            let count = (d.string(forKey: "coura.stuckTries." + m.id) ?? "").split(separator: "|").first.flatMap { Int($0) } ?? 0
            d.set(String(count + 1) + "|" + String(now), forKey: "coura.stuckTries." + m.id)
        }
        let hasPending = !pending.isEmpty
        guard !failed.isEmpty || !failedGroup.isEmpty || !stuckFirst.isEmpty || hasPending else { return }
        running.insert(sid)
        lastPass[sid] = Date()
        let store = account.store
        Task {
            defer { running.remove(sid) }
            await flush(account: account)
            clog("RETRY", "\(failed.count) failed message(s), \(failedGroup.count) in groups")
            for (peer, m) in failed.sorted(by: { $0.1.ts < $1.1.ts }) {
                if Net.blocked { return }
                let ttl = m.expiresAt.map { ($0 - m.ts) / 1000 }
                let keyed = m.keyed
                chats.setStatus("sending", message: m.id, peer: peer)
                do {
                    _ = try await Messenger.sendText(keyed ?? m.text, to: peer, myId: myId, myPubkeyHex: pub, privkey: sk,
                                                     store: store, relays: RelayPool(), messageId: m.id, ts: m.ts,
                                                     replyTo: m.replyTo, ttl: ttl, poll: PollSpec.parse(json: m.poll)?.dict,
                                                     preview: keyed == nil ? m.preview : nil, isKeyed: keyed != nil)
                    chats.setStatus("sent", message: m.id, peer: peer)
                } catch {
                    chats.setStatus("error", message: m.id, peer: peer)
                }
            }
            // Stuck first messages: a new session with the contact, then the same id and time again.
            for peer in Set(stuckFirst.map { $0.0 }) {
                try? SignalLock.run({ try couraLsResetSession(store: store, ns: Publisher.ns, peer: peer) })
                await Messenger.forget(peer)
            }
            for (peer, m) in stuckFirst.sorted(by: { $0.1.ts < $1.1.ts }) {
                if Net.blocked { return }
                let ttl = m.expiresAt.map { ($0 - m.ts) / 1000 }
                _ = try? await Messenger.sendText(m.keyed ?? m.text, to: peer, myId: myId, myPubkeyHex: pub, privkey: sk,
                                                  store: store, relays: RelayPool(), messageId: m.id, ts: m.ts,
                                                  replyTo: m.replyTo, ttl: ttl, poll: PollSpec.parse(json: m.poll)?.dict,
                                                  preview: m.keyed == nil ? m.preview : nil, isKeyed: m.keyed != nil)
            }
            let me = GroupMessenger.Identity(id: myId, pubkeyHex: pub, privkey: sk, store: store)
            for (g, m) in failedGroup.sorted(by: { $0.1.ts < $1.1.ts }) {
                if Net.blocked { return }
                let ttl = m.expiresAt.map { ($0 - m.ts) / 1000 }
                groups.setStatus("sending", message: m.id, group: g.id)
                let ok = await GroupMessenger.sendText(m.text, groupId: g.id, members: g.members, messageId: m.id, ts: m.ts,
                                                       me: me, relays: RelayPool(), replyTo: m.replyTo,
                                                       poll: PollSpec.parse(json: m.poll)?.dict, preview: m.preview, ttl: ttl)
                groups.setStatus(ok ? "sent" : "error", message: m.id, group: g.id)
            }
        }
    }
}

extension Outbox {
    // A failed file message, sent again on a tap (Android "Retry upload"): uploaded again unless the
    // upload already went through, then sent with its own id and time.
    static func retryFile(_ m: ChatStore.Message, peer: String, account: Account, chats: ChatStore) {
        guard var f = m.file, let myId = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        if Net.blocked { Toast.shared.show("Check your internet connection"); return }
        chats.setStatus("sending", message: m.id, peer: peer)
        let store = account.store
        let ttl = m.expiresAt.map { ($0 - m.ts) / 1000 }
        Task {
            if f.url == nil {
                guard let up = await FileSender.upload(f, accountSk: sk, progressId: m.id) else { chats.setStatus("error", message: m.id, peer: peer); return }
                f = up
                chats.setFile(up, message: m.id, peer: peer)
            }
            var fields = f.fields(caption: m.text)
            if f.isVoice { fields["fileSize"] = nil }
            do {
                _ = try await Messenger.sendFile(fields, to: peer, myId: myId, myPubkeyHex: pub, privkey: sk, store: store,
                                                 relays: RelayPool(), messageId: m.id, ts: m.ts, replyTo: m.replyTo, ttl: ttl)
                chats.setStatus("sent", message: m.id, peer: peer)
            } catch { chats.setStatus("error", message: m.id, peer: peer) }
        }
    }

    static func retryFile(_ m: GroupStore.Message, group gid: String, account: Account, groups: GroupStore) {
        guard var f = m.file, let g = groups.group(gid), let myId = account.couraId, let pub = account.pubkeyHex,
              let sk = account.privateKey() else { return }
        if Net.blocked { Toast.shared.show("Check your internet connection"); return }
        groups.setStatus("sending", message: m.id, group: gid)
        let me = GroupMessenger.Identity(id: myId, pubkeyHex: pub, privkey: sk, store: account.store)
        let ttl = m.expiresAt.map { ($0 - m.ts) / 1000 }
        Task {
            if f.url == nil {
                guard let up = await FileSender.upload(f, accountSk: sk, progressId: m.id) else { groups.setStatus("error", message: m.id, group: gid); return }
                f = up
                groups.setFile(up, message: m.id, group: gid)
            }
            let ok = await GroupMessenger.sendFile(f, caption: m.text, groupId: gid, members: g.members, messageId: m.id, ts: m.ts,
                                                   me: me, relays: RelayPool(), ttl: ttl)
            groups.setStatus(ok ? "sent" : "error", message: m.id, group: gid)
        }
    }
}

extension Outbox {
    // Instructions to a contact or member that could not go out (delete for everyone, edit,
    // reaction, pin, vote…), as Android's pending deletions: kept, after a restart too, and sent
    // again at the next pass until they go. Kept a week at most.
    private struct Pending: Codable { let to: String; let text: String; let at: Int64 }
    private static let pendingKey = "coura.outbox.pending"
    private static var pending: [Pending] {
        get { Sealed.fromDefaults(AccountSpace.current.defaults.data(forKey: pendingKey)).flatMap { try? JSONDecoder().decode([Pending].self, from: $0) } ?? [] }
        set { AccountSpace.current.defaults.set((try? JSONEncoder().encode(Array(newValue.suffix(500)))).flatMap { Sealed.inDefaults($0) }, forKey: pendingKey) }
    }

    static func queue(_ text: String, to: String) {
        pending.append(Pending(to: to, text: text, at: Int64(TrustedClock.now * 1000)))
    }

    static func flush(account: Account) async {
        let list = pending
        guard !list.isEmpty, !Net.blocked, let myId = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        let weekAgo = Int64(TrustedClock.now * 1000) - 7 * 24 * 3600 * 1000
        var sent = Set<Int>()
        for (i, p) in list.enumerated() {
            if p.at < weekAgo { sent.insert(i); continue }
            if (try? await Messenger.sendText(p.text, to: p.to, myId: myId, myPubkeyHex: pub, privkey: sk, store: account.store,
                                              relays: RelayPool())) != nil { sent.insert(i) }
        }
        // Re-read: instructions added during this pass stay.
        let done = list.enumerated().filter { sent.contains($0.offset) }.map { $0.element.to + "\u{1}" + $0.element.text + "\u{1}" + String($0.element.at) }
        pending = pending.filter { !done.contains($0.to + "\u{1}" + $0.text + "\u{1}" + String($0.at)) }
    }
}

// Receipts go out a few at a time (Android queues and paces them): after a backlog, hundreds at once
// opened thousands of connections, every relay timed out, and nothing else got through — not even the
// user's own messages or another account's reception.
actor ReceiptGate {
    static let shared = ReceiptGate()
    private let limit = 3
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func enter() async {
        if running < limit { running += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func leave() {
        if waiters.isEmpty { running -= 1 } else { waiters.removeFirst().resume() }
    }
}
