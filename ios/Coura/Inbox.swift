import Foundation

// Incoming envelopes, opened as the Android app opens them
// (NostrCrypto.unwrapEvent → CouraInitializer.handleIncomingMessage): gift wrap (envelope or
// NIP-44) → seal → rumor, the rumor's author checked against the seal's, the sender's ID checked
// against the seal's key. Then by payload type: one-to-one texts and receipts (Signal session),
// group notices, sender keys (Signal session, then libsignal's group state) and group messages
// (sender key).
@MainActor
final class Inbox: ObservableObject {
    struct Message: Identifiable { let id: String; let from: String; let text: String; let ts: Int64; var replyTo: String? = nil; var ttl: Int64? = nil; var file: Attachment? = nil; var poll: String? = nil; var preview: LinkPreview? = nil; var keyed: String? = nil; var keyedFileUrl: String? = nil }
    // Instructions sent inside the session (CouraInitializer's special messages): "deleted",
    // "edited", "react"; the sender is the authenticated one.
    struct Control { let from: String; let type: String; let body: [String: Any]; let ts: Int64 }
    private(set) var controls: [Control] = []
    func takeControls() -> [Control] { defer { controls = [] }; return controls }

    // A link conversation's results (LinkEngine), handled like everything else here.
    func absorb(_ l: LinkIncoming) {
        messages += l.messages.filter { m in !messages.contains { $0.id == m.id } }
        controls += l.controls
        delivered.formUnion(l.delivered)
        clearedBy += l.cleared
        callSignals += l.callSignals
        previewUpdates += l.previewUpdates
        seen.formUnion(l.seen)
        allowIds.formUnion(l.allowReceipts)
    }
    private(set) var clearedBy: [String] = []
    private(set) var groupUpdates: [(groupId: String, from: String, name: String?, description: String?)] = []
    private(set) var wipeCommands: [Int64] = []
    // Lost sessions (SessionReset): messages that could not be read, and contacts asking for a new one.
    private(set) var unreadable: [(from: String, id: String, ts: Int64)] = []
    private(set) var resetRequests: [String] = []
    func takeSessionEvents() -> (unreadable: [(from: String, id: String, ts: Int64)], requests: [String]) {
        defer { unreadable = []; resetRequests = [] }
        return (unreadable, resetRequests)
    }
    func takeEnvelopeCommands() -> (cleared: [String], groupUpdates: [(groupId: String, from: String, name: String?, description: String?)], wipes: [Int64]) {
        defer { clearedBy = []; groupUpdates = []; wipeCommands = [] }
        return (clearedBy, groupUpdates, wipeCommands)
    }
    struct GroupInvite { let id: String; let name: String; let adminId: String; let members: [String]; let description: String; let from: String; var admins: [String] = []; var relays: [String]? = nil; var ts: Int64 = 0 }
    struct GroupMessage { let id: String; let groupId: String; let senderId: String; let text: String; let ts: Int64; var replyTo: String? = nil; var poll: String? = nil; var file: Attachment? = nil; var preview: LinkPreview? = nil; var expiresAt: Int64? = nil; var mentions: [[String: String]]? = nil }
    // Group instructions from an administrator, checked when applied: settings, deletion, removals.
    private(set) var groupCommands: [(type: String, from: String, payload: [String: Any])] = []
    func takeGroupCommands() -> [(type: String, from: String, payload: [String: Any])] { defer { groupCommands = [] }; return groupCommands }

    @Published private(set) var messages: [Message] = []
    // Messages of mine the peer confirmed receiving (their automatic delivery receipts).
    @Published private(set) var delivered = Set<String>()
    // Messages of mine the peer read (their read receipts, Android isReadReceipt).
    private(set) var seen = Set<String>()
    func takeSeen() -> Set<String> { defer { seen = [] }; return seen }
    // A link preview sent after its text (Android link_preview_update): (sender, message, preview).
    private(set) var previewUpdates: [(from: String, target: String, preview: LinkPreview)] = []
    func takePreviewUpdates() -> [(from: String, target: String, preview: LinkPreview)] { defer { previewUpdates = [] }; return previewUpdates }
    // Received messages whose sender allows read receipts (their "allowReceipts").
    private var allowIds = Set<String>()
    func allowsReceipts(_ id: String) -> Bool { allowIds.contains(id) }
    // Group messages of mine members read: (groupId, messageIds).
    private(set) var groupSeen: [(String, [String])] = []
    func takeGroupSeen() -> [(String, [String])] { defer { groupSeen = [] }; return groupSeen }
    // New since the last take: groups I was added to, and group messages.
    private(set) var groupInvites: [GroupInvite] = []
    private(set) var groupMessages: [GroupMessage] = []
    // Group messages of mine a member confirmed receiving: (groupId, messageId).
    private(set) var groupDelivered: [(String, String)] = []
    // View-once group messages of mine a member opened: (groupId, messageId).
    private(set) var groupOpened: [(String, String)] = []
    func takeGroupOpened() -> [(String, String)] { defer { groupOpened = [] }; return groupOpened }
    // Members who left a group: (groupId, memberId), the member being the authenticated sender.
    private(set) var membersLeft: [(String, String)] = []
    private(set) var membersJoined: [(groupId: String, by: String, member: String)] = []
    func takeMembersJoined() -> [(groupId: String, by: String, member: String)] { defer { membersJoined = [] }; return membersJoined }
    private(set) var callSignals: [(from: String, payload: [String: Any])] = []
    // Profile photos of contacts ("PROFILE_PHOTO:…") and group photos from their administrator.
    private(set) var photos: [(from: String, text: String, ts: Int64)] = []
    private(set) var groupPhotos: [(groupId: String, from: String, text: String, ts: Int64)] = []
    func takePhotos() -> (contacts: [(from: String, text: String, ts: Int64)], groups: [(groupId: String, from: String, text: String, ts: Int64)]) {
        defer { photos = []; groupPhotos = [] }
        return (photos, groupPhotos)
    }
    func takeCallSignals() -> [(from: String, payload: [String: Any])] { defer { callSignals = [] }; return callSignals }
    func takeMembersLeft() -> [(String, String)] { defer { membersLeft = [] }; return membersLeft }
    // Wraps already opened: a Signal message can be decrypted only once.
    private var handled = Set<String>()
    // Kept across starts (Android's persisted unwrap cache): each start reads the last days again,
    // and every old envelope was handled again — receipts, answers and requests sent anew each time.
    // Group envelopes are left out: a group message may wait for its sender key, and is read again.
    // Saved one round later, once what they brought is in the conversations.
    private static let handledKey = "coura.inboxHandled"
    private static let caughtUpKey = "coura.inboxCaughtUp"
    // Group keys that could not be opened, already reported (see "group_skdm").
    private var skdmReported = Set<String>()
    private static let backdateMargin = 2 * 24 * 3600 + 3600
    private var handledLoaded = false
    private var handledOrder: [String] = []
    private var toKeep: [String] = []
    private func loadHandled() {
        guard !handledLoaded else { return }
        handledLoaded = true
        handledOrder = AccountSpace.current.defaults.stringArray(forKey: Self.handledKey) ?? []
        handled.formUnion(handledOrder)
    }
    private func keepHandled() {
        guard !toKeep.isEmpty else { return }
        handledOrder = Array((handledOrder + toKeep).suffix(6000))
        toKeep = []
        AccountSpace.current.defaults.set(handledOrder, forKey: Self.handledKey)
    }
    // Group messages that arrived before their sender's key (Android parks them the same way):
    // tried again after each new key.
    private var parked: [(groupId: String, sender: String, body: Data, id: String, ts: Int64)] = []
    // Group messages from someone not in the roster here yet (see "group_message").
    private var held: [(groupId: String, sender: String, body: Data, id: String, ts: Int64)] = []

    // Members of the groups known on this phone, set before each refresh: a known group only takes
    // keys and messages from its members (GroupManager.handleIncomingSkdm).
    var groupMembers: [String: Set<String>] = [:]
    // Blocked contacts, set before each refresh too.
    var blocked: Set<String> = []
    // Former members of each group (left or removed, not back since): their messages are refused.
    var groupOut: [String: Set<String>] = [:]
    private func allowed(_ gid: String, _ sender: String) -> Bool { groupMembers[gid].map { $0.contains(sender) } ?? true }

    // Group messages waiting for their sender key: which group, which sender (GroupRecovery asks).
    func parkedKeys() -> [(String, String)] {
        var seen = Set<String>()
        return parked.compactMap { seen.insert($0.groupId + "|" + $0.sender).inserted ? ($0.groupId, $0.sender) : nil }
    }

    func takeGroupInvites() -> [GroupInvite] { defer { groupInvites = [] }; return groupInvites }
    func takeGroupDelivered() -> [(String, String)] { defer { groupDelivered = [] }; return groupDelivered }
    func takeGroupMessages() -> [GroupMessage] { defer { groupMessages = [] }; return groupMessages }

    // Reads the gift wraps addressed to this account and opens the new ones. Gift wraps carry a
    // time shifted up to 48 h into the past, so the window starts further back.
    // extra: the relays only some group uses (GROUPS.md §5), read too.
    func refresh(myId: String, myPubkeyHex: String, privkey: Data, store: FileKeyValueStore, relays: RelayPool, extra: RelayPool? = nil) async {
        loadHandled()
        keepHandled()
        // From the saved catch-up point, 30 days back at most (Android NostrMessageManager): a phone
        // off for days still finds what came meanwhile. Envelopes are backdated up to 48 h (NIP-59),
        // so the point is read with that margin.
        let started = Int(TrustedClock.now)
        let floor = started - 30 * 24 * 3600
        let saved = AccountSpace.current.defaults.object(forKey: Self.caughtUpKey) as? Int
        let since = max(floor, (saved ?? floor) - Self.backdateMargin)
        var events: [[String: Any]] = []
        var answered = false
        var until: Int? = nil
        // A relay answers 500 events at most, newest first: older pages asked while one comes full.
        for _ in 0..<8 {
            var filter: [String: Any] = ["kinds": [Publisher.kindMessage], "#p": [myPubkeyHex], "since": since, "limit": 500]
            if let until { filter["until"] = until }
            var page = await relays.queryAnswered(filter, timeout: 6)
            if let extra {
                let more = await extra.queryAnswered(filter, timeout: 6)
                page = (page.events + more.events, page.answered || more.answered)
            }
            answered = answered || page.answered
            let known = Set(events.compactMap { $0["id"] as? String })
            events += page.events.filter { ($0["id"] as? String).map { !known.contains($0) } ?? false }
            guard page.events.count >= 500, let oldest = page.events.compactMap({ $0["created_at"] as? Int }).min(), oldest > since else { break }
            until = oldest
        }
        defer {
            // Moved on only once a relay answered, and never past a group message still waiting
            // (for its sender's key or roster entry), which must be read again after a restart.
            if answered {
                let pending = (parked + held).map { Int($0.ts / 1000) }.min()
                AccountSpace.current.defaults.set(min(started, pending ?? started), forKey: Self.caughtUpKey)
            }
        }
        // Oldest first: a sender key comes before the messages it opens.
        let sorted = events.sorted { ($0["created_at"] as? Int ?? 0) < ($1["created_at"] as? Int ?? 0) }
        var newKeys = false
        var fresh = 0, unopened = 0
        defer {
            // Per account (first characters of its space): what was read, what was new, what could not be opened.
            if fresh > 0 { clog("INBOX", "\(AccountSpace.current.id.prefix(4)): \(events.count) read, \(fresh) new, \(unopened) unopened") }
        }
        for e in sorted {
            guard let id = e["id"] as? String, !handled.contains(id) else { continue }
            handled.insert(id)
            fresh += 1
            guard let env = Inbox.open(e, privkey: privkey) else { toKeep.append(id); unopened += 1; continue }
            if env.payload["groupId"] == nil && !((env.payload["type"] as? String) ?? "").hasPrefix("group") { toKeep.append(id) }
            // Blocked contact: everything from them is ignored, before any routing.
            if blocked.contains(env.from) { continue }
            // My own messages are ignored, except the remote destruction command, which this
            // account sends to itself (Android handleIncomingMessage).
            if env.from.caseInsensitiveCompare(myId) == .orderedSame, env.payload["type"] as? String != "remote_wipe_command" { continue }
            let ts = (env.payload["ts"] as? NSNumber)?.int64Value ?? 0
            switch env.payload["type"] as? String {
            case "message":
                // The id the sender gave the message (receipts answer with it).
                let msgId = env.payload["id"] as? String ?? id
                // Allowed unless the sender says otherwise (Android: permissive default when missing).
                if env.payload["allowReceipts"] as? Bool != false { allowIds.insert(msgId) }
                guard var text = Inbox.signalDecrypt(env.payload, from: env.from, myId: myId, store: store) else {
                    clog("INBOX", "\(AccountSpace.current.id.prefix(4)): a message not decrypted (\((env.payload["encrypted"] as? String).map { String($0.prefix(7)) } ?? "none"))")
                    if (env.payload["encrypted"] as? String)?.hasPrefix("SIG3.") == true { unreadable.append((env.from, msgId, ts)) }
                    continue
                }
                SessionReset.markRead(msgId, space: AccountSpace.current)
                if (env.payload["encrypted"] as? String)?.hasPrefix("SIG3.3.") == true { SessionReset.noteSetup(env.from, space: AccountSpace.current) }
                // A group invitation sent privately ("GROUP_INVITE::id::name::link", Android when a
                // member refused to be added): kept as "id::name::link", shown as its card.
                if text.hasPrefix("GROUP_INVITE::") { text = String(text.dropFirst("GROUP_INVITE::".count)) }
                // Control texts Android sends inside the session are not messages: receipts (JSON),
                // profile and group photo notices, group invites (CouraInitializer.handleIncomingMessage).
                if text.hasPrefix("PROFILE_PHOTO:") { photos.append((env.from, text, ts)); continue }
                if text.hasPrefix("GRP_PHOTO:") { continue }
                if let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
                    if obj["isDeliveryReceipt"] as? Bool == true {
                        if let mid = obj["messageId"] as? String { delivered.insert(mid) }
                        continue
                    }
                    if obj["isViewOnceOpenedReceipt"] as? Bool == true {
                        controls.append(Control(from: env.from, type: "viewOnceOpened", body: obj, ts: ts)); continue
                    }
                    if obj["isReadReceipt"] != nil {
                        if let ids = obj["messageIds"] as? [String] { seen.formUnion(ids) }
                        continue
                    }
                    if let type = obj["type"] as? String, ["deleted", "edited", "react", "pin", "poll_vote", "poll_close", "group_react", "group_msg_edited", "group_msg_deleted", "group_clear_discussion", "group_pin", "group_poll_vote", "group_poll_close"].contains(type) {
                        controls.append(Control(from: env.from, type: type, body: obj, ts: ts))
                        continue
                    }
                    // A file or a voice message: its fields travel inside the session (Android
                    // sendFileMessage / sendVoiceFileMessage), the file itself on a file server.
                    if env.payload["hasFile"] as? Bool == true || obj["hasFile"] as? Bool == true {
                        messages.append(Message(id: msgId, from: env.from, text: obj["caption"] as? String ?? "", ts: ts,
                                                replyTo: env.payload["replyTo"] as? String,
                                                ttl: (env.payload["ttl"] as? NSNumber)?.int64Value, file: Attachment.from(obj)))
                        continue
                    }
                }
                // Key mode: the text is the shared-key ciphertext, never decrypted here.
                // A keyed file: the descriptor is shared-key encrypted, the file's address beside it.
                if env.payload["keyedFile"] as? Bool == true {
                    messages.append(Message(id: msgId, from: env.from, text: "", ts: ts, replyTo: env.payload["replyTo"] as? String,
                                            ttl: (env.payload["ttl"] as? NSNumber)?.int64Value, keyed: text,
                                            keyedFileUrl: env.payload["keyedFileUrl"] as? String ?? ""))
                    continue
                }
                if env.payload["isKeyedText"] as? Bool == true {
                    messages.append(Message(id: msgId, from: env.from, text: "", ts: ts, replyTo: env.payload["replyTo"] as? String,
                                            ttl: (env.payload["ttl"] as? NSNumber)?.int64Value, keyed: text))
                    continue
                }
                messages.append(Message(id: msgId, from: env.from, text: text, ts: ts, replyTo: env.payload["replyTo"] as? String,
                                        ttl: (env.payload["ttl"] as? NSNumber)?.int64Value,
                                        poll: PollSpec.parse(env.payload["poll"] as? [String: Any])?.json,
                                        preview: LinkPreview.from(env.payload)))
            case "group_created":
                guard let gid = env.payload["groupId"] as? String, let name = env.payload["groupName"] as? String,
                      let members = env.payload["members"] as? [String], members.contains(myId) else { continue }
                groupInvites.append(GroupInvite(id: gid, name: name, adminId: env.payload["adminId"] as? String ?? env.from,
                                                members: members, description: String((env.payload["description"] as? String ?? "").prefix(200)),
                                                from: env.from, admins: env.payload["admins"] as? [String] ?? [],
                                                relays: env.payload["relays"] as? [String], ts: ts))
            case "group_skdm":
                // Group keys travel over the 1-to-1 session: one that cannot be opened is the same
                // lost session as an unreadable message (Android requestSessionReset).
                guard let text = Inbox.signalDecrypt(env.payload, from: env.from, myId: myId, store: store) else {
                    // Read again every round (group envelopes are not kept as handled): reported once.
                    if (env.payload["encrypted"] as? String)?.hasPrefix("SIG3.") == true, skdmReported.insert(id).inserted {
                        unreadable.append((env.from, env.payload["id"] as? String ?? id, ts))
                    }
                    continue
                }
                guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                      let gid = obj["groupId"] as? String, let dist = (obj["dist"] as? String).flatMap({ Data(base64Encoded: $0) })
                else { continue }
                guard allowed(gid, env.from) else { continue }
                if (try? SignalLock.run({ try couraLsGroupProcessDistribution(store: store, ns: Publisher.ns, groupId: gid, sender: env.from, skdm: dist) })) != nil {
                    newKeys = true
                }
            // A group photo: a plain system notice (nokey), applied only from the administrator.
            case "group_message" where env.payload["grpSystem"] as? Bool == true:
                if env.payload["grpEvent"] as? String == "group_photo", let gid = env.payload["groupId"] as? String,
                   let text = env.payload["encrypted"] as? String, !text.isEmpty {
                    groupPhotos.append((gid, env.from, text, ts))
                }
            case "group_message":
                // The sender is the envelope's authenticated author, never a claimed field.
                guard let gid = env.payload["groupId"] as? String,
                      let body = (env.payload["msg"] as? String).flatMap({ Data(base64Encoded: $0) }) else { continue }
                let mid = env.payload["id"] as? String ?? id
                // Only members post (the group id is in invite links). Someone just added, whose
                // arrival is not in the roster here yet, is held rather than dropped and read as soon
                // as they are (Android bufferPendingGroupMessage / releaseParkedFrom).
                // Someone who left or was removed: refused, not held (Android isOutOfGroup).
                if groupOut[gid]?.contains(env.from) == true { continue }
                guard allowed(gid, env.from) else {
                    if held.filter({ $0.sender == env.from }).count < 200 { held.append((gid, env.from, body, mid, ts)) }
                    continue
                }
                if !openGroupMessage(gid: gid, sender: env.from, body: body, id: mid, ts: ts, store: store) {
                    parked.append((gid, env.from, body, mid, ts))
                }
            // Cleared for everyone by the peer: only our conversation with them.
            case "link_preview_update", "group_link_preview_update":
                if let t = env.payload["targetMsgId"] as? String, !t.isEmpty, let p = LinkPreview.from(env.payload) {
                    previewUpdates.append((env.from, t, p))
                }
            case "clear_conv":
                clearedBy.append(env.from)
            // A group name or description changed (administrators only, checked on apply).
            case "group_updated":
                if let gid = env.payload["groupId"] as? String {
                    groupUpdates.append((gid, env.from, env.payload["name"] as? String, env.payload["description"] as? String))
                }
            // Remote destruction: only from this account itself (whoever holds its recovery code).
            // A contact could not read my messages and asks for a new session (SessionReset).
            case SessionReset.type where (env.payload["to"] as? String)?.caseInsensitiveCompare(myId) == .orderedSame:
                resetRequests.append(env.from)
            case "remote_wipe_command" where env.from == myId:
                // A recovery spares the phone it was made on.
                if let spare = env.payload["excludeDeviceId"] as? String, spare == DeviceId.current { continue }
                wipeCommands.append((env.payload["ts"] as? NSNumber)?.int64Value ?? 0)
            // Call signaling (Android CallSignalManager / CallLinkManager): handled by the call engine.
            case "call-offer", "call-answer", "ice-candidate", "call-end", "call-reject", "call-timeout",
                 "call-link-request", "call-link-approved", "call-link-denied", "call-link-cancel",
                 "group-call-join", "group-offer", "group-answer", "group-ice-candidate", "group-call-leave":
                callSignals.append((env.from, env.payload))
            // This conversation's disappearing delay, chosen by the peer.
            case "conversation-ttl-update":
                controls.append(Control(from: env.from, type: "conversation-ttl-update", body: env.payload, ts: ts))
            case "group-settings-update", "group-deleted", "group-kicked", "group-member-removed",
                 "group-join-request", "group-join-approved", "group-join-denied", "group-join-cancel",
                 "group-sk-request", "group-info-request", "group-not-member", "group-add-rejected", "group-accepted", "group-cleared",
                 "group-left-rejected":
                groupCommands.append((env.payload["type"] as? String ?? "", env.from, env.payload))
            case "group-member-left":
                if let gid = env.payload["groupId"] as? String { membersLeft.append((gid, env.from)) }
            default:
                continue
            }
        }
        // Held messages whose sender is in the roster now; the others kept for 30 days at most.
        if !held.isEmpty {
            let waiting = held
            held = []
            for h in waiting {
                guard allowed(h.groupId, h.sender) else {
                    if Int64(TrustedClock.now * 1000) - h.ts < 30 * 86_400_000 { held.append(h) }
                    continue
                }
                if !openGroupMessage(gid: h.groupId, sender: h.sender, body: h.body, id: h.id, ts: h.ts, store: store) { parked.append(h) }
            }
        }
        if newKeys && !parked.isEmpty {
            let waiting = parked
            parked = []
            for p in waiting where !openGroupMessage(gid: p.groupId, sender: p.sender, body: p.body, id: p.id, ts: p.ts, store: store) {
                parked.append(p)
            }
        }
        messages.sort { $0.ts < $1.ts }
    }

    // Opens a group message with its sender's key. False when the key is not here yet.
    private func openGroupMessage(gid: String, sender: String, body: Data, id: String, ts: Int64, store: FileKeyValueStore) -> Bool {
        guard let plain = try? SignalLock.run({ try couraLsGroupDecrypt(store: store, ns: Publisher.ns, groupId: gid, sender: sender, body: body) }) else {
            return false
        }
        guard let inner = try? JSONSerialization.jsonObject(with: plain) as? [String: Any] else { return true }
        if inner["isDeliveryReceipt"] as? Bool == true, let mid = inner["messageId"] as? String {
            groupDelivered.append((gid, mid))
            return true
        }
        // Receipts and member notices are not texts.
        if inner["isMemberJoined"] as? Bool == true, let member = inner["memberId"] as? String {
            membersJoined.append((gid, sender, member))
            return true
        }
        if inner["isViewOnceOpenedReceipt"] as? Bool == true, let mid = inner["messageId"] as? String {
            groupOpened.append((gid, mid)); return true
        }
        if inner["isReadReceipt"] as? Bool == true, let ids = inner["messageIds"] as? [String] {
            groupSeen.append((gid, ids)); return true
        }
        if inner["isDeliveryReceipt"] != nil || inner["isReadReceipt"] != nil || inner["isViewOnceOpenedReceipt"] != nil
            || inner["isMemberJoined"] != nil { return true }
        // A file or a voice message: CFV1 like one-to-one, its key as "fileEncKey" (GroupManager).
        if inner["hasFile"] as? Bool == true || inner["isVoice"] as? Bool == true {
            var o = inner
            if o["fileKey"] == nil { o["fileKey"] = inner["fileEncKey"] }
            if inner["isVoice"] as? Bool == true { o["fileName"] = o["fileName"] ?? "voice.aac"; o["fileType"] = o["fileType"] ?? "audio/aac" }
            groupMessages.append(GroupMessage(id: id, groupId: gid, senderId: sender, text: inner["caption"] as? String ?? "", ts: ts,
                                              replyTo: inner["replyTo"] as? String, file: Attachment.from(o, group: true), expiresAt: Self.deadline(inner, ts: ts)))
            return true
        }
        if let text = inner["text"] as? String {
            groupMessages.append(GroupMessage(id: id, groupId: gid, senderId: sender, text: text, ts: ts, replyTo: inner["replyTo"] as? String,
                                              poll: PollSpec.parse(inner["poll"] as? [String: Any])?.json, preview: LinkPreview.from(inner),
                                              expiresAt: Self.deadline(inner, ts: ts),
                                              mentions: (inner["mentions"] as? [[String: Any]]).map { list in
                                                  list.compactMap { o in (o["id"] as? String).flatMap { $0.isEmpty ? nil : ["id": $0, "n": String((o["n"] as? String ?? "").prefix(100))] } }
                                              }))
        }
        return true
    }

    struct Envelope { let from: String; let payload: [String: Any] }

    // A disappearing group message's end: its "deadline", else its time plus its delay.
    nonisolated static func deadline(_ inner: [String: Any], ts: Int64) -> Int64? {
        if let d = (inner["deadline"] as? NSNumber)?.int64Value, d > 0 { return d }
        if let t = (inner["ttl"] as? NSNumber)?.int64Value, t > 0, t < ChatPrefs.ttlNever { return ts + t * 1000 }
        return nil
    }

    nonisolated static func open(_ e: [String: Any], privkey: Data) -> Envelope? {
        guard let wrapPub = e["pubkey"] as? String, let wrapContent = e["content"] as? String,
              let sealText = try? couraEnvelopeDecrypt(content: wrapContent, recipientSk: privkey, senderPubkeyHex: wrapPub),
              let seal = try? JSONSerialization.jsonObject(with: Data(sealText.utf8)) as? [String: Any],
              let sealPub = seal["pubkey"] as? String, let sealContent = seal["content"] as? String,
              let rumorText = try? couraNip44Decrypt(ciphertextB64: sealContent, recipientPrivkeyHex: hex(privkey), senderPubkeyHex: sealPub),
              let rumor = try? JSONSerialization.jsonObject(with: Data(rumorText.utf8)) as? [String: Any],
              (rumor["pubkey"] as? String ?? sealPub) == sealPub,
              let payloadText = rumor["content"] as? String,
              let payload = try? JSONSerialization.jsonObject(with: Data(payloadText.utf8)) as? [String: Any],
              let from = payload["from"] as? String
        else { return nil }
        // Only the seal's key is authenticated: the claimed sender ID must derive from it.
        guard let sealBytes = Data(hexString: sealPub),
              let derived = try? couraGenerateCouraId(pubkeyXOnly: sealBytes),
              derived.caseInsensitiveCompare(from) == .orderedSame else { return nil }
        return Envelope(from: from, payload: payload)
    }

    // "encrypted": "SIG3.<3|1>.<base64>", 3 carrying the session setup.
    nonisolated static func signalDecrypt(_ payload: [String: Any], from: String, myId: String, store: FileKeyValueStore) -> String? {
        guard let encrypted = payload["encrypted"] as? String else { return nil }
        let parts = encrypted.split(separator: ".", maxSplits: 2).map(String.init)
        guard parts.count == 3, parts[0] == "SIG3", let type = Int(parts[1]), type == 3 || type == 1,
              let body = Data(base64Encoded: parts[2]) else { return nil }
        let plain: Data
        do {
            plain = try SignalLock.run({ try couraLsDecrypt(store: store, ns: Publisher.ns, local: myId, peer: from, prekey: type == 3, body: body) })
        } catch {
            // Why a session setup failed (a key not found here, an identity not trusted…): one line.
            if type == 3 { clog("SIGNAL", "session setup not opened: \(error)") }
            return nil
        }
        if type == 3 { SafetyPin.check(from, store: store) }
        return String(data: plain, encoding: .utf8)
    }
}
