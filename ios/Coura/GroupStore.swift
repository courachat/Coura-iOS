import Foundation

// Groups and their messages, kept on the phone (Android GroupEntity / GroupMessageEntity). A JSON
// file protected by iOS file encryption, like the chats, until the encrypted database replaces both.
@MainActor
final class GroupStore: ObservableObject {
    struct Message: Codable, Identifiable, Equatable {
        let id: String
        let senderId: String
        var text: String
        var ts: Int64
        let sent: Bool
        var status: String     // sending, sent, error (mine); delivered (theirs)
        var editedAt: Int64? = nil
        var replyTo: String? = nil
        var reactions: [String: ChatStore.Reaction]? = nil
        var poll: String? = nil
        var file: Attachment? = nil
        var preview: LinkPreview? = nil
        // Disappearing message: gone from every phone at this time (ms).
        var expiresAt: Int64? = nil
        // A view-once message opened (by me if received, by a member if sent).
        var opened: Bool? = nil
        // Who its author mentioned with "@Name" ({id, n}; id "*" for everyone).
        var mentions: [[String: String]]? = nil
        // A long text still showing its beginning (LongText.Ref JSON).
        var longRef: String? = nil
        // Where a message its author deleted for everyone was (Chats → Keep a trace): no content.
        var trace: Bool? = nil
        // A neutral line that is not the list preview (Android: pins and delays, never updateLastMessage).
        var noPreview: Bool? = nil
    }
    struct Group: Codable, Identifiable, Equatable {
        let id: String         // "GRP-" + 32 hex
        var name: String
        var adminId: String
        var members: [String]
        var description: String
        var messages: [Message]
        var unread: Int
        var muted: Bool? = nil
        var createdAt: Int64? = nil
        var isMuted: Bool { muted ?? false }
        // Administrators named by the main one (GROUPS.md §1), "only admins send", the group's
        // disappearing delay (seconds, nil = off), and whether an administrator removed me.
        var admins: [String]? = nil
        var onlyAdmins: Bool? = nil
        var ttl: Int64? = nil
        var removedMe: Bool? = nil
        // Added, but their app has not taken the group yet (offline, or it may refuse): "Pending".
        var pending: [String]? = nil
        // The relays its traffic goes to (GROUPS.md §5), the main administrator's choice: empty for
        // the COURA relays. After a move the old ones stay in use for 30 days.
        var relays: [String]? = nil
        var oldRelays: [String]? = nil
        var oldRelaysUntil: Int64? = nil
        func isAdmin(_ id: String) -> Bool { id == adminId || (admins ?? []).contains(id) }
        var pinned: Bool? = nil
        var isPinned: Bool { pinned ?? false }
        var pins: [String: ChatStore.Pin]? = nil
        func pinnedIds(now: Int64 = Int64(TrustedClock.now * 1000)) -> [String] {
            (pins ?? [:]).filter { entry in entry.value.pinned && (entry.value.until ?? .max) > now && messages.contains { m in m.id == entry.key } }
                .sorted { $0.value.at > $1.value.at }.map { $0.key }
        }
        var lastTs: Int64 { messages.last?.ts ?? 0 }
        // Its place and time in the list: a line that is not the preview does not move it (Android ts).
        // Where it stays in the list once its latest messages expired (Android keeps the row's time).
        var keptTs: Int64? = nil
        var listTs: Int64 { max(messages.last { $0.noPreview != true }?.ts ?? 0, keptTs ?? 0) }
    }

    @Published var groups: [Group] = []
    private let url: URL

    // This account's id: its notifications are told what leaves.
    private let spaceId = AccountSpace.current.id
    // My own uploads leave the file servers with their messages (Android onFileUrlDeleted): deleted,
    // cleared, expired or replaced by a trace.
    func dropRemote(_ msgs: [Message]) {
        let urls = msgs.filter { $0.sent }.compactMap { $0.file?.url }.filter { $0.hasPrefix("https://") }
        guard !urls.isEmpty, let sk = Accounts.shared.session(spaceId).account.privateKey() else { return }
        Task { for u in urls { await FileTransfer.delete(u, accountSk: sk) } }
    }

    init() {
        let dir = AccountSpace.current.dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("groups.json")
        if let data = Sealed.read(url), let stored = try? JSONDecoder().decode([Group].self, from: data) {
            groups = stored
        }
    }

    func group(_ id: String) -> Group? { groups.first { $0.id == id } }

    // Where a group's traffic goes (Android CouraInitializer.groupRelayUrls): its relays, the old ones
    // too for 30 days after a move, the COURA relays for an empty list. nil when it is not a group
    // of mine (the one-to-one way then).
    func relayTargets(_ gid: String) -> [String]? {
        guard let g = group(gid), g.removedMe != true else { return nil }
        let now = Int64(TrustedClock.now * 1000)
        var sets = [g.relays ?? []]
        if let old = g.oldRelays, (g.oldRelaysUntil ?? 0) > now, Set(old) != Set(g.relays ?? []) { sets.append(old) }
        let coura = RelaySettings.enabledDefaults.isEmpty ? RelayPool.defaultRelays : RelaySettings.enabledDefaults
        return Array(NSOrderedSet(array: sets.flatMap { $0.isEmpty ? coura : $0 })) as? [String]
    }

    // The relays an administrator's own groups live on: its own active relays once the COURA relays
    // are off, none (the COURA relays) otherwise (Android ownChannelRelays).
    static var ownRelays: [String] {
        RelaySettings.useDefaults ? [] : RelaySettings.custom.filter { $0.active }.map { $0.address }.filter { !RelayPool.unusable.contains($0) }
    }

    // The main administrator moved the group (or announced it): kept, the previous ones for 30 days.
    func setRelays(_ relays: [String], group id: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }), Set(groups[i].relays ?? []) != Set(relays) || groups[i].relays == nil else { return }
        if let old = groups[i].relays, Set(old) != Set(relays) {
            groups[i].oldRelays = old
            groups[i].oldRelaysUntil = Int64(TrustedClock.now * 1000) + 30 * 86_400_000
        }
        groups[i].relays = relays
        save()
    }

    var memberSets: [String: Set<String>] { Dictionary(uniqueKeysWithValues: groups.map { ($0.id, Set($0.members)) }) }

    // Who left a group or was removed from it (Android GroupManager.markOutOfGroup): their messages
    // are refused while they are not members again, not held as if they were about to arrive.
    private static let outKey = "coura.groups.out"
    private func markOut(_ aliases: [String], group id: String) {
        guard !aliases.isEmpty else { return }
        let d = AccountSpace.current.defaults
        var list = d.stringArray(forKey: Self.outKey) ?? []
        for a in aliases where !list.contains(id + "|" + a) { list.append(id + "|" + a) }
        d.set(Array(list.suffix(2000)), forKey: Self.outKey)
    }
    // Per group, the former members who are not members again.
    var outSets: [String: Set<String>] {
        var out: [String: Set<String>] = [:]
        for entry in AccountSpace.current.defaults.stringArray(forKey: Self.outKey) ?? [] {
            let p = entry.split(separator: "|", maxSplits: 1).map(String.init)
            guard p.count == 2, group(p[0])?.members.contains(p[1]) != true else { continue }
            out[p[0], default: []].insert(p[1])
        }
        return out
    }

    func upsert(id: String, name: String, adminId: String, members: [String], description: String) {
        if let i = groups.firstIndex(where: { $0.id == id }) {
            markOut(groups[i].members.filter { !members.contains($0) }, group: id)
            groups[i].name = name
            groups[i].adminId = adminId
            groups[i].members = members
            groups[i].description = description
        } else {
            groups.append(Group(id: id, name: name, adminId: adminId, members: members, description: description,
                                messages: [], unread: 0, createdAt: Int64(TrustedClock.now * 1000)))
        }
        save()
    }

    func add(_ message: Message, group id: String, countsUnread: Bool = true) {
        var message = message
        if !message.sent, let ref = LongText.parse(message.text), let json = try? JSONEncoder().encode(ref) {
            message.text = LongText.placeholder(ref)
            message.longRef = String(decoding: json, as: UTF8.self)
            let mid = message.id
            Task { @MainActor in LongTexts.shared.resolve(mid, tapped: false) }
        }
        guard let i = groups.firstIndex(where: { $0.id == id }),
              !groups[i].messages.contains(where: { $0.id == message.id }) else { return }
        // Strictly after the latest one already here (Android nextGroupMessageTs).
        if let last = groups[i].messages.map(\.ts).max(), message.ts <= last { message.ts = last + 1 }
        groups[i].messages.append(message)
        groups[i].messages.sort { $0.ts < $1.ts }
        if !message.sent && countsUnread { groups[i].unread += 1 }
        save()
    }

    func message(_ mid: String, group id: String) -> Message? { group(id)?.messages.first { $0.id == mid } }

    // Its link preview, sent after the text by its author.
    func setPreview(_ p: LinkPreview, message mid: String, group id: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }),
              let j = groups[i].messages.firstIndex(where: { $0.id == mid }), groups[i].messages[j].preview != p else { return }
        groups[i].messages[j].preview = p
        save()
    }

    // Deleted by its author, a trace stays in its place (Android replaceGroupMessageWithDeleteTrace).
    func replaceWithTrace(_ mid: String, group id: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }),
              let j = groups[i].messages.firstIndex(where: { $0.id == mid }) else { return }
        let old = groups[i].messages[j]
        dropRemote([old]); FileTransfer.dropFiles([old.file])
        groups[i].messages[j] = Message(id: "deleted-" + mid, senderId: old.senderId, text: "", ts: old.ts, sent: false, status: "delivered",
                                        expiresAt: old.expiresAt, trace: true)
        save()
    }

    func deleteMessages(_ ids: Set<String>, group id: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        dropRemote(groups[i].messages.filter { ids.contains($0.id) }); FileTransfer.dropFiles(groups[i].messages.filter { ids.contains($0.id) }.map { $0.file })
        groups[i].messages.removeAll { ids.contains($0.id) }
        save()
        Notifier.shared.forget(id, ids: ids, space: spaceId)
    }

    @discardableResult
    func setLongText(_ mid: String, group id: String, text: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }),
              let j = groups[i].messages.firstIndex(where: { $0.id == mid }) else { return }
        groups[i].messages[j].text = text
        groups[i].messages[j].longRef = nil
        save()
    }

    // poll: as ChatStore.applyEdit (Android applyGroupMessageEdit).
    func applyEdit(_ mid: String, group id: String, text: String, at: Int64, poll: String? = nil) -> Bool {
        guard let i = groups.firstIndex(where: { $0.id == id }),
              let j = groups[i].messages.firstIndex(where: { $0.id == mid }),
              (groups[i].messages[j].editedAt ?? 0) < at,
              (poll != nil) == !(groups[i].messages[j].poll ?? "").isEmpty else { return false }
        if poll != nil && PollStore.shared.votes("g:" + id, mid).contains(where: { !$0.choices.isEmpty || $0.other }) { return false }
        groups[i].messages[j].text = text
        groups[i].messages[j].editedAt = at
        if let poll { groups[i].messages[j].poll = poll }
        save()
        return true
    }

    func revertEdit(_ original: Message, group id: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }),
              let j = groups[i].messages.firstIndex(where: { $0.id == original.id }) else { return }
        groups[i].messages[j].text = original.text
        groups[i].messages[j].editedAt = original.editedAt
        groups[i].messages[j].poll = original.poll
        save()
    }

    @discardableResult
    func applyReaction(_ mid: String, group id: String, reactor: String, emoji: String, at: Int64) -> Bool {
        guard emoji.isEmpty || Reactions.choices.contains(emoji),
              let i = groups.firstIndex(where: { $0.id == id }),
              let j = groups[i].messages.firstIndex(where: { $0.id == mid }) else { return false }
        var all = groups[i].messages[j].reactions ?? [:]
        if let current = all[reactor], current.at >= at { return false }
        all[reactor] = ChatStore.Reaction(e: emoji, at: at)
        groups[i].messages[j].reactions = all
        save()
        return true
    }

    func setStatus(_ status: String, message: String, group id: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }),
              let j = groups[i].messages.firstIndex(where: { $0.id == message }) else { return }
        // One of mine never goes back: "seen" is final, "delivered" only moves on to "seen" (Android
        // MessageDao.updateStatus); a receipt can come before the send itself returns.
        let current = groups[i].messages[j].status
        if groups[i].messages[j].sent && (current == "seen" || (current == "delivered" && status != "seen")) { return }
        groups[i].messages[j].status = status
        save()
    }

    func markRead(_ id: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }), groups[i].unread > 0 else { return }
        groups[i].unread = 0
        save()
    }

    func setMuted(_ muted: Bool, group id: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[i].muted = muted
        save()
    }

    @discardableResult
    func applyPin(_ mid: String, group id: String, pinned: Bool, at: Int64, durSec: Int64) -> Bool {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return false }
        var all = groups[i].pins ?? [:]
        if let c = all[mid], c.at >= at { return false }
        all[mid] = ChatStore.Pin(pinned: pinned, at: at, until: pinned && durSec > 0 ? at + durSec * 1000 : nil)
        groups[i].pins = all
        save()
        return true
    }

    // A neutral line of the group (no sender), never unread. The list preview unless told otherwise
    // (Android insertGroupSystemMessage; a pin or a delay is not: insertGroupPinNotice/TtlNotice).
    func addNotice(_ text: String, group id: String, preview: Bool = true) {
        add(Message(id: "sys-" + UUID().uuidString, senderId: "", text: text, ts: Int64(TrustedClock.now * 1000), sent: false, status: "read",
                    noPreview: preview ? nil : true),
            group: id, countsUnread: false)
    }

    func setInfo(name: String?, description: String?, group id: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        if let name, !name.isEmpty { groups[i].name = name }
        if let description { groups[i].description = description }
        save()
    }

    func setPinned(_ pinned: Bool, group id: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[i].pinned = pinned
        save()
    }

    func clear(_ id: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        dropRemote(groups[i].messages); FileTransfer.dropFiles(groups[i].messages.map { $0.file })
        groups[i].messages = []
        groups[i].unread = 0
        save()
        Notifier.shared.clear(id, space: spaceId)
    }

    // A member left: off the roster (Android handles "group-member-left" the same way).
    func setOpened(_ mid: String, group id: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }), let j = groups[i].messages.firstIndex(where: { $0.id == mid }) else { return }
        groups[i].messages[j].opened = true
        save()
    }

    func setFile(_ file: Attachment, message mid: String, group id: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }), let j = groups[i].messages.firstIndex(where: { $0.id == mid }) else { return }
        groups[i].messages[j].file = file
        save()
    }

    func setPoll(_ json: String, message mid: String, group id: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }), let j = groups[i].messages.firstIndex(where: { $0.id == mid }) else { return }
        groups[i].messages[j].poll = json
        save()
    }

    func setPending(_ ids: [String], _ on: Bool, group id: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        let cur = Set(groups[i].pending ?? [])
        let next = on ? cur.union(ids) : cur.subtracting(ids)
        guard next != cur else { return }
        groups[i].pending = next.isEmpty ? nil : Array(next)
        save()
    }

    func addMembers(_ new: [String], group id: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        for m in new where !groups[i].members.contains(m) { groups[i].members.append(m) }
        save()
    }

    func removeMember(_ member: String, group id: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[i].members.removeAll { $0 == member }
        markOut([member], group: id)
        save()
    }

    // A group left, deleted or destroyed here stays gone: its info, replayed by the relays for days,
    // must not bring it back (Android isGroupLeft). Only asking to join it again clears this.
    private static let goneKey = "coura.groups.gone"
    func isGone(_ id: String) -> Bool { (AccountSpace.current.defaults.stringArray(forKey: Self.goneKey) ?? []).contains(id) }
    func unGone(_ id: String) {
        AccountSpace.current.defaults.set((AccountSpace.current.defaults.stringArray(forKey: Self.goneKey) ?? []).filter { $0 != id }, forKey: Self.goneKey)
    }

    func delete(_ id: String) {
        FileTransfer.dropFiles(groups.first { $0.id == id }?.messages.map { $0.file } ?? [])
        groups.removeAll { $0.id == id }
        Drafts.shared.set("", for: id)
        Notifier.shared.clear(id, space: spaceId)
        var gone = AccountSpace.current.defaults.stringArray(forKey: Self.goneKey) ?? []
        if !gone.contains(id) { gone.append(id); AccountSpace.current.defaults.set(Array(gone.suffix(500)), forKey: Self.goneKey) }
        save()
    }

    func eraseAll() {
        groups = []
        try? FileManager.default.removeItem(at: url)
    }

    func save() {
        guard let data = try? JSONEncoder().encode(groups) else { return }
        try? Sealed.write(data, to: url)
    }
}
