import Foundation

// My messages that could not go out (offline, relays refusing, app closed mid-send), sent again
// on their own, as Android's retryFailedMessages: with their own id and time, so a contact or
// member who got the first attempt keeps a single copy, in its place. Texts (keyed texts and polls
// included); a file keeps its tap to send again. A disappearing message past its end is not sent.
// One pass at a time, at most every 30 s, and only while something can go out.
@MainActor
enum Outbox {
    private static var running = false
    private static var lastPass = Date.distantPast

    // Failed, or still "sending" two minutes on (the app was closed mid-send): a text goes in seconds.
    private static func stuck(_ status: String, _ ts: Int64, _ now: Int64) -> Bool {
        status == "error" || (status == "sending" && now - ts > 120_000)
    }

    static func retry(account: Account, chats: ChatStore, groups: GroupStore) {
        guard !running, !Net.blocked, Date().timeIntervalSince(lastPass) > 30,
              let myId = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let failed = chats.conversations.flatMap { c in
            c.messages.filter { $0.sent && stuck($0.status, $0.ts, now) && $0.file == nil && $0.keyedFileUrl == nil
                && ($0.expiresAt ?? .max) > now }.map { (c.id, $0) }
        }
        let failedGroup = groups.groups.filter { $0.removedMe != true }.flatMap { g in
            g.messages.filter { $0.sent && stuck($0.status, $0.ts, now) && $0.file == nil && ($0.expiresAt ?? .max) > now }.map { (g, $0) }
        }
        guard !failed.isEmpty || !failedGroup.isEmpty else { return }
        running = true
        lastPass = Date()
        let store = account.store
        Task {
            defer { running = false }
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
                guard let up = await FileSender.upload(f, accountSk: sk) else { chats.setStatus("error", message: m.id, peer: peer); return }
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
                guard let up = await FileSender.upload(f, accountSk: sk) else { groups.setStatus("error", message: m.id, group: gid); return }
                f = up
                groups.setFile(up, message: m.id, group: gid)
            }
            let ok = await GroupMessenger.sendFile(f, caption: m.text, groupId: gid, members: g.members, messageId: m.id, ts: m.ts,
                                                   me: me, relays: RelayPool(), ttl: ttl)
            groups.setStatus(ok ? "sent" : "error", message: m.id, group: gid)
        }
    }
}
