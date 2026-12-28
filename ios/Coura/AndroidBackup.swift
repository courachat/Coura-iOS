import Foundation
import CommonCrypto
import SQLite3

// A conversation backup made by COURA for Android, opened here (moving from an Android phone to an
// iPhone keeps the history). Android's file: a .coura container (same encryption, same recovery
// code) holding a zip with manifest.json, backup.db (the account's tables, SQLCipher with a one-off
// key given in the manifest) and the attachments under files/<table>/<id>. The tables become this
// app's own backup content (ConversationBackupIOS.Payload), restored the usual way.
enum AndroidBackup {
    enum Failure: Error { case notBackup, unreadable }

    static func payload(zip: Data) throws -> ConversationBackupIOS.Payload {
        let entries = try Zip.entries(zip)
        guard let m = entries["manifest.json"], let manifest = (try? JSONSerialization.jsonObject(with: m)) as? [String: Any],
              manifest["app"] as? String == "coura", let account = manifest["couraId"] as? String,
              let encDb = entries["backup.db"] else { throw Failure.notBackup }
        let key = (manifest["dbKey"] as? String) ?? ""
        let plainDb = key.isEmpty ? encDb : try SQLCipherPages.decrypt(encDb, keyHex: key)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("android-backup-" + UUID().uuidString + ".db")
        try plainDb.write(to: tmp, options: .completeFileProtection)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let db = try Table(tmp)
        defer { db.close() }
        var files: [String: Data] = [:]
        for (name, d) in entries where name.hasPrefix("files/") { files[String(name.dropFirst("files/".count))] = d }
        return build(db, account: account, createdAt: (manifest["createdAt"] as? NSNumber)?.int64Value ?? 0,
                     withFiles: manifest["withAttachments"] as? Bool ?? false, files: files)
    }

    // MARK: tables → this app's records

    private static let captionMarker = "\u{0002}CAPTION\u{0002}"

    private static func build(_ db: Table, account: String, createdAt: Int64, withFiles: Bool, files: [String: Data]) -> ConversationBackupIOS.Payload {
        var keptFiles: [String: Data] = [:]
        // Reactions and pins by scope ("c:<peer>", "g:<group>").
        var reactions: [String: [String: [String: ChatStore.Reaction]]] = [:]
        for r in db.rows("chat_reactions") {
            guard let scope = r.s("scope"), let mid = r.s("msgId"), let who = r.s("reactorId"), let e = r.s("emoji") else { continue }
            reactions[scope, default: [:]][mid, default: [:]][who] = ChatStore.Reaction(e: e, at: r.i("at"))
        }
        var pins: [String: [String: ChatStore.Pin]] = [:]
        for r in db.rows("pinned_items") {
            guard let scope = r.s("scope"), let mid = r.s("msgId") else { continue }
            pins[scope, default: [:]][mid] = ChatStore.Pin(pinned: r.b("pinned"), at: r.i("at"), until: r.iOpt("until"))
        }

        // A message's file: the attachment, its local copy when the backup holds it.
        func attachment(_ r: Row, table: String, id: String) -> (Attachment?, String) {
            let type = r.s("type") ?? "text"
            let content = r.s("content") ?? ""
            let parts = content.components(separatedBy: captionMarker)
            let base = parts.first ?? "", caption = parts.count > 1 ? parts.dropFirst().joined(separator: captionMarker) : ""
            guard ["image", "video", "audio", "audiofile", "file"].contains(type) else { return (nil, content) }
            let uri = r.s("fileUri") ?? "", url = r.s("fileUrl") ?? ""
            // A file not downloaded yet: "url|key|" (Android isPendingDownload).
            let pending = uri.split(separator: "|", omittingEmptySubsequences: false)
            let key = pending.count >= 2 && uri.contains("|") ? String(pending[1]) : nil
            var a = Attachment(kind: type, name: r.s("fileName") ?? "file", mime: r.s("fileMime") ?? "application/octet-stream",
                               size: r.i("fileSize"), url: url.isEmpty ? (pending.first.map(String.init).flatMap { $0.hasPrefix("https://") ? $0 : nil }) : url,
                               key: key, inline: nil, local: nil, duration: nil, width: nil, height: nil)
            if type == "image" { a.width = Int(r.i("imageWidth")); a.height = Int(r.i("imageHeight")); a.thumb = r.s("thumbnailBase64") }
            if type == "video" {
                // "WxHxD|thumbnail" (IncomingFileMessage).
                let d = base.split(separator: "|", maxSplits: 1).map(String.init)
                let dims = (d.first ?? "").split(separator: "x").compactMap { Int($0) }
                if dims.count >= 2 { a.width = dims[0]; a.height = dims[1] }
                if dims.count >= 3 { a.duration = dims[2] }
                if d.count > 1 { a.thumb = d[1] }
            }
            if type == "audiofile", let s = Int(base) { a.duration = s }
            if let g = r.s("mediaGroupId"), !g.isEmpty { a.gridId = g; a.gridTotal = Int(r.i("mediaGroupTotal")); a.gridIndex = Int(r.i("mediaGroupIndex")) }
            if let data = files[table + "/" + id] {
                let ext = ((a.name as NSString).pathExtension)
                let local = id.replacingOccurrences(of: "/", with: "_") + (ext.isEmpty ? "" : "." + ext)
                keptFiles[local] = data
                a.local = local
            }
            return (a, caption)
        }

        func preview(_ r: Row) -> LinkPreview? {
            guard let u = r.s("linkPreviewUrl"), !u.isEmpty else { return nil }
            return LinkPreview(url: u, domain: r.s("linkPreviewDomain") ?? "", title: r.s("linkPreviewTitle"),
                               description: r.s("linkPreviewDescription"), imageUrl: r.s("linkPreviewImageUrl"))
        }

        // One-to-one conversations, and contacts saved without one.
        var names: [String: String] = [:]
        for r in db.rows("contacts") { if let id = r.s("id"), let n = r.s("displayName"), !n.isEmpty { names[id] = n } }
        var byPeer: [String: [ChatStore.Message]] = [:]
        // Disappearing and view-once messages never come back (Android leaves them out of a backup).
        func ephemeral(_ r: Row) -> Bool { r.values["ttl"] != nil || r.values["deadline"] != nil || r.b("isViewOnce") }
        for r in db.rows("messages", order: "ts") {
            guard let id = r.s("id"), let peer = r.s("peerId"), !peer.hasPrefix("LNK-"), !ephemeral(r) else { continue }
            let type = r.s("type") ?? "text"
            let (file, text) = attachment(r, table: "messages", id: id)
            var m = ChatStore.Message(id: id, text: type == "deleted" ? "" : text, ts: r.i("ts"), sent: r.b("sent"), status: r.s("status") ?? "sent")
            m.editedAt = r.iOpt("editedAt"); m.replyTo = r.s("replyToId"); m.file = file; m.preview = preview(r)
            if let p = r.s("pollJson"), !p.isEmpty { m.poll = p }
            if let l = r.s("longTextRef"), !l.isEmpty { m.longRef = l }
            if type == "deleted" { m.trace = true }
            m.reactions = reactions["c:" + peer]?[id]
            m.allowReceipts = r.b("allowReceipts") ? true : nil
            byPeer[peer, default: []].append(m)
        }
        var convs: [ChatStore.Conversation] = []
        var seen = Set<String>()
        for r in db.rows("conversations") {
            guard let id = r.s("id"), !id.hasPrefix("LNK-") else { continue }
            seen.insert(id)
            var c = ChatStore.Conversation(id: id, name: names[id] ?? id, messages: byPeer[id] ?? [], unread: Int(r.i("unread")))
            c.muted = r.b("isMuted") ? true : nil; c.pinned = r.b("isPinned") ? true : nil
            c.started = true; c.ttl = r.iOpt("messageTtl"); c.pins = pins["c:" + id]
            convs.append(c)
        }
        for (id, msgs) in byPeer where !seen.contains(id) {
            seen.insert(id)
            convs.append(ChatStore.Conversation(id: id, name: names[id] ?? id, messages: msgs, unread: 0))
        }
        for (id, n) in names where !seen.contains(id) && !id.hasPrefix("LNK-") {
            convs.append(ChatStore.Conversation(id: id, name: n, messages: [], unread: 0))
        }

        // Groups (not call links) and their messages.
        var byGroup: [String: [GroupStore.Message]] = [:]
        for r in db.rows("group_messages", order: "ts") {
            guard let id = r.s("id"), let gid = r.s("groupId"), !ephemeral(r) else { continue }
            let type = r.s("type") ?? "text"
            let (file, text) = attachment(r, table: "group_messages", id: id)
            let sent = r.b("sent")
            var m = GroupStore.Message(id: id, senderId: sent ? account : (r.s("fromId") ?? ""), text: type == "deleted" ? "" : text,
                                       ts: r.i("ts"), sent: sent, status: r.s("status") ?? "sent")
            m.editedAt = r.iOpt("editedAt"); m.replyTo = r.s("replyToId"); m.file = file; m.preview = preview(r)
            if let p = r.s("pollJson"), !p.isEmpty { m.poll = p }
            if let l = r.s("longTextRef"), !l.isEmpty { m.longRef = l }
            if type == "deleted" { m.trace = true }
            m.reactions = reactions["g:" + gid]?[id]
            byGroup[gid, default: []].append(m)
        }
        func list(_ json: String?) -> [String] { (json.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String]) ?? [] }
        var groups: [GroupStore.Group] = []
        for r in db.rows("groups") {
            guard let id = r.s("id"), !r.b("isCallLink") else { continue }
            var g = GroupStore.Group(id: id, name: r.s("name") ?? id, adminId: r.s("adminId") ?? "", members: list(r.s("membersJson")),
                                     description: r.s("description") ?? "", messages: byGroup[id] ?? [], unread: Int(r.i("unread")))
            g.muted = r.b("isMuted") ? true : nil; g.createdAt = r.iOpt("createdAt")
            let admins = list(r.s("adminsJson")); g.admins = admins.isEmpty ? nil : admins
            g.onlyAdmins = r.b("onlyAdminCanSend") ? true : nil; g.ttl = r.iOpt("messageTtl")
            g.pinned = r.b("isPinned") ? true : nil; g.pins = pins["g:" + id]
            groups.append(g)
        }

        let calls = db.rows("call_log").compactMap { r -> CallLogEntry? in
            guard let peer = r.s("peerId"), !peer.hasPrefix("LNK-"), !ephemeral(r) else { return nil }
            return CallLogEntry(id: "android-" + String(r.i("id")), peerId: peer, name: r.s("name") ?? peer, isGroup: r.b("isGroup"),
                                callType: r.s("callType") ?? "audio", outgoing: r.b("outgoing"), missed: r.b("missed"),
                                durationSeconds: Int(r.i("durationSeconds")), ts: r.i("ts"))
        }
        var blocked: [String: String] = [:]
        for r in db.rows("blocked_contacts") { if let id = r.s("id") { blocked[id] = r.s("displayName") ?? "" } }

        // The settings both apps share, under this app's names.
        var kv: [String: String] = [:]
        for r in db.rows("kv") { if let k = r.s("key"), let v = r.s("value") { kv[k] = v } }
        var prefs: [String: String] = [:]
        func put(_ key: String, _ v: Any) {
            if let d = try? JSONSerialization.data(withJSONObject: ["v": v]), let s = String(data: d, encoding: .utf8) { prefs[key] = s }
        }
        let flags = ["coura-receipts": "coura.pref.readReceipts", "coura-delete-trace": "coura.pref.deleteTrace", "coura-enter-send": "coura.pref.enterSends",
                     "coura-link-previews": "coura.pref.linkPreviews", "coura-incognito-keyboard": "coura.pref.incognitoKeyboard",
                     "coura-autodl-photos": "coura.pref.autoDlPhotos", "coura-autodl-videos": "coura.pref.autoDlVideos",
                     "coura-autodl-docs": "coura.pref.autoDlDocs", "coura-autodl-mobile": "coura.pref.autoDlMobile",
                     "coura-nav-compact": "coura.pref.navCompact"]
        for (a, i) in flags { if let v = kv[a] { put(i, v == "1" || v == "true") } }
        let texts = ["my_display_name": "coura.displayName", "app_language": "coura.language", "coura-theme-mode": "coura.theme",
                     "coura-id-privacy": "coura.privacy.id", "coura-call-privacy": "coura.privacy.call", "coura-group-privacy": "coura.privacy.group",
                     "coura-bubble-color": "coura.pref.bubbleColor", "coura-chat-wallpaper": "coura.pref.wallpaper",
                     "coura-bubble-shape": "coura.pref.bubbleShape", "coura-notif-content": "coura.pref.notifContent"]
        for (a, i) in texts { if let v = kv[a], !v.isEmpty { put(i, v) } }

        return ConversationBackupIOS.Payload(
            manifest: ConversationBackupIOS.Manifest(format: 1, platform: "android", account: account, createdAt: createdAt, withFiles: withFiles),
            chats: convs, groups: groups, channels: [], channelOwn: [:], channelPq: [:], social: [:],
            callLog: calls, blocked: blocked, prefs: prefs, files: keptFiles)
    }

    // MARK: SQLite

    struct Row {
        let values: [String: Any]
        func s(_ k: String) -> String? { values[k] as? String }
        func i(_ k: String) -> Int64 { (values[k] as? Int64) ?? Int64((values[k] as? Double) ?? 0) }
        func iOpt(_ k: String) -> Int64? { values[k] == nil ? nil : i(k) }
        func b(_ k: String) -> Bool { i(k) != 0 }
    }

    final class Table {
        private var db: OpaquePointer?
        init(_ url: URL) throws {
            guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw Failure.unreadable }
        }
        func close() { sqlite3_close(db) }
        // Every row of a table (none when the table is not there).
        func rows(_ table: String, order: String? = nil) -> [Row] {
            var stmt: OpaquePointer?
            let sql = "SELECT * FROM `\(table)`" + (order.map { " ORDER BY `\($0)`" } ?? "")
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            var out: [Row] = []
            let n = sqlite3_column_count(stmt)
            while sqlite3_step(stmt) == SQLITE_ROW {
                var v: [String: Any] = [:]
                for c in 0..<n {
                    let name = String(cString: sqlite3_column_name(stmt, c))
                    switch sqlite3_column_type(stmt, c) {
                    case SQLITE_INTEGER: v[name] = sqlite3_column_int64(stmt, c)
                    case SQLITE_FLOAT: v[name] = sqlite3_column_double(stmt, c)
                    case SQLITE_TEXT: v[name] = String(cString: sqlite3_column_text(stmt, c))
                    default: break
                    }
                }
                out.append(Row(values: v))
            }
            return out
        }
    }

    // MARK: SQLCipher 4 pages → a plain SQLite file

    enum SQLCipherPages {
        // Raw 256-bit key (the manifest's "dbKey"): AES-256-CBC per page, the IV in the page's
        // reserved tail (16 IV + 64 HMAC bytes), the first 16 bytes of the file its salt.
        static func decrypt(_ data: Data, keyHex: String) throws -> Data {
            guard let key = hex(keyHex), key.count == 32 else { throw Failure.unreadable }
            for pageSize in [4096, 1024, 2048, 8192, 16384, 32768, 65536] where data.count >= pageSize && data.count % pageSize == 0 {
                if let out = try? pages(data, key: key, pageSize: pageSize) { return out }
            }
            throw Failure.unreadable
        }

        private static func pages(_ data: Data, key: Data, pageSize: Int) throws -> Data {
            let reserve = 80
            var out = Data(capacity: data.count)
            var page = 0
            while page * pageSize < data.count {
                let start = page * pageSize
                let first = page == 0
                let from = start + (first ? 16 : 0), to = start + pageSize - reserve
                let iv = data.subdata(in: to..<(to + 16))
                let plain = try aes(data.subdata(in: from..<to), key: key, iv: iv)
                if first {
                    out.append(Data("SQLite format 3\u{0}".utf8))
                    out.append(plain)
                    // The decrypted header must give this page size back.
                    let ps = (Int(plain[0]) << 8) | Int(plain[1])
                    guard ps == pageSize || (ps == 1 && pageSize == 65536) else { throw Failure.unreadable }
                } else {
                    out.append(plain)
                }
                out.append(Data(count: reserve))
                page += 1
            }
            return out
        }

        private static func aes(_ input: Data, key: Data, iv: Data) throws -> Data {
            var out = Data(count: input.count)
            var moved = 0
            let status = out.withUnsafeMutableBytes { o in
                input.withUnsafeBytes { i in key.withUnsafeBytes { k in iv.withUnsafeBytes { v in
                    CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0, k.baseAddress, key.count, v.baseAddress,
                            i.baseAddress, input.count, o.baseAddress, input.count, &moved)
                } } }
            }
            guard status == kCCSuccess else { throw Failure.unreadable }
            return out
        }

        private static func hex(_ s: String) -> Data? {
            var d = Data(), chars = Array(s.utf8), i = 0
            guard chars.count % 2 == 0 else { return nil }
            while i < chars.count {
                guard let b = UInt8(String(bytes: chars[i..<i + 2], encoding: .ascii) ?? "", radix: 16) else { return nil }
                d.append(b); i += 2
            }
            return d
        }
    }

    // MARK: zip (stored or deflated entries, read from the central directory)

    enum Zip {
        static func entries(_ z: Data) throws -> [String: Data] {
            let bytes = [UInt8](z)
            func u16(_ o: Int) -> Int { Int(bytes[o]) | Int(bytes[o + 1]) << 8 }
            func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
            // End of central directory: its signature, searched from the end.
            var eocd = bytes.count - 22
            while eocd >= 0 && !(bytes[eocd] == 0x50 && bytes[eocd + 1] == 0x4b && bytes[eocd + 2] == 0x05 && bytes[eocd + 3] == 0x06) { eocd -= 1 }
            guard eocd >= 0 else { throw Failure.notBackup }
            let count = u16(eocd + 10)
            var p = u32(eocd + 16)
            var out: [String: Data] = [:]
            for _ in 0..<count {
                guard p + 46 <= bytes.count, u32(p) == 0x02014b50 else { throw Failure.notBackup }
                let method = u16(p + 10), csize = u32(p + 20), usize = u32(p + 24)
                let nlen = u16(p + 28), elen = u16(p + 30), clen = u16(p + 32), local = u32(p + 42)
                let name = String(decoding: bytes[(p + 46)..<(p + 46 + nlen)], as: UTF8.self)
                p += 46 + nlen + elen + clen
                guard local + 30 <= bytes.count, u32(local) == 0x04034b50 else { throw Failure.notBackup }
                let dataStart = local + 30 + u16(local + 26) + u16(local + 28)
                guard dataStart + csize <= bytes.count else { throw Failure.notBackup }
                let raw = z.subdata(in: dataStart..<(dataStart + csize))
                switch method {
                case 0: out[name] = raw
                case 8:
                    guard let d = try? (raw as NSData).decompressed(using: .zlib) as Data, d.count == usize else { throw Failure.unreadable }
                    out[name] = d
                default: throw Failure.unreadable
                }
            }
            return out
        }
    }
}
