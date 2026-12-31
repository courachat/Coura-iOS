import SwiftUI
import PhotosUI

// Private conversations between a channel's member and its creator (CHANNELS.md §5.8, Android
// ChannelManager sendDmToCreator / replyDm / sendDmFile / editDm / deleteDmForEveryone / pinDm /
// sendDmReceipts and ChannelDmScreens): texts with the message they answer, one file per message
// (voice too), edits within 24 h, deletion for everyone of one's own, pins for both sides, and
// "recv"/"seen" receipts. The same items both ways: "dm", "dm_edit", "dm_delete", "dm_pin", "dm_ack".
@MainActor
enum ChannelDmKit {
    private static func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
    private static func pool(_ c: ChannelRec) -> RelayPool { RelayPool(relays: c.relays.isEmpty ? RelayPool.defaultRelays : Array(c.relays.prefix(5))) }
    static func isCreator(_ id: String) -> Bool { ChannelCreator.own(id) != nil }
    private static var prefs: UserDefaults { AccountSpace.current.defaults }

    // Publishes an item to the other side; its inner id and whether a relay took it, nil when this
    // account cannot write here. member: the member's pseudonym (the creator's side).
    static func publish(_ id: String, member: String, item: [String: Any], t: UInt64) async -> (String, Bool)? {
        guard let c = ChannelStore.shared.channel(id) else { return nil }
        if let o = ChannelCreator.own(id) {
            guard let m = o.members.first(where: { $0.pk == member }),
                  let conv = try? couraChannelMemberConv(ownSk: o.channelSk, otherPkHex: member),
                  let tag = try? couraChannelMemberTag(memberConv: conv, epoch: couraChannelEpoch(timeSecs: t)),
                  let w = try? couraChannelWrap(signingSk: o.channelSk, content: jsonString(item), createdAt: t, publishedAt: t,
                                                convKey: m.pq, tag: tag, expiration: nil, kemCt: nil, staffTagKey: nil, powBits: 0) else { return nil }
            return (w.inner.id, await pool(c).publish(Publisher.eventJson(w.outer)) > 0)
        }
        // Member → creator: wrapped with the pseudonym and the hybrid key, sealed to the channel from
        // a throwaway key, under the week's inbox tag.
        guard c.joinState == "member", c.allowDm != false, let pq = Sealed.fromDefaults(prefs.data(forKey: "coura.channelPq." + id)),
              let key = c.keys.max(by: { $0.g < $1.g }), let ck = try? couraChannelContentKeys(contentKey: key.key),
              let w = try? couraChannelWrap(signingSk: c.memberSk, content: jsonString(item), createdAt: t, publishedAt: t,
                                            convKey: pq, tag: "dm", expiration: nil, kemCt: nil, staffTagKey: nil, powBits: 0) else { return nil }
        let throwaway = couraChannelRandomKeypair()
        let envelope = jsonString(["m": c.memberPk, "w": Publisher.eventJson(w.outer)])
        guard let sealed = try? couraNip44Encrypt(plaintext: envelope, senderPrivkeyHex: hex(throwaway.secret), recipientPubkeyHex: id),
              let ev = try? couraSignEvent(pubkeyHex: throwaway.publicHex, createdAt: t, kind: 1059,
                                           tags: [["h", inboxTag(ck.tagKey, epoch: couraChannelEpoch(timeSecs: t))], ["expiration", String(t + UInt64(ChannelEngine.metaTtl))]],
                                           content: sealed, privkey: throwaway.secret) else { return nil }
        return (w.inner.id, await RelayPool(relays: c.relays.isEmpty ? RelayPool.defaultRelays : c.relays).publish(Publisher.eventJson(ev)) > 0)
    }

    static func inboxTag(_ tagKey: Data, epoch: UInt64) -> String {
        var data = Data("COURA-CHANNEL-INBOX-V1".utf8)
        withUnsafeBytes(of: epoch.bigEndian) { data.append(contentsOf: $0) }
        return HMACHex.of(key: tagKey, data: data)
    }

    // The member's own pseudonym on its side, the conversation's member on the creator's.
    static func myMember(_ id: String) -> String? { ChannelStore.shared.channel(id)?.memberPk }

    // A text (with the message it answers) or one file with its caption: shown at once with its clock,
    // then the sent one, or failed.
    @discardableResult
    static func send(_ id: String, member: String, text: String, file: Attachment? = nil, replyTo: String? = nil, accountSk: Data? = nil) async -> Bool {
        let body = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4000))
        guard !body.isEmpty || file != nil else { return false }
        let creator = isCreator(id)
        let local = "local-" + UUID().uuidString.lowercased()
        var dm = ChannelDm(id: local, text: body, fromCreator: creator, ts: ChannelEngine.now(), status: "sending")
        dm.member = creator ? member : nil
        dm.files = file.map { [$0] }
        dm.replyTo = replyTo
        dm.read = true
        ChannelDms.add(id, dm)
        var item: [String: Any] = ["t": "dm"]
        if !body.isEmpty || file == nil { item["text"] = body }
        if let r = replyTo { item["reply_to"] = r }
        var sentFile = file
        if var f = file {
            guard let sk = accountSk, let up = await FileSender.upload(f, accountSk: sk) else {
                ChannelDms.update(id, local) { $0.status = "failed" }; return false
            }
            f = up; sentFile = up
            item["files"] = [ChannelCreator.fileRef(up)]
        }
        let t = UInt64(ChannelEngine.now())
        guard let r = await publish(id, member: member, item: item, t: t), r.1 else {
            ChannelDms.update(id, local) { $0.status = "failed"; $0.files = sentFile.map { [$0] } }; return false
        }
        ChannelDms.replace(id, local) { d in
            var n = ChannelDm(id: r.0, text: d.text, fromCreator: d.fromCreator, ts: Int64(t), status: "sent", member: d.member)
            n.files = sentFile.map { [$0] }; n.replyTo = d.replyTo; n.read = true
            return n
        }
        return true
    }

    // Edit of one's own text, within 24 h (§5.8).
    static func edit(_ id: String, dm: ChannelDm, text: String) async -> Bool {
        let clean = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4000))
        guard !clean.isEmpty, !dm.id.hasPrefix("local-"), dm.deleted != true, dm.fromCreator == isCreator(id),
              Int64(TrustedClock.now * 1000) - dm.ts * 1000 < Reactions.editWindowMs,
              let member = dm.member ?? myMember(id) else { return false }
        let t = UInt64(max(ChannelEngine.now(), (dm.editedAt ?? dm.ts) + 1))
        guard let r = await publish(id, member: member, item: ["t": "dm_edit", "target": dm.id, "text": clean], t: t), r.1 else { return false }
        ChannelDms.update(id, dm.id) { $0.text = clean; $0.editedAt = Int64(t) }
        return true
    }

    // Gone here; for everyone too when it is mine and was published.
    static func delete(_ id: String, dms: [ChannelDm], forEveryone: Bool) {
        let creator = isCreator(id)
        for d in dms {
            ChannelDms.update(id, d.id) { $0.deleted = true; $0.text = ""; $0.files = nil; $0.trace = nil }
            if let f = d.files?.first?.local { FileTransfer.remove(f) }
            guard forEveryone, d.fromCreator == creator, !d.id.hasPrefix("local-"), ["sent", "delivered", "seen"].contains(d.status),
                  let member = d.member ?? myMember(id) else { continue }
            let item: [String: Any] = ["t": "dm_delete", "target": d.id, "trace": prefs.bool(forKey: "coura.pref.deleteTrace")]
            Task { _ = await publish(id, member: member, item: item, t: UInt64(ChannelEngine.now())) }
        }
    }

    // Either side pins a message for both (Android pinDm); dur in seconds, 0 for always.
    static func pin(_ id: String, member: String, dm: ChannelDm, pinned: Bool, dur: Int64) async -> Bool {
        guard !dm.id.hasPrefix("local-") else { return false }
        let t = UInt64(ChannelEngine.now())
        guard let r = await publish(id, member: member, item: ["t": "dm_pin", "target": dm.id, "pin": pinned, "dur": dur], t: t), r.1 else { return false }
        if applyPin(id, member: member, target: dm.id, pinned: pinned, at: Int64(t) * 1000, dur: dur) && pinned {
            notice(id, member: member, "📌 " + String(localized: "You pinned a message", bundle: AppLanguage.bundle))
        }
        return true
    }

    // Pins of one conversation (message id → pin), as the chats keep theirs.
    private static func pinsKey(_ id: String, _ member: String) -> String { "coura.channelDmPins." + id + "." + member }
    static func pins(_ id: String, member: String) -> [String: ChatStore.Pin] {
        guard let d = prefs.data(forKey: pinsKey(id, member)) else { return [:] }
        return (try? JSONDecoder().decode([String: ChatStore.Pin].self, from: d)) ?? [:]
    }
    static func pinnedIds(_ id: String, member: String) -> [String] {
        let now = Int64(TrustedClock.now * 1000)
        return pins(id, member: member).filter { $0.value.pinned && ($0.value.until ?? .max) > now }.sorted { $0.value.at > $1.value.at }.map(\.key)
    }
    @discardableResult
    private static func applyPin(_ id: String, member: String, target: String, pinned: Bool, at: Int64, dur: Int64) -> Bool {
        var p = pins(id, member: member)
        if let old = p[target], old.at >= at { return false }
        p[target] = ChatStore.Pin(pinned: pinned, at: at, until: pinned && dur > 0 ? at + dur * 1000 : nil)
        if let d = try? JSONEncoder().encode(p) { prefs.set(d, forKey: pinsKey(id, member)) }
        NotificationCenter.default.post(name: .channelDmsChanged, object: id)
        return true
    }

    private static func notice(_ id: String, member: String, _ text: String) {
        var n = ChannelDm(id: "notice-" + UUID().uuidString.lowercased(), text: text, fromCreator: false, ts: ChannelEngine.now(), status: "received")
        n.member = isCreator(id) ? member : nil
        n.isSystem = true; n.read = true; n.ackedRecv = true; n.ackedSeen = true
        ChannelDms.add(id, n)
    }

    // An item from the other side of a conversation (fromCreator: who wrote it). True for a new
    // message, which then gets its receipt.
    @discardableResult
    static func apply(_ id: String, member: String, fromCreator: Bool, innerId: String, createdAt: Int64, item: [String: Any]) -> Bool {
        let t = item["t"] as? String ?? ""
        let creatorSide = isCreator(id)
        func find(_ target: String) -> ChannelDm? {
            ChannelDms.list(id).first { $0.id == target && ($0.member ?? member) == member }
        }
        let target = item["target"] as? String ?? ""
        switch t {
        case "dm":
            guard !ChannelDms.list(id).contains(where: { $0.id == innerId }) else { return false }
            let text = String((item["text"] as? String ?? "").prefix(4000))
            let files = ((item["files"] as? [[String: Any]]) ?? []).compactMap(ChannelEngine.attachment)
            guard !text.isEmpty || !files.isEmpty else { return false }
            var dm = ChannelDm(id: innerId, text: text, fromCreator: fromCreator, ts: createdAt, status: "received")
            dm.member = creatorSide ? member : nil
            dm.files = files.isEmpty ? nil : files
            dm.replyTo = (item["reply_to"] as? String).flatMap { $0.count == 64 ? $0 : nil }
            dm.read = false
            dm.receivedAt = Int64(Date().timeIntervalSince1970 * 1000)
            ChannelDms.add(id, dm)
            if let c = ChannelStore.shared.channel(id) {
                let sender = creatorSide ? channelPseudonym(member, channelId: id) : c.name
                let shown = text.isEmpty ? (files.first.map { Notifier.shared.fileText($0) } ?? "") : text
                Notifier.shared.message(conversation: id, sender: sender, text: shown, muted: c.muted, messageId: innerId)
            }
            return true
        case "dm_edit":
            let text = String((item["text"] as? String ?? "").prefix(4000))
            guard target.count == 64, !text.isEmpty, let dm = find(target), dm.fromCreator == fromCreator, dm.deleted != true,
                  (dm.editedAt ?? 0) < createdAt,
                  (createdAt - dm.ts) * 1000 <= Reactions.editWindowMs + Reactions.editClockMarginMs,
                  createdAt * 1000 <= Int64(TrustedClock.now * 1000) + Reactions.editClockMarginMs,
                  dm.receivedAt.map({ Int64(Date().timeIntervalSince1970 * 1000) - $0 <= Reactions.editWindowMs + Reactions.editClockMarginMs }) ?? true
            else { return false }
            ChannelDms.update(id, target) { $0.text = text; $0.editedAt = createdAt }
        case "dm_delete":
            guard target.count == 64 else { return false }
            guard let dm = find(target) else {
                // Arrived before its message: an empty row, so the message never shows.
                var gone = ChannelDm(id: target, text: "", fromCreator: fromCreator, ts: 0, status: "received")
                gone.member = creatorSide ? member : nil
                gone.deleted = true; gone.read = true; gone.ackedRecv = true; gone.ackedSeen = true
                ChannelDms.add(id, gone)
                return false
            }
            guard dm.fromCreator == fromCreator else { return false }
            if let f = dm.files?.first?.local { FileTransfer.remove(f) }
            let trace = item["trace"] as? Bool == true && prefs.bool(forKey: "coura.pref.deleteTrace")
            ChannelDms.update(id, target) { d in
                d.text = ""; d.files = nil; d.read = true
                if trace { d.trace = true } else { d.deleted = true }
            }
            Notifier.shared.forget(id, ids: [target])
        case "dm_pin":
            guard target.count == 64, find(target) != nil else { return false }
            let pinned = item["pin"] as? Bool ?? true
            let dur = (item["dur"] as? NSNumber)?.int64Value ?? 0
            if applyPin(id, member: member, target: target, pinned: pinned, at: createdAt * 1000, dur: dur) && pinned {
                let who = creatorSide ? channelPseudonym(member, channelId: id) : (ChannelStore.shared.channel(id)?.name ?? "")
                notice(id, member: member, "📌 " + String(localized: "\(who) pinned a message", bundle: AppLanguage.bundle))
            }
        case "dm_ack":
            // The other side's receipt for my messages: ticks only go up; "seen" only while I share mine.
            let seen = prefs.bool(forKey: "coura.pref.readReceipts") ? Set((item["seen"] as? [String]) ?? []) : []
            let all = Set(((item["recv"] as? [String]) ?? []) + ((item["seen"] as? [String]) ?? [])).prefix(400)
            let rank = ["sending": 0, "failed": 0, "sent": 1, "delivered": 2, "seen": 3]
            for mid in all {
                guard let dm = find(mid), dm.fromCreator != fromCreator else { continue }
                let status = seen.contains(mid) ? "seen" : "delivered"
                if (rank[status] ?? 0) > (rank[dm.status] ?? 9) { ChannelDms.update(id, mid) { $0.status = status } }
            }
        default: break
        }
        return false
    }

    // Receipts for what arrived ("recv") and was shown ("seen", if the setting allows it).
    static func sendReceipts(_ id: String, member: String) async {
        let seenAllowed = prefs.bool(forKey: "coura.pref.readReceipts")
        let creatorSide = isCreator(id)
        let theirs = ChannelDms.list(id).filter { d in
            !d.id.hasPrefix("local-") && !d.id.hasPrefix("notice-") && d.isSystem != true && d.deleted != true
                && d.fromCreator != creatorSide && (d.member ?? member) == member && (!creatorSide || d.member == member)
        }
        let recv = theirs.filter { $0.ackedRecv != true }
        let seen = seenAllowed ? theirs.filter { $0.read == true && $0.ackedSeen != true } : []
        guard !recv.isEmpty || !seen.isEmpty else { return }
        var item: [String: Any] = ["t": "dm_ack"]
        if !recv.isEmpty { item["recv"] = recv.map(\.id) }
        if !seen.isEmpty { item["seen"] = seen.map(\.id) }
        guard let r = await publish(id, member: member, item: item, t: UInt64(ChannelEngine.now())), r.1 else { return }
        for d in recv { ChannelDms.update(id, d.id) { $0.ackedRecv = true } }
        for d in seen { ChannelDms.update(id, d.id) { $0.ackedRecv = true; $0.ackedSeen = true } }
    }

    // Shown on screen: read, and their "seen" goes.
    static func markRead(_ id: String, member: String) {
        let creatorSide = isCreator(id)
        for d in ChannelDms.list(id) where d.read != true && d.fromCreator != creatorSide && (d.member ?? member) == member {
            ChannelDms.update(id, d.id) { $0.read = true }
        }
        Task { await sendReceipts(id, member: member) }
    }
}

// One private conversation, on either side (Android ChannelDmScreens' conversation): the messages
// as in the chats, the composer with files and voice (voice for a member only when the creator
// takes it), reply by swiping, selection with copy, edit, pin and delete.
struct ChannelDmChat: View {
    let channelId: String
    let member: String
    var closed = false
    var prefill: String? = nil
    @EnvironmentObject var account: Account
    @ObservedObject private var store = ChannelStore.shared
    @State private var dms: [ChannelDm] = []
    @State private var draft = ""
    @State private var replyTarget: ChannelDm?
    @State private var editTarget: ChannelDm?
    @State private var selected: Set<String> = []
    @State private var deleting = false
    @State private var pinAsk: ChannelDm?
    @State private var viewer: ViewerState?
    @State private var showAttach = false
    @State private var showGallery = false
    @State private var showFiles = false
    @State private var showCamera = false
    // Picked files waiting above the writing field (Android attachedUris).
    @State private var pending: [PendingFile] = []
    @State private var galleryItems: [PhotosPickerItem] = []
    @State private var highlight: String?
    @State private var pinned: [String] = []

    private var creatorSide: Bool { ChannelDmKit.isCreator(channelId) }
    private var channel: ChannelRec? { store.channel(channelId) }
    private var shown: [ChannelDm] { dms.filter { $0.deleted != true } }
    private func mine(_ d: ChannelDm) -> Bool { d.isSystem != true && d.fromCreator == creatorSide }

    var body: some View {
        VStack(spacing: 0) {
            if !selected.isEmpty {
                MessageSelectionBar(count: selected.count, actions: barActions(), onClose: { selected = [] })
            }
            if !pinned.isEmpty {
                PinnedBanner(items: pinned.compactMap { pid in dms.first { $0.id == pid }.map { PinnedEntry(id: pid, text: $0.text, file: $0.text.isEmpty ? $0.files?.first : nil) } }) { pid in
                    highlight = pid
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { if highlight == pid { highlight = nil } }
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        // Nothing yet, creator's side (a member has the pseudonym intro line instead, as Android).
                        if shown.isEmpty && creatorSide {
                            Text("No messages yet.")
                                .font(roboto(14)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity).padding(32).padding(.top, 80)
                        }
                        ForEach(shown) { d in row(d, proxy: proxy).id(d.id) }
                    }
                    .padding(.vertical, 8)
                }
                .onAppear { if let last = shown.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                .onChange(of: shown.count) { _, _ in if let last = shown.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } } }
                .onChange(of: highlight) { _, h in if let h { withAnimation { proxy.scrollTo(h, anchor: .center) } } }
            }
            .background(ChatBackground().ignoresSafeArea())
            if closed {
                Text("Private messages are closed.").font(roboto(13)).foregroundStyle(Palette.textMuted)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(14).background(Palette.bgDark2)
            } else {
                if let r = replyTarget { ReplyComposerBar(author: author(r), preview: preview(r)) { replyTarget = nil } }
                if let t = editTarget { ReplyComposerBar(author: "Edit", preview: t.text) { editTarget = nil; draft = "" } }
                if !pending.isEmpty { AttachmentTray(files: $pending) }
                InputBar(text: $draft, onSend: { editTarget != nil ? submitEdit() : sendText() },
                         onAttach: { showAttach = true }, onCamera: { showCamera = true },
                         onVoice: { data, secs in sendVoice(data, secs) }, disguiseConv: channelId, hasAttachments: !pending.isEmpty,
                         allowVoice: creatorSide || channel?.dmVoice == true)
            }
        }
        .overlay {
            if deleting {
                let picked = dms.filter { selected.contains($0.id) }
                MessageDeleteDialog(allMine: !picked.isEmpty && picked.allSatisfy { mine($0) },
                                    onForMe: { finishDelete(forEveryone: false) },
                                    onForEveryone: { finishDelete(forEveryone: true) },
                                    onCancel: { deleting = false })
            }
            if let p = pinAsk {
                PinDurationDialog(onDismiss: { pinAsk = nil }) { dur in
                    pinAsk = nil
                    Task { if !(await ChannelDmKit.pin(channelId, member: member, dm: p, pinned: true, dur: dur)) { Toast.shared.show("⚠ Unstable connection — try again") } }
                }
            }
            if showAttach {
                AttachSheet(onPick: { id in
                    showAttach = false
                    switch id { case "gallery": showGallery = true; case "files": showFiles = true; case "camera": showCamera = true; default: break }
                }, onClose: { showAttach = false })
            }
        }
        .photosPicker(isPresented: $showGallery, selection: $galleryItems, maxSelectionCount: 10, matching: .any(of: [.images, .videos]))
        .onChange(of: galleryItems) { _, items in
            guard !items.isEmpty else { return }
            galleryItems = []
            Task { for item in items { if let x = await loadPicked(item) { pending.append(PendingFile(data: x.0, name: x.1, mime: x.2)) } } }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if FileLimit.fits(url), let d = try? Data(contentsOf: url) { pending.append(PendingFile(data: d, name: url.lastPathComponent, mime: FileSender.mime(for: url), original: true)) }
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker(onDone: { d, n, m in showCamera = false; pending.append(PendingFile(data: d, name: n, mime: m)) }, onCancel: { showCamera = false }).ignoresSafeArea()
        }
        .fullScreenCover(item: $viewer) { v in
            FileViewer(items: v.items, index: v.index, title: v.title, onClose: { viewer = nil })
        }
        .onReceive(NotificationCenter.default.publisher(for: .channelDmsChanged)) { n in
            if let id = n.object as? String, id == channelId { reload() }
        }
        .onAppear { reload(); if let prefill, draft.isEmpty { draft = prefill } }
    }

    private func reload() {
        dms = ChannelDms.list(channelId).filter { creatorSide ? $0.member == member : true }
        pinned = ChannelDmKit.pinnedIds(channelId, member: member)
        if UIApplication.shared.applicationState == .active, dms.contains(where: { $0.read != true && !mine($0) }) {
            ChannelDmKit.markRead(channelId, member: member)
        }
    }

    private func author(_ d: ChannelDm) -> String {
        if mine(d) { return String(localized: "You", bundle: AppLanguage.bundle) }
        return creatorSide ? channelPseudonym(member, channelId: channelId) : (channel?.name ?? "")
    }

    private func preview(_ d: ChannelDm) -> String {
        if !d.text.isEmpty { return d.text }
        return d.files?.first.map { Notifier.shared.fileText($0) } ?? ""
    }

    private func asMessage(_ d: ChannelDm) -> ChatStore.Message {
        let status: String
        switch d.status {
        case "sending": status = "sending"
        case "failed": status = "error"
        case "received": status = "delivered"
        default: status = d.status
        }
        var m = ChatStore.Message(id: d.id, text: d.text, ts: d.ts * 1000, sent: mine(d), status: status,
                                  editedAt: d.editedAt.map { $0 * 1000 }, replyTo: d.replyTo, file: d.files?.first)
        m.trace = d.trace
        return m
    }

    @ViewBuilder private func row(_ d: ChannelDm, proxy: ScrollViewProxy) -> some View {
        if d.isSystem == true {
            Text(d.text).font(roboto(13, .semibold)).foregroundStyle(.white).multilineTextAlignment(.center)
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(Capsule().fill(Palette.appAccent.opacity(0.25)))
                .padding(.vertical, 4).frame(maxWidth: .infinity)
        } else if d.trace == true {
            DeletedTraceBubble(ts: d.ts * 1000, selected: selected.contains(d.id), selecting: !selected.isEmpty) { toggle(d.id) }
        } else {
            let m = asMessage(d)
            let target = d.replyTo.flatMap { rid in dms.first { $0.id == rid } }
            let isSelected = selected.contains(d.id)
            SwipeToReply(enabled: selected.isEmpty && !closed, onReply: { editTarget = nil; replyTarget = d }) {
                MessageBubble(message: m,
                              quote: d.replyTo == nil ? nil : (target.map(author), target.map(preview) ?? String(localized: "Message unavailable", bundle: AppLanguage.bundle)),
                              onQuoteTap: target == nil || !selected.isEmpty ? nil : {
                                  highlight = target!.id
                                  DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { if highlight == target!.id { highlight = nil } }
                              },
                              pinnedMark: pinned.contains(d.id),
                              onFile: selected.isEmpty ? { open(d) } : nil,
                              myId: creatorSide ? channelId : member, peerFallback: creatorSide ? member : channelId, selected: isSelected)
            }
            .padding(.vertical, 2)
            .background(isSelected ? Palette.accentBlue.opacity(0.2) : highlight == d.id ? Palette.accentBlue.opacity(0.16) : .clear)
            .contentShape(Rectangle())
            .onTapGesture { if !selected.isEmpty { toggle(d.id) } }
            .onLongPressGesture(minimumDuration: 0.4) {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                if selected.isEmpty { selected = [d.id] }
            }
        }
    }

    private func toggle(_ id: String) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    private func barActions() -> [MessageSelectionBar.Action] {
        let picked = dms.filter { selected.contains($0.id) }.sorted { $0.ts < $1.ts }
        var list: [MessageSelectionBar.Action] = [
            .init(id: "copy", label: "Copy", icon: "coura_copy", rank: 1) {
                UIPasteboard.general.string = picked.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n")
                selected = []
            },
            .init(id: "delete", label: "Delete", icon: "ic_delete_trash", rank: 0) { deleting = true },
        ]
        if picked.count == 1, let d = picked.first, d.trace != true {
            let isPinned = pinned.contains(d.id)
            if !d.id.hasPrefix("local-") {
                list.append(.init(id: "pin", label: isPinned ? "Unpin" : "Pin", icon: isPinned ? "coura_pin_filled" : "coura_pin", rank: 3) {
                    selected = []
                    if isPinned { Task { _ = await ChannelDmKit.pin(channelId, member: member, dm: d, pinned: false, dur: 0) } } else { pinAsk = d }
                })
            }
            if mine(d), d.files == nil, !d.text.isEmpty, ["sent", "delivered", "seen"].contains(d.status),
               Int64(TrustedClock.now * 1000) - d.ts * 1000 < Reactions.editWindowMs {
                list.append(.init(id: "edit", label: "Edit", icon: "coura_edit", rank: 4) {
                    selected = []
                    replyTarget = nil
                    editTarget = d
                    draft = d.text
                })
            }
        }
        return list
    }

    private func finishDelete(forEveryone: Bool) {
        let picked = dms.filter { selected.contains($0.id) }
        selected = []
        deleting = false
        ChannelDmKit.delete(channelId, dms: picked, forEveryone: forEveryone)
    }

    private func open(_ d: ChannelDm) {
        guard let f = d.files?.first else { return }
        if let u = f.localURL, FileManager.default.fileExists(atPath: u.path) {
            if f.kind != "audio" { viewer = ViewerState(items: [asMessage(d)], index: 0, title: author(d)) }
            return
        }
        let cid = channelId, did = d.id
        MediaDownloads.shared.fetch(f, message: did) { done in ChannelDms.update(cid, did) { $0.files = [done] } }
    }

    private func sendText() {
        if !pending.isEmpty {
            let files = pending
            pending = []
            for f in files { sendFile(f.data, name: f.name, mime: f.mime, original: f.original) }
            return
        }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        let reply = replyTarget?.id
        replyTarget = nil
        let cid = channelId, m = member
        let sk = account.privateKey()
        Task { if !(await ChannelDmKit.send(cid, member: m, text: text, replyTo: reply, accountSk: sk)) { Toast.shared.show("⚠ Unstable connection — try again") } }
    }

    private func submitEdit() {
        guard let t = editTarget else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        editTarget = nil
        draft = ""
        guard !text.isEmpty, text != t.text else { return }
        let cid = channelId
        Task { if !(await ChannelDmKit.edit(cid, dm: t, text: text)) { Toast.shared.show("⚠ Unstable connection — try again") } }
    }

    private func sendFile(_ data: Data, name: String, mime: String, voiceSeconds: Int? = nil, original: Bool = false) {
        let cid = channelId, m = member
        let caption = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if voiceSeconds == nil && !caption.isEmpty { draft = "" }
        let sk = account.privateKey()
        Task {
            guard let a = await FileSender.prepare(data, name: name, mime: mime, id: UUID().uuidString.lowercased(), voiceSeconds: voiceSeconds, original: original) else {
                Toast.shared.show("Couldn't open the file"); return
            }
            if !(await ChannelDmKit.send(cid, member: m, text: voiceSeconds == nil ? caption : "", file: a, accountSk: sk)) {
                Toast.shared.show("⚠ Unstable connection — try again")
            }
        }
    }

    // A voice message, disguised as chosen for this channel.
    private func sendVoice(_ data: Data, _ secs: Int) {
        let mode = VoiceDisguise.sendMode(channelId)
        guard mode != VoiceDisguise.off else { sendFile(data, name: "voice.aac", mime: "audio/aac", voiceSeconds: secs); return }
        Task.detached {
            let out = VoiceDisguise.apply(data, mode: mode)
            await MainActor.run {
                guard let out else { Toast.shared.show(String(localized: "Couldn't disguise the voice: the message was not sent.", bundle: AppLanguage.bundle)); return }
                sendFile(out, name: "voice.aac", mime: "audio/aac", voiceSeconds: secs)
            }
        }
    }
}
