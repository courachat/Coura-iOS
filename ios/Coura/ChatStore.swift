import Foundation

// Conversations and their messages, kept on the phone. For now a JSON file protected by iOS file
// encryption; the encrypted database (SQLCipher, as on Android) replaces it with the rest of the
// storage.
@MainActor
final class ChatStore: ObservableObject {
    struct Reaction: Codable, Equatable { var e: String; var at: Int64 }
    struct Message: Codable, Identifiable, Equatable {
        let id: String
        var text: String
        var ts: Int64          // ms
        let sent: Bool
        var status: String     // sending, sent, delivered, error (mine); delivered (theirs)
        // Changed by its author (Android MessageEntity.editedAt): "edited" before the time.
        var editedAt: Int64? = nil
        // The message this one answers (only its id travels, as on Android).
        var replyTo: String? = nil
        // One reaction per person (reactor id → emoji and its time, the latest wins).
        var reactions: [String: Reaction]? = nil
        // Disappearing message: gone from both phones at this time (ms), as Android deadline.
        var expiresAt: Int64? = nil
        // A neutral line of the conversation ("You pinned a message"), not a bubble.
        var isSystem: Bool? = nil
        // A neutral line that is also the list preview (Android insertLinkSystemMessage: "🔗 Connected",
        // a changed name, a locked chat's missed call). Pins, delays and safety codes never are.
        var inPreview: Bool? = nil
        // A file or a voice message (the text is then its caption).
        var file: Attachment? = nil
        // A poll (PollSpec JSON), shown as its card.
        var poll: String? = nil
        // The link preview the sender made (Android linkPreview*).
        var preview: LinkPreview? = nil
        // A long text still showing its beginning: where the full text is (LongText.Ref JSON).
        var longRef: String? = nil
        // Key mode: the text encrypted with the shared key (base64), shown once the key is typed.
        var keyed: String? = nil
        // A keyed file: where its encrypted file is (the key and name are in "keyed").
        var keyedFileUrl: String? = nil
        // A view-once message opened (by me if received, by the peer if sent).
        var opened: Bool? = nil
        // Where a message its author deleted for everyone was (Chats → Keep a trace): no content.
        var trace: Bool? = nil
        // Received: its sender allows read receipts.
        var allowReceipts: Bool? = nil
    }
    // Pinned for both sides (Android PinnedItemEntity): until when (nil: always).
    struct Pin: Codable, Equatable { var pinned: Bool; var at: Int64; var until: Int64? }
    struct Conversation: Codable, Identifiable, Equatable {
        let id: String         // the peer's COURA ID
        var name: String
        var messages: [Message]
        var unread: Int
        // Optional so the file written by earlier versions still reads.
        var muted: Bool? = nil
        // A conversation once written in stays in the list after its content is cleared; a contact
        // saved without any message does not appear there.
        var started: Bool? = nil
        var pinned: Bool? = nil
        var isPinned: Bool { pinned ?? false }
        // This conversation's own disappearing delay (seconds, ChatPrefs.ttlNever = off); nil follows
        // Settings → Chats (Android ConversationEntity.messageTtl).
        var ttl: Int64? = nil
        var pins: [String: Pin]? = nil
        // Pinned messages still pinned, newest pin first.
        func pinnedIds(now: Int64 = Int64(TrustedClock.now * 1000)) -> [String] {
            (pins ?? [:]).filter { entry in entry.value.pinned && (entry.value.until ?? .max) > now && messages.contains { m in m.id == entry.key } }
                .sorted { $0.value.at > $1.value.at }.map { $0.key }
        }
        var inList: Bool { started ?? !messages.isEmpty }
        var isMuted: Bool { muted ?? false }
        var lastTs: Int64 { messages.last?.ts ?? 0 }
        // Its place and time in the list: a line that is not the preview does not move it (Android ts).
        var listTs: Int64 { max(messages.last { $0.isSystem != true || $0.inPreview == true }?.ts ?? 0, openedAt ?? 0) }
        // When it was opened from "New conversation" before any message (Android upsertConversation
        // ts = now): it shows in the list from then on, at that time.
        var openedAt: Int64? = nil
        // A message as the list shows it (Android buildMessagePreview): a poll's question, a file's
        // type or name, "Message sent/received" for a keyed one, a readable label for a COURA link.
        static func preview(_ m: Message) -> String {
            if m.trace == true { return String(localized: "This message was deleted", bundle: AppLanguage.bundle) }
            if let p = PollSpec.parse(json: m.poll) { return "📊 " + p.question }
            if let f = m.file { return f.preview }
            if m.keyed != nil { return m.sent ? String(localized: "Message sent", bundle: AppLanguage.bundle) : String(localized: "Message received", bundle: AppLanguage.bundle) }
            return linkLabel(m.text) ?? m.text
        }

        // A COURA link as a readable label (Android buildMessagePreview and notifications).
        static func linkLabel(_ text: String) -> String? {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if CouraLink.isType(t, "join") || GroupLinkCard.parts(t) != nil { return String(localized: "COURA group invitation", bundle: AppLanguage.bundle) }
            if CouraLink.isType(t, "call") { return String(localized: "COURA call invitation", bundle: AppLanguage.bundle) }
            if CouraLink.isType(t, "invite") || CouraLink.isType(t, "add") { return String(localized: "Invitation link", bundle: AppLanguage.bundle) }
            return nil
        }

        var lastText: String {
            messages.last { $0.isSystem != true || $0.inPreview == true }.map { m in Self.preview(m) } ?? ""
        }
        // The last message's type, for its icon in the list (Android lastMsgType).
        var lastKind: String? { messages.last { $0.isSystem != true || $0.inPreview == true }.flatMap { m in previewKind(file: m.file, poll: m.poll, trace: m.trace) } }
    }

    @Published private(set) var conversations: [Conversation] = []
    private let url: URL
    // This account's id: its notifications are told what leaves.
    private let spaceId = AccountSpace.current.id
    // My own uploads leave the file servers with their messages (Android onFileUrlDeleted): deleted,
    // cleared, expired or replaced by a trace.
    private func dropRemote(_ msgs: [Message]) {
        let urls = msgs.filter { $0.sent }.compactMap { $0.file?.url }.filter { $0.hasPrefix("https://") }
        guard !urls.isEmpty, let sk = Accounts.shared.session(spaceId).account.privateKey() else { return }
        Task { for u in urls { await FileTransfer.delete(u, accountSk: sk) } }
    }

    init() {
        let dir = AccountSpace.current.dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("chats.json")
        if let data = Sealed.read(url), let stored = try? JSONDecoder().decode([Conversation].self, from: data) {
            conversations = stored
        }
    }

    var sorted: [Conversation] { conversations.sorted { $0.lastTs > $1.lastTs } }

    func conversation(_ id: String) -> Conversation? { conversations.first { $0.id == id } }

    // False when the message was already there.
    @discardableResult
    func add(_ message: Message, peer: String) -> Bool {
        var message = message
        if !message.sent, let ref = LongText.parse(message.text), let json = try? JSONEncoder().encode(ref) {
            message.text = LongText.placeholder(ref)
            message.longRef = String(decoding: json, as: UTF8.self)
            let id = message.id
            Task { @MainActor in LongTexts.shared.resolve(id, tapped: false) }
        }
        if let i = conversations.firstIndex(where: { $0.id == peer }) {
            guard !conversations[i].messages.contains(where: { $0.id == message.id }) else { return false }
            // Strictly after the latest one already here (Android CouraRepository.nextMessageTs):
            // the conversation only grows forward, whichever phone's clock is off.
            if let last = conversations[i].messages.map(\.ts).max(), message.ts <= last { message.ts = last + 1 }
            conversations[i].messages.append(message)
            conversations[i].started = true
            conversations[i].messages.sort { $0.ts < $1.ts }
            if !message.sent { conversations[i].unread += 1 }
        } else {
            conversations.append(Conversation(id: peer, name: peer, messages: [message], unread: message.sent ? 0 : 1, started: true))
        }
        save()
        return true
    }

    func setStatus(_ status: String, message id: String, peer: String) {
        guard let i = conversations.firstIndex(where: { $0.id == peer }),
              let j = conversations[i].messages.firstIndex(where: { $0.id == id }) else { return }
        // One of mine never goes back: "seen" is final, "delivered" only moves on to "seen" (Android
        // MessageDao.updateStatus); a receipt can come before the send itself returns.
        let current = conversations[i].messages[j].status
        if conversations[i].messages[j].sent && (current == "seen" || (current == "delivered" && status != "seen")) { return }
        conversations[i].messages[j].status = status
        save()
    }

    func message(_ id: String, peer: String) -> Message? { conversation(peer)?.messages.first { $0.id == id } }

    // Messages deleted here (for me, or by their author): the history, nothing else.
    // Its link preview, sent after the text by its sender.
    func setPreview(_ p: LinkPreview, message mid: String, peer: String) {
        guard let i = conversations.firstIndex(where: { $0.id == peer }),
              let j = conversations[i].messages.firstIndex(where: { $0.id == mid }), conversations[i].messages[j].preview != p else { return }
        conversations[i].messages[j].preview = p
        save()
    }

    // Deleted by its author, a trace stays in its place (Android replaceWithDeleteTrace).
    func replaceWithTrace(_ id: String, peer: String) {
        guard let i = conversations.firstIndex(where: { $0.id == peer }),
              let j = conversations[i].messages.firstIndex(where: { $0.id == id }) else { return }
        let old = conversations[i].messages[j]
        dropRemote([old]); FileTransfer.dropFiles([old.file])
        conversations[i].messages[j] = Message(id: "deleted-" + id, text: "", ts: old.ts, sent: false, status: "delivered",
                                               expiresAt: old.expiresAt, trace: true)
        save()
        Notifier.shared.forget(peer, ids: [id], space: spaceId)
    }

    func deleteMessages(_ ids: Set<String>, peer: String) {
        guard let i = conversations.firstIndex(where: { $0.id == peer }) else { return }
        dropRemote(conversations[i].messages.filter { ids.contains($0.id) }); FileTransfer.dropFiles(conversations[i].messages.filter { ids.contains($0.id) }.map { $0.file })
        conversations[i].messages.removeAll { ids.contains($0.id) }
        save()
        Notifier.shared.forget(peer, ids: ids, space: spaceId)
    }

    // A new text for a message (mine when I edit it, theirs when its author did). False when it
    // was not newer.
    @discardableResult
    func setLongText(_ id: String, peer: String, text: String) {
        guard let i = conversations.firstIndex(where: { $0.id == peer }),
              let j = conversations[i].messages.firstIndex(where: { $0.id == id }) else { return }
        conversations[i].messages[j].text = text
        conversations[i].messages[j].longRef = nil
        save()
    }

    // poll: the poll's new JSON when a poll is edited. A poll is edited as a poll only, and only while
    // nobody voted (Android applyMessageEdit).
    func applyEdit(_ id: String, peer: String, text: String, at: Int64, poll: String? = nil) -> Bool {
        guard let i = conversations.firstIndex(where: { $0.id == peer }),
              let j = conversations[i].messages.firstIndex(where: { $0.id == id }),
              (conversations[i].messages[j].editedAt ?? 0) < at,
              (poll != nil) == !(conversations[i].messages[j].poll ?? "").isEmpty else { return false }
        if poll != nil && PollStore.shared.votes("c:" + peer, id).contains(where: { !$0.choices.isEmpty || $0.other }) { return false }
        conversations[i].messages[j].text = text
        conversations[i].messages[j].editedAt = at
        if let poll { conversations[i].messages[j].poll = poll }
        save()
        return true
    }

    // A file once downloaded (or sent): its local copy.
    func setPoll(_ json: String, message id: String, peer: String) {
        guard let i = conversations.firstIndex(where: { $0.id == peer }),
              let j = conversations[i].messages.firstIndex(where: { $0.id == id }) else { return }
        conversations[i].messages[j].poll = json
        save()
    }

    func setOpened(_ id: String, peer: String) {
        guard let i = conversations.firstIndex(where: { $0.id == peer }),
              let j = conversations[i].messages.firstIndex(where: { $0.id == id }) else { return }
        conversations[i].messages[j].opened = true
        save()
    }

    func setFile(_ file: Attachment, message id: String, peer: String) {
        guard let i = conversations.firstIndex(where: { $0.id == peer }),
              let j = conversations[i].messages.firstIndex(where: { $0.id == id }) else { return }
        conversations[i].messages[j].file = file
        save()
    }

    // An edit that did not go out: the message as it was.
    func revertEdit(_ original: Message, peer: String) {
        guard let i = conversations.firstIndex(where: { $0.id == peer }),
              let j = conversations[i].messages.firstIndex(where: { $0.id == original.id }) else { return }
        conversations[i].messages[j].text = original.text
        conversations[i].messages[j].editedAt = original.editedAt
        conversations[i].messages[j].poll = original.poll
        save()
    }

    // Pinned or unpinned (only a newer instruction applies). durSec 0: always.
    @discardableResult
    func applyPin(_ id: String, peer: String, pinned: Bool, at: Int64, durSec: Int64) -> Bool {
        guard let i = conversations.firstIndex(where: { $0.id == peer }) else { return false }
        var all = conversations[i].pins ?? [:]
        if let c = all[id], c.at >= at { return false }
        all[id] = Pin(pinned: pinned, at: at, until: pinned && durSec > 0 ? at + durSec * 1000 : nil)
        conversations[i].pins = all
        save()
        return true
    }

    // The delay in force here (its own, else Settings → Chats'), ChatPrefs.ttlNever when off.
    func ttlSetting(_ peer: String) -> Int64 {
        conversation(peer)?.ttl ?? (AccountSpace.current.defaults.object(forKey: ChatPrefs.ttlKey) as? Int64 ?? ChatPrefs.ttlNever)
    }
    // What a new message carries: the delay, or nil when messages do not disappear.
    func effectiveTtl(_ peer: String) -> Int64? {
        let v = ttlSetting(peer)
        return v >= 1 && v < ChatPrefs.ttlNever ? v : nil
    }
    func setTtl(_ ttl: Int64?, peer: String) {
        guard let i = conversations.firstIndex(where: { $0.id == peer }) else { return }
        conversations[i].ttl = ttl
        save()
    }

    // A neutral line at the end of the conversation (never unread; the list preview only when asked).
    func addNotice(_ text: String, peer: String, preview: Bool = false) {
        guard let i = conversations.firstIndex(where: { $0.id == peer }) else { return }
        let ts = max(Int64(TrustedClock.now * 1000), (conversations[i].messages.last?.ts ?? 0) + 1)
        conversations[i].messages.append(Message(id: "sys-" + UUID().uuidString, text: text, ts: ts, sent: false, status: "delivered", isSystem: true, inPreview: preview ? true : nil))
        save()
    }

    // A reaction (empty emoji: taken back). Only a newer one replaces the person's previous one.
    @discardableResult
    func applyReaction(_ id: String, peer: String, reactor: String, emoji: String, at: Int64) -> Bool {
        guard emoji.isEmpty || Reactions.choices.contains(emoji),
              let i = conversations.firstIndex(where: { $0.id == peer }),
              let j = conversations[i].messages.firstIndex(where: { $0.id == id }) else { return false }
        var all = conversations[i].messages[j].reactions ?? [:]
        if let current = all[reactor], current.at >= at { return false }
        all[reactor] = Reaction(e: emoji, at: at)
        conversations[i].messages[j].reactions = all
        save()
        return true
    }

    // Disappearing messages whose time came (Android sweep). True when something went.
    @discardableResult
    func sweepExpired(now: Int64 = Int64(TrustedClock.now * 1000)) -> Bool {
        var changed = false
        for i in conversations.indices where conversations[i].messages.contains(where: { ($0.expiresAt ?? .max) <= now }) {
            let gone = conversations[i].messages.filter { ($0.expiresAt ?? .max) <= now }
            dropRemote(gone); FileTransfer.dropFiles(gone.map { $0.file })
            // Only those still unread come off the badge: the unread ones are the newest received,
            // as many as the counter says (Android deleteExpiredMessages).
            let received = conversations[i].messages.filter { !$0.sent && $0.isSystem != true }
            let unreadIds = Set(received.suffix(max(0, conversations[i].unread)).map { $0.id })
            let goneUnread = gone.filter { unreadIds.contains($0.id) }.count
            // Its place in the list is kept (Android refreshConversationPreview).
            let place = conversations[i].listTs
            conversations[i].unread = max(0, conversations[i].unread - goneUnread)
            conversations[i].messages.removeAll { ($0.expiresAt ?? .max) <= now }
            conversations[i].openedAt = max(conversations[i].openedAt ?? 0, place)
            changed = true
        }
        if changed { save(); Notifier.shared.expire() }
        return changed
    }

    // An ID just checked from "New conversation": its conversation exists from now on, in the list,
    // even before a message (Android triggerLink upsertConversation).
    func openNew(_ id: String) {
        let now = Int64(TrustedClock.now * 1000)
        if let i = conversations.firstIndex(where: { $0.id == id }) {
            if conversations[i].inList { return }
            conversations[i].started = true
            conversations[i].openedAt = now
        } else {
            var c = Conversation(id: id, name: id, messages: [], unread: 0, started: true)
            c.openedAt = now
            conversations.append(c)
        }
        save()
    }

    func markRead(_ peer: String) {
        guard let i = conversations.firstIndex(where: { $0.id == peer }), conversations[i].unread > 0 else { return }
        conversations[i].unread = 0
        save()
    }

    // A saved contact: its conversation takes the nickname, and exists even with no message yet
    // (the Contacts tab and "New conversation" list it).
    func saveContact(id: String, name: String) {
        if let i = conversations.firstIndex(where: { $0.id == id }) {
            conversations[i].name = name
        } else {
            conversations.append(Conversation(id: id, name: name, messages: [], unread: 0))
        }
        save()
    }

    func setMuted(_ muted: Bool, peer: String) {
        guard let i = conversations.firstIndex(where: { $0.id == peer }) else { return }
        conversations[i].muted = muted
        save()
    }

    // The messages go, the conversation stays (Android clearConversation).
    func clear(_ peer: String) {
        guard let i = conversations.firstIndex(where: { $0.id == peer }) else { return }
        dropRemote(conversations[i].messages); FileTransfer.dropFiles(conversations[i].messages.map { $0.file })
        conversations[i].messages = []
        conversations[i].unread = 0
        save()
        Notifier.shared.clear(peer, space: spaceId)
    }

    // The conversation leaves the list with its history (Android deleteConversation); a saved
    // contact stays a contact.
    func delete(_ peer: String) {
        guard let i = conversations.firstIndex(where: { $0.id == peer }) else { return }
        Notifier.shared.clear(peer, space: spaceId)
        FileTransfer.dropFiles(conversations[i].messages.map { $0.file })
        Drafts.shared.set("", for: peer)
        if conversations[i].name != peer {
            conversations[i].messages = []
            conversations[i].unread = 0
            conversations[i].started = false
            conversations[i].openedAt = nil
            conversations[i].muted = nil
            conversations[i].pinned = nil
            // A new conversation later follows Settings → Chats again (Android: the row is deleted).
            conversations[i].ttl = nil
        } else {
            conversations.remove(at: i)
        }
        save()
    }

    func setPinned(_ pinned: Bool, peer: String) {
        guard let i = conversations.firstIndex(where: { $0.id == peer }) else { return }
        conversations[i].pinned = pinned
        save()
    }

    // A link contact: the conversation and its secure session go; a new link is needed to talk again.
    func deleteLinkContact(_ id: String) {
        conversations.removeAll { $0.id == id }
        save()
        LinkEngine.shared.remove(id)
    }

    // A saved contact goes back to a bare ID; one with no conversation leaves the phone.
    func deleteContact(_ id: String) {
        guard let i = conversations.firstIndex(where: { $0.id == id }) else { return }
        if conversations[i].inList { conversations[i].name = id } else { conversations.remove(at: i) }
        save()
    }

    // A backup's conversations in place of these (ConversationBackupIOS.restore).
    func restore(_ list: [Conversation]) { conversations = list; save() }

    func eraseAll() {
        conversations = []
        try? FileManager.default.removeItem(at: url)
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(conversations) else { return }
        try? Sealed.write(data, to: url)
    }
}

// Time shown in the list and the bubbles, as Android's formatTimestamp: the time for today, the
// date otherwise.
// The chats list's time (Android formatTimestamp): under 24 h the time, under 48 h "Yesterday",
// under 7 days the short weekday, then the short date.
func formatTimestamp(_ ms: Int64) -> String {
    guard ms > 0 else { return "" }
    let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
    let diff = TrustedClock.now * 1000 - Double(ms)
    let f = DateFormatter()
    f.locale = AppLanguage.locale
    if diff < 86_400_000 { f.timeStyle = .short; f.dateStyle = .none; return f.string(from: date) }
    if diff < 2 * 86_400_000 { return String(localized: "Yesterday", bundle: AppLanguage.bundle) }
    if diff < 7 * 86_400_000 { f.setLocalizedDateFormatFromTemplate("EEE"); return f.string(from: date).capitalized(with: AppLanguage.locale) }
    f.setLocalizedDateFormatFromTemplate("dM")
    return f.string(from: date)
}

// A message's time in its bubble: always the time (Android DateFormat.getTimeFormat).
func messageTime(_ ms: Int64) -> String {
    let f = DateFormatter()
    f.locale = AppLanguage.locale
    f.timeStyle = .short; f.dateStyle = .none
    return f.string(from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000))
}

// The type icon before a preview in the list (Android ConvListItem): a voice message, a photo, a
// video, an audio file, a file or a poll; nothing for a text or a deleted message.
func previewKind(file: Attachment?, poll: String?, trace: Bool?) -> String? {
    if trace == true { return nil }
    if PollSpec.parse(json: poll) != nil { return "poll" }
    guard let f = file else { return nil }
    switch f.kind {
    case "audio", "image", "video", "audiofile": return f.kind
    default: return "file"
    }
}

// A link contact that gave no name yet shows "Link contact" (Android LinkNames.FALLBACK), never its id.
extension ChatStore.Conversation {
    var shownName: String {
        LinkEngine.isLink(id) && (name == id || name.isEmpty) ? String(localized: "Link contact", bundle: AppLanguage.bundle) : name
    }
}
