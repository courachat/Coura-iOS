import Foundation

// Conversations and their messages, kept on the phone. For now a JSON file protected by iOS file
// encryption; the encrypted database (SQLCipher, as on Android) replaces it with the rest of the
// storage.
@MainActor
final class ChatStore: ObservableObject {
    struct Message: Codable, Identifiable, Equatable {
        let id: String
        let text: String
        let ts: Int64          // ms
        let sent: Bool
        var status: String     // sending, sent, delivered, error (mine); delivered (theirs)
    }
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
        var inList: Bool { started ?? !messages.isEmpty }
        var isMuted: Bool { muted ?? false }
        var lastTs: Int64 { messages.last?.ts ?? 0 }
        var lastText: String { messages.last.map { ($0.sent ? "You: " : "") + $0.text } ?? "" }
    }

    @Published private(set) var conversations: [Conversation] = []
    private let url: URL

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("chats.json")
        if let data = try? Data(contentsOf: url), let stored = try? JSONDecoder().decode([Conversation].self, from: data) {
            conversations = stored
        }
    }

    var sorted: [Conversation] { conversations.sorted { $0.lastTs > $1.lastTs } }

    func conversation(_ id: String) -> Conversation? { conversations.first { $0.id == id } }

    // False when the message was already there.
    @discardableResult
    func add(_ message: Message, peer: String) -> Bool {
        if let i = conversations.firstIndex(where: { $0.id == peer }) {
            guard !conversations[i].messages.contains(where: { $0.id == message.id }) else { return false }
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
        conversations[i].messages[j].status = status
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
        conversations[i].messages = []
        conversations[i].unread = 0
        save()
    }

    // The conversation leaves the list with its history (Android deleteConversation); a saved
    // contact stays a contact.
    func delete(_ peer: String) {
        guard let i = conversations.firstIndex(where: { $0.id == peer }) else { return }
        if conversations[i].name != peer {
            conversations[i].messages = []
            conversations[i].unread = 0
            conversations[i].started = false
            conversations[i].muted = nil
            conversations[i].pinned = nil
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

    // A saved contact goes back to a bare ID; one with no conversation leaves the phone.
    func deleteContact(_ id: String) {
        guard let i = conversations.firstIndex(where: { $0.id == id }) else { return }
        if conversations[i].inList { conversations[i].name = id } else { conversations.remove(at: i) }
        save()
    }

    func eraseAll() {
        conversations = []
        try? FileManager.default.removeItem(at: url)
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(conversations) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

// Time shown in the list and the bubbles, as Android's formatTimestamp: the time for today, the
// date otherwise.
func formatTimestamp(_ ms: Int64) -> String {
    let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
    let f = DateFormatter()
    if Calendar.current.isDateInToday(date) { f.timeStyle = .short; f.dateStyle = .none }
    else { f.dateStyle = .short; f.timeStyle = .none }
    return f.string(from: date)
}
