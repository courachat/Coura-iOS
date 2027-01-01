import SwiftUI

// Text messages too large for the relays (Android LongText): a COURA text grows about 2.5x once
// wrapped, and several default relays reject events over 64 KB. Past 15 KB the text is encrypted
// and uploaded like a file, and the message carries only a marker: the file reference plus the
// beginning of the text, inside the message's own end-to-end encryption. The receiving side shows
// the beginning at once and swaps in the full text once downloaded: by itself from a known server,
// on a tap ("Download") from a server the sender chose.
enum LongText {
    static let thresholdBytes = 15_000
    static let previewChars = 500
    // \u{1} cannot come from a keyboard, so a typed text never parses as a marker.
    static let marker = "\u{1}coura-longtext:1:"

    struct Ref: Codable { let u: String; let k: String; var iv = ""; var p = "" }

    static func parse(_ content: String) -> Ref? {
        guard content.hasPrefix(marker) else { return nil }
        return parseJson(String(content.dropFirst(marker.count)))
    }
    static func parseJson(_ json: String) -> Ref? { try? JSONDecoder().decode(Ref.self, from: Data(json.utf8)) }

    // What is shown until the full text has arrived.
    // Only the end is trimmed (Android trimEnd): an indented beginning keeps its indent.
    static func placeholder(_ r: Ref) -> String {
        var p = Substring(r.p)
        while let c = p.last, c.isWhitespace { p = p.dropLast() }
        return String(p) + "…"
    }
    // Text to show for content that may be a marker (notifications, previews).
    static func displayText(_ content: String) -> String { parse(content).map(placeholder) ?? content }

    // The text to put on the wire: unchanged when small enough, otherwise a marker after uploading
    // the full text; nil when the upload failed (the send then fails and is retried like any other).
    static func prepare(_ text: String, accountSk: Data) async -> String? {
        guard text.utf8.count > thresholdBytes else { return text }
        guard let sealed = try? FileTransfer.seal(Data(text.utf8)),
              let url = await FileTransfer.upload(sealed.body, accountSk: accountSk, contentType: "application/json") else { return nil }
        let ref = Ref(u: url, k: sealed.key.base64EncodedString(), iv: "", p: String(text.prefix(previewChars)))
        guard let json = try? JSONEncoder().encode(ref) else { return nil }
        return marker + String(decoding: json, as: UTF8.self)
    }

    static func waitsForTap(_ r: Ref) -> Bool { !FileTransfer.isAutoDownloadHost(r.u) }

    static func fetch(_ r: Ref, tapped: Bool) async -> String? {
        if !tapped && waitsForTap(r) { return nil }
        guard let key = Data(base64Encoded: r.k), let body = await FileTransfer.download(r.u),
              let plain = try? FileTransfer.open(body, key: key) else { return nil }
        return String(data: plain, encoding: .utf8)
    }
}

// The received long texts still showing their beginning: fetched and swapped in.
@MainActor
final class LongTexts: ObservableObject {
    // This account's own (AccountSpace).
    static var shared: LongTexts { AccountSpace.current.object(LongTexts.self) { LongTexts() } }
    let space = AccountSpace.current
    private weak var chats: ChatStore?
    private weak var groups: GroupStore?
    // Fetching now: its button reads "Starting…" (Android LongTextMore).
    @Published private(set) var inFlight = Set<String>()
    private var lastScan = Date.distantPast

    // Called on every round; the scan for texts still waiting runs every 5 minutes.
    func register(chats: ChatStore, groups: GroupStore) {
        self.chats = chats; self.groups = groups
        guard Date().timeIntervalSince(lastScan) > 300 else { return }
        lastScan = Date()
        // Those left from before (offline, app closed): tried again.
        for c in chats.conversations { for m in c.messages where m.longRef != nil { resolve(m.id, tapped: false) } }
        for g in groups.groups { for m in g.messages where m.longRef != nil { resolve(m.id, tapped: false) } }
    }

    // tapped: the user asked for it (a long text from a server the sender chose waits for that).
    func resolve(_ id: String, tapped: Bool) {
        guard !inFlight.contains(id), let (refJson, place) = find(id), let ref = LongText.parseJson(refJson) else { return }
        if !tapped && LongText.waitsForTap(ref) { return }
        inFlight.insert(id)
        Task {
            let text = await LongText.fetch(ref, tapped: tapped)
            inFlight.remove(id)
            guard let text else { if tapped { Toast.shared.show("Failed") }; return }
            switch place {
            case .chat(let peer): chats?.setLongText(id, peer: peer, text: text)
            case .group(let gid): groups?.setLongText(id, group: gid, text: text)
            }
        }
    }

    private enum Place { case chat(String), group(String) }
    private func find(_ id: String) -> (String, Place)? {
        for c in chats?.conversations ?? [] { if let m = c.messages.first(where: { $0.id == id }), let r = m.longRef { return (r, .chat(c.id)) } }
        for g in groups?.groups ?? [] { if let m = g.messages.first(where: { $0.id == id }), let r = m.longRef { return (r, .group(g.id)) } }
        return nil
    }
}
