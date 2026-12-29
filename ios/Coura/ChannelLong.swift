import Foundation

// Long channel posts (CHANNELS §5.1, Android ChannelManager moveLongText / fetchLongText): text
// and other-language versions over 30 KB go out as one encrypted file on a file server, like a
// long message in a conversation; the item keeps the beginning and "long": {u, k, iv}. Readers show
// the beginning until the rest has arrived: by itself from a known server, on a tap otherwise.
@MainActor
enum ChannelLong {
    static let thresholdBytes = 30_000
    static let previewChars = 500
    private static var inFlight = Set<String>()

    nonisolated private static func body(_ item: [String: Any]) -> String {
        var o: [String: Any] = ["text": item["text"] as? String ?? ""]
        if let l = item["langs"] { o["langs"] = l }
        return jsonString(o)
    }

    // Whether a post can't go out at all (Android postTooLarge): even moved to a file server, its
    // beginning, link preview and file references, inside the event's encryption layers, must stay
    // under the 64 KB a relay message holds.
    nonisolated static func tooLarge(text: String, lang: String?, langs: [String: String], files: Int = 0, lp: [String: Any]? = nil) -> Bool {
        var item: [String: Any] = ["t": "post", "text": text]
        if let lp { item["lp"] = lp }
        let kept = langs.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if !kept.isEmpty { item["langs"] = kept; if let lang { item["lang"] = lang } }
        if body(item).utf8.count > thresholdBytes {
            item["text"] = text.count <= previewChars ? text : String(text.prefix(previewChars)) + "…"
            item["langs"] = nil
            item["long"] = ["u": String(repeating: "x", count: 200), "k": String(repeating: "x", count: 44), "iv": String(repeating: "x", count: 16)]
        }
        let quoted = jsonString(["v": jsonString(item)]).utf8.count
        let reserve = 3_000 + (0..<max(files, 0)).reduce(0) { $0 + ($1 < 4 ? 3_000 : 1_000) }
        return quoted + reserve > 65_535
    }

    // The key that signs the upload: the account's (the channel's own files use the same servers).
    static func uploadKey(_ c: ChannelRec) -> Data? { AccountSpace.current.privateKey() }

    // Sender: false when the upload failed (nothing is published then).
    static func move(_ item: inout [String: Any], accountSk: Data?) async -> Bool {
        let b = body(item)
        guard b.utf8.count > thresholdBytes else { return true }
        guard let sk = accountSk, let sealed = try? FileTransfer.seal(Data(b.utf8)),
              let url = await FileTransfer.upload(sealed.body, accountSk: sk, contentType: "application/json") else { return false }
        let text = item["text"] as? String ?? ""
        item["text"] = text.count <= previewChars ? text : String(text.prefix(previewChars)).trimmingCharacters(in: .whitespaces) + "…"
        item["langs"] = nil
        // "iv" is not used by the file format (its nonce is in the header); never empty, as readers
        // that check it expect.
        item["long"] = ["u": url, "k": sealed.key.base64EncodedString(), "iv": "AAAAAAAAAAAAAAAA"]
        return true
    }

    // Reader: the reference of a received long item, or nil.
    nonisolated static func ref(_ item: [String: Any]) -> String? {
        guard let l = item["long"] as? [String: Any], let u = l["u"] as? String, u.hasPrefix("https://"),
              let k = l["k"] as? String, !k.isEmpty else { return nil }
        return jsonString(["u": u, "k": k])
    }

    // A moment later: the post is stored by then.
    nonisolated static func fetchSoon(_ channelId: String, post: String) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            fetch(channelId, post: post, tapped: false)
        }
    }

    static func fetch(_ channelId: String, post: String, tapped: Bool) {
        let flight = AccountSpace.current.id + "|" + post
        guard !inFlight.contains(flight), let c = ChannelStore.shared.channel(channelId),
              let p = c.posts.first(where: { $0.id == post }), let raw = p.longRef,
              let ref = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: String],
              let u = ref["u"], let k = ref["k"], let key = Data(base64Encoded: k) else { return }
        if !tapped && !FileTransfer.isAutoDownloadHost(u) { return }
        inFlight.insert(flight)
        Task {
            defer { inFlight.remove(flight) }
            guard let wrapped = await FileTransfer.download(u), let plain = try? FileTransfer.open(wrapped, key: key),
                  let o = (try? JSONSerialization.jsonObject(with: plain)) as? [String: Any],
                  let text = o["text"] as? String, !text.isEmpty else {
                if tapped { Toast.shared.show("Failed") }
                return
            }
            // The post as it is now: changed meanwhile (a newer edit), this file is no longer its text.
            guard var now = ChannelStore.shared.channel(channelId), let i = now.posts.firstIndex(where: { $0.id == post }),
                  now.posts[i].longRef == raw, !now.posts[i].deleted else { return }
            now.posts[i].text = String(text.prefix(20000))
            if let l = o["langs"] as? [String: String] { now.posts[i].langs = l.mapValues { String($0.prefix(20000)) } }
            now.posts[i].longRef = nil
            ChannelStore.shared.upsert(now)
        }
    }
}
