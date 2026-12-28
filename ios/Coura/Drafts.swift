import Foundation

// Text left in the writing bar without sending (Android saveDraft): restored when the conversation
// or group reopens, shown "Draft: …" in the list, which it moves up. A forgotten draft is
// sensitive data: cleared after 12 h without change. Kept in this account's own folder (a second
// account has its own).
@MainActor
final class Drafts: ObservableObject {
    // This account's own (AccountSpace).
    static var shared: Drafts { AccountSpace.current.object(Drafts.self) { Drafts() } }
    let space = AccountSpace.current
    struct Entry: Codable { var text: String; var at: Int64 }
    @Published private(set) var all: [String: Entry] = [:]
    private static let maxAge: Int64 = 12 * 3600 * 1000

    private var url: URL {
        space.dir.appendingPathComponent("drafts.json")
    }

    init() {
        if let d = try? Data(contentsOf: url), let m = try? JSONDecoder().decode([String: Entry].self, from: d) { all = m }
        purge()
    }

    func text(_ id: String) -> String { all[id]?.text ?? "" }
    // When the draft was left, for the list's order; nil without one.
    func at(_ id: String) -> Int64? { all[id]?.at }

    // Called when the conversation closes: a blank text removes the draft; the same text keeps its
    // time, so only an actual change moves the conversation up.
    func set(_ text: String, for id: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : text
        if t.isEmpty { guard all[id] != nil else { return }; all[id] = nil }
        else {
            if all[id]?.text == t { return }
            all[id] = Entry(text: t, at: Int64(Date().timeIntervalSince1970 * 1000))
        }
        save()
    }

    func purge() {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let before = all.count
        all = all.filter { now - $0.value.at < Self.maxAge }
        if all.count != before { save() }
    }

    func reset() { all = [:]; try? FileManager.default.removeItem(at: url) }

    private func save() {
        guard let d = try? JSONEncoder().encode(all) else { return }
        try? d.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
