import Foundation
import CryptoKit

// Files of conversations, exactly as Android's FileTransferManager: each file encrypted on the
// phone with its own random key (coura-core CFV1: ChaCha20-Poly1305, 64 KB chunks), wrapped as
// {"data":"<base64 of header + sealed chunks>"} (some servers refuse raw binary), uploaded to a
// Blossom server with a per-file signing key (BUD-11 authorization, kind 24242). The key never goes
// to the server: it travels inside the Signal-encrypted message only.
enum FileTransfer {
    static let chunkSize = 65536
    enum Failure: Error { case encrypt, upload, download, decrypt }

    // Encrypts `data` with a fresh key; the key (32 bytes) and the wrapped upload body.
    static func seal(_ data: Data) throws -> (key: Data, body: Data) {
        let initial = try couraFileEncryptorNewWithRandomKey(chunkSize: UInt32(chunkSize))
        var stream = initial.header.serialized
        if data.isEmpty {
            stream.append(try initial.encryptor.sealChunk(plaintext: Data(), isLast: true))
        } else {
            var offset = 0
            while offset < data.count {
                let end = min(offset + chunkSize, data.count)
                stream.append(try initial.encryptor.sealChunk(plaintext: data.subdata(in: offset..<end), isLast: end == data.count))
                offset = end
            }
        }
        let body = Data(("{\"data\":\"" + stream.base64EncodedString() + "\"}").utf8)
        return (initial.fileKey, body)
    }

    // Encrypts `data` with a given key (Android sealStreamWithKeyToFile): a video poll's first frame
    // goes under the video's own key.
    static func seal(_ data: Data, key: Data) throws -> Data {
        let initial = try couraFileEncryptorNew(key: key, chunkSize: UInt32(chunkSize))
        var stream = initial.header.serialized
        if data.isEmpty {
            stream.append(try initial.encryptor.sealChunk(plaintext: Data(), isLast: true))
        } else {
            var offset = 0
            while offset < data.count {
                let end = min(offset + chunkSize, data.count)
                stream.append(try initial.encryptor.sealChunk(plaintext: data.subdata(in: offset..<end), isLast: end == data.count))
                offset = end
            }
        }
        return Data(("{\"data\":\"" + stream.base64EncodedString() + "\"}").utf8)
    }

    // Opens a downloaded body ({"data":…}, or the bare stream) with the message's key.
    static func open(_ body: Data, key: Data) throws -> Data {
        var stream = body
        if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let b64 = obj["data"] as? String,
           let raw = Data(base64Encoded: b64) {
            stream = raw
        }
        guard stream.count >= 16 else { throw Failure.decrypt }
        let header = try couraFileHeaderFromBytes(bytes: stream.prefix(16))
        let dec = try couraFileDecryptorNew(key: key, header: header)
        let sealed = Int(header.chunkSize) + 16
        var out = Data()
        var offset = 16
        while offset < stream.count {
            let end = min(offset + sealed, stream.count)
            out.append(try dec.openChunk(ciphertextWithTag: stream.subdata(in: offset..<end), isLast: end == stream.count))
            offset = end
        }
        // The stream must end with its authenticated last chunk.
        guard dec.isFinished() else { throw Failure.decrypt }
        return out
    }

    // The per-file signing key: HMAC-SHA256(account key, "COURA-BLOSSOM-V1:<hash>:<n>") (Android
    // blobKey), so uploads never point back to the account.
    private static func blobKey(_ accountSk: Data, _ hashHex: String) -> (Data, String)? {
        for counter in 0..<8 {
            let mac = HMAC<SHA256>.authenticationCode(for: Data("COURA-BLOSSOM-V1:\(hashHex):\(counter)".utf8), using: SymmetricKey(data: accountSk))
            let sk = Data(mac)
            if let pub = try? couraChannelPublicKey(secret: sk) { return (sk, pub) }
        }
        return nil
    }

    private static func authorization(hashHex: String, server: String, accountSk: Data) -> String? {
        guard let (sk, pub) = blobKey(accountSk, hashHex), let host = URL(string: server)?.host else { return nil }
        let now = UInt64(TrustedClock.now)
        let params = FileAuthorizationParams(content: "Upload COURA", blobHashesHex: [hashHex], serverDomains: [host])
        guard let value = try? couraBlossomBuildAuthorization(action: .upload, params: params, authorPubkeyHex: pub, authorPrivkey: sk,
                                                             createdAtSecs: now, expirationSecs: now + 3600) else { return nil }
        return "Nostr " + value
    }

    // Uploads to the first file server that takes it (Settings → Network → Files); its URL.
    // progressId: the message whose upload shows its progress (UploadProgress).
    // As Android uploadToBlossom: my own servers first, then the built-in ones, COURA's own last.
    // A small file races the servers of a tier (the first that takes it wins); a large one goes to
    // one server after another, again after a pause when a server asks to slow down (429). Three
    // uploads at a time for the whole app, large ones one at a time.
    static func upload(_ body: Data, accountSk: Data, contentType: String = "application/octet-stream", progressId: String? = nil) async -> String? {
        guard !Net.blocked else { return nil }
        let hashHex = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let list = ServerList.files
        let custom = list.custom.filter(\.active).map(\.address)
        // Never without a server: with none of my own, the built-in ones stay in use.
        let defaults = list.useDefaults || custom.isEmpty ? list.enabledDefaults : []
        let coura = defaults.filter { URL(string: $0)?.host == "blossom.courachat.org" }
        let tiers = [custom, defaults.filter { !coura.contains($0) }, coura].filter { !$0.isEmpty }
        let large = body.count > 2 * 1024 * 1024
        await UploadSlots.shared.enter(large: large)
        var link: String?
        for tier in tiers where link == nil {
            link = large ? await sequentialUpload(tier, body, hashHex, accountSk, contentType, progressId)
                         : await raceUpload(tier, body, hashHex, accountSk, contentType, progressId)
            if let progressId, await UploadProgress.shared.cancelled.contains(progressId) { link = nil; break }
        }
        await UploadSlots.shared.leave(large: large)
        if let link { mirrorInBackground(link, hashHex: hashHex, accountSk: accountSk) }
        return link
    }

    // One PUT: its link, or whether the server asked to slow down.
    private static func putOnce(_ server: String, _ body: Data, _ hashHex: String, _ accountSk: Data, _ contentType: String,
                                _ progressId: String?) async -> (link: String?, tooMany: Bool) {
        guard let url = URL(string: server), let auth = authorization(hashHex: hashHex, server: server, accountSk: accountSk) else { return (nil, false) }
        var req = URLRequest(url: url, timeoutInterval: 120)
        req.httpMethod = "PUT"
        req.setValue(auth, forHTTPHeaderField: "Authorization")
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        let delegate = progressId.map { UploadProgress.Delegate(id: $0) }
        let result = try? await Net.session.upload(for: req, from: body, delegate: delegate)
        // A file server of mine also tells its time (TrustedClock).
        TrustedClock.observe(result?.1)
        let code = (result?.1 as? HTTPURLResponse)?.statusCode ?? 0
        guard let (data, _) = result, (200..<300).contains(code),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let link = (obj["url"] as? String) ?? (obj["fileUrl"] as? String), !link.isEmpty else { return (nil, code == 429) }
        return (link, false)
    }

    private static func raceUpload(_ tier: [String], _ body: Data, _ hashHex: String, _ accountSk: Data, _ contentType: String,
                                   _ progressId: String?) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            for server in tier { group.addTask { await putOnce(server, body, hashHex, accountSk, contentType, progressId).link } }
            for await link in group where link != nil { group.cancelAll(); return link }
            return nil
        }
    }

    private static func sequentialUpload(_ tier: [String], _ body: Data, _ hashHex: String, _ accountSk: Data, _ contentType: String,
                                         _ progressId: String?) async -> String? {
        for server in tier {
            for attempt in 0..<3 {
                if let progressId, await UploadProgress.shared.cancelled.contains(progressId) { return nil }
                let r = await putOnce(server, body, hashHex, accountSk, contentType, progressId)
                if let link = r.link { return link }
                guard r.tooMany else { break }
                try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 2_000_000_000)
            }
        }
        return nil
    }

    // The built-in file servers' hosts, and the order for a background copy or a failing link
    // (Android byCopyPreference): nostr.download first (another host than the others), COURA's own last.
    static var defaultHosts: [String] { ServerList.files.defaults.compactMap { URL(string: $0)?.host } }
    static func byCopyPreference(_ hosts: [String]) -> [String] {
        func rank(_ h: String) -> Int { h == "nostr.download" ? 0 : h == "blossom.courachat.org" ? 2 : 1 }
        return hosts.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map { $0.element }
    }

    // A file just uploaded to a built-in server is copied by a second one (BUD-04 PUT /mirror), the
    // server fetching it itself (Android mirrorInBackground): if the first loses it, the recipient
    // finds the copy by its hash. Never for the user's own servers. Never delays the message.
    static func mirrorInBackground(_ blobUrl: String, hashHex: String, accountSk: Data) {
        guard let source = URL(string: blobUrl)?.host, defaultHosts.contains(source) else { return }
        let active = ServerList.files.enabledDefaults.compactMap { URL(string: $0)?.host }
        let targets = byCopyPreference(active.filter { $0 != source })
        Task.detached {
            for host in targets {
                let target = "https://" + host + "/mirror"
                guard let url = URL(string: target), let auth = authorization(hashHex: hashHex, server: target, accountSk: accountSk) else { continue }
                var req = URLRequest(url: url, timeoutInterval: 60)
                req.httpMethod = "PUT"
                req.setValue(auth, forHTTPHeaderField: "Authorization")
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = Data(jsonString(["url": blobUrl]).utf8)
                if let (_, resp) = try? await Net.session.data(for: req), (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true { return }
            }
        }
    }

    // Other built-in servers to try when a file cannot be fetched from its link: the copy is found
    // by the hash in its name. Only for links on a built-in server (asking them for a file on
    // someone's own server would only reveal its hash to them).
    static func fallbacks(_ url: String) -> [String] {
        guard let u = URL(string: url), let host = u.host, defaultHosts.contains(host) else { return [] }
        let name = u.lastPathComponent
        guard (name as NSString).deletingPathExtension.count == 64 else { return [] }
        return byCopyPreference(defaultHosts.filter { $0 != host }).map { "https://" + $0 + "/" + name }
    }

    // Tests a file server before adding it (Android testFileServer): a small random blob actually
    // uploaded with a signed token, like a real upload, then deleted. A plain HEAD would prove
    // nothing: any HTTPS site answers, and a server may refuse uploads (allowlist, paid plan).
    // Through Tor when it is on. nil when the server takes it, otherwise the reason to show.
    static func test(_ server: String, accountSk: Data) async -> String? {
        guard let url = URL(string: server), url.scheme == "https", let host = url.host, host.contains("."),
              !host.hasSuffix(".local"), !host.hasPrefix("localhost") else { return "invalid or non-public address" }
        if Net.blocked { return "server unreachable" }
        var bytes = Data(count: 32)
        _ = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        let hashHex = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard let auth = authorization(hashHex: hashHex, server: server, accountSk: accountSk) else { return "could not sign the request" }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "PUT"
        req.setValue(auth, forHTTPHeaderField: "Authorization")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        guard let (data, resp) = try? await Net.session.upload(for: req, from: bytes), let http = resp as? HTTPURLResponse else {
            return "server unreachable"
        }
        TrustedClock.observe(http)
        switch http.statusCode {
        case 200..<300: break
        case 401, 402, 403: return "upload not allowed (subscription or allowlist required)"
        case 404, 405: return "no Blossom upload endpoint at this address"
        case 413: return "size rejected by the server"
        case 415: return "encrypted files rejected, not compatible with COURA"
        default: return String(format: String(localized: "upload rejected (HTTP %lld)", bundle: AppLanguage.bundle), http.statusCode)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let link = (obj["url"] as? String) ?? (obj["fileUrl"] as? String), !link.isEmpty else {
            return "response does not follow the Blossom protocol"
        }
        await delete(link, accountSk: accountSk)
        return nil
    }

    // Whether a received file may be fetched with nothing tapped (Android isAutoDownloadHost): the
    // sender picks the server, which sees who downloads and when, so only COURA's built-in servers
    // and this user's own fetch by themselves.
    static func isAutoDownloadHost(_ url: String) -> Bool {
        guard let host = URL(string: url)?.host?.lowercased() else { return false }
        let list = ServerList.files
        let hosts = list.defaults.compactMap { URL(string: $0)?.host?.lowercased() }
            + list.custom.compactMap { URL(string: $0.address)?.host?.lowercased() }
        return hosts.contains(host)
    }

    // Deletes a file this account uploaded (BUD-02 DELETE, signed with the file's own key). A file
    // on a built-in server goes from all of them; a server without it answers 404. A deletion that
    // does not go through (offline, a server down) is kept and tried again later (Android
    // onDeleteFailed / retryPendingDeletes).
    static func delete(_ blobUrl: String, accountSk: Data) async {
        if !(await deleteOnce(blobUrl, accountSk: accountSk)) { await MainActor.run { keepPendingDelete(blobUrl) } }
    }

    // true once every server holding it answered (done, or already gone).
    static func deleteOnce(_ blobUrl: String, accountSk: Data) async -> Bool {
        guard !Net.blocked else { return false }
        guard let u = URL(string: blobUrl), let host = u.host, let scheme = u.scheme else { return true }
        let hash = (u.lastPathComponent as NSString).deletingPathExtension
        guard hash.count == 64 else { return true }
        let defaultHosts = ServerList.files.defaults.compactMap { URL(string: $0)?.host }
        var servers = [scheme + "://" + host]
        if defaultHosts.contains(host) { servers += defaultHosts.filter { $0 != host }.map { "https://" + $0 } }
        return await withTaskGroup(of: Bool.self) { group in
            for server in servers { group.addTask { await deleteOn(server, hash: hash, accountSk: accountSk) } }
            var all = true
            for await ok in group where !ok { all = false }
            return all
        }
    }

    private static func deleteOn(_ server: String, hash: String, accountSk: Data) async -> Bool {
        guard let url = URL(string: server + "/" + hash), let domain = url.host,
              let (sk, pub) = blobKey(accountSk, hash) else { return true }
        func attempt(_ key: Data, _ keyPub: String) async -> Int? {
            let now = UInt64(TrustedClock.now)
            let params = FileAuthorizationParams(content: "Delete COURA", blobHashesHex: [hash], serverDomains: [domain])
            guard let value = try? couraBlossomBuildAuthorization(action: .delete, params: params, authorPubkeyHex: keyPub, authorPrivkey: key,
                                                                 createdAtSecs: now, expirationSecs: now + 3600) else { return nil }
            var req = URLRequest(url: url, timeoutInterval: 30)
            req.httpMethod = "DELETE"
            req.setValue("Nostr " + value, forHTTPHeaderField: "Authorization")
            return (try? await Net.session.data(for: req)).flatMap { ($0.1 as? HTTPURLResponse)?.statusCode }
        }
        var code = await attempt(sk, pub)
        // A file uploaded before per-file keys: only the account key may delete it (Android deleteOn).
        if code == 401 || code == 403, let accountPub = try? couraChannelPublicKey(secret: accountSk) {
            code = await attempt(accountSk, accountPub)
        }
        guard let code else { return false }
        return code == 404 || (200..<300).contains(code)
    }

    // Kept per account, tried again at most every 10 minutes until they go through.
    private static let pendingDeletesKey = "coura.pendingFileDeletes"
    @MainActor private static var deletesTriedAt: [String: Date] = [:]
    @MainActor private static var deletesRunning: Set<String> = []
    @MainActor static func keepPendingDelete(_ url: String) {
        let d = AccountSpace.current.defaults
        var list = d.stringArray(forKey: pendingDeletesKey) ?? []
        if !list.contains(url) { list.append(url); d.set(Array(list.suffix(500)), forKey: pendingDeletesKey) }
    }
    @MainActor static func retryPendingDeletes(accountSk: Data) {
        let space = AccountSpace.current.id
        let d = AccountSpace.current.defaults
        let list = d.stringArray(forKey: pendingDeletesKey) ?? []
        guard !list.isEmpty, !Net.blocked, !deletesRunning.contains(space),
              Date().timeIntervalSince(deletesTriedAt[space] ?? .distantPast) > 600 else { return }
        deletesTriedAt[space] = Date()
        deletesRunning.insert(space)
        Task {
            var left: [String] = []
            for url in list where !(await deleteOnce(url, accountSk: accountSk)) { left.append(url) }
            // Deletions added meanwhile are kept.
            let now = d.stringArray(forKey: pendingDeletesKey) ?? []
            d.set(left + now.filter { !list.contains($0) }, forKey: pendingDeletesKey)
            deletesRunning.remove(space)
        }
    }

    // Downloads a file from a received message (https only).
    // progress: the share received (0...1), as it arrives (the percentage under a download).
    // Never a server on this phone's network, nor one a redirect leads to (Android's DNS guard): the
    // address in a received message is chosen by someone else. A link that fails is tried on the
    // other built-in servers by its hash.
    static func download(_ url: String, progress: (@Sendable (Double) -> Void)? = nil) async -> Data? {
        if let d = await downloadOnce(url, progress: progress) { return d }
        for other in fallbacks(url) { if let d = await downloadOnce(other, progress: nil) { return d } }
        return nil
    }

    private static func downloadOnce(_ url: String, progress: (@Sendable (Double) -> Void)?) async -> Data? {
        guard !Net.blocked, let u = URL(string: url), u.scheme == "https", let host = u.host, await LinkPreview.safeHost(host) else { return nil }
        guard let progress else {
            guard let (data, resp) = try? await Net.session.data(for: URLRequest(url: u), delegate: LinkPreview.RedirectGuard()),
                  (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true else { return nil }
            return data
        }
        final class Watch: @unchecked Sendable { var observation: NSKeyValueObservation? }
        let watch = Watch()
        return await withCheckedContinuation { cont in
            let task = Net.session.dataTask(with: u) { data, resp, _ in
                watch.observation?.invalidate()
                let ok = (resp as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } == true
                cont.resume(returning: ok ? data : nil)
            }
            task.delegate = LinkPreview.RedirectGuard()
            watch.observation = task.progress.observe(\.fractionCompleted) { p, _ in progress(p.fractionCompleted) }
            task.resume()
        }
    }

    // Where the files of conversations are kept, out of backups' reach of other apps.
    static var mediaDir: URL {
        let dir = AccountSpace.current.dir.appendingPathComponent("media")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // Saved under an anonymous name (the message id), sealed with the account's key (Sealed, as
    // Android's MediaVault) on top of iOS file protection. On disk the name has no extension, as on
    // Android: what kind of file it is stays hidden. The returned name keeps it, for the readable
    // copy (players and viewers go by it).
    static func store(_ data: Data, id: String, ext: String) -> String? {
        let name = id.replacingOccurrences(of: "/", with: "_") + (ext.isEmpty ? "" : "." + ext)
        let url = mediaDir.appendingPathComponent(diskName(name))
        do {
            try Sealed.write(data, to: url); dropOpened(url)
            // An older copy under the full name goes.
            if ext.isEmpty == false { try? FileManager.default.removeItem(at: mediaDir.appendingPathComponent(name)) }
            return name
        } catch { return nil }
    }

    private static func diskName(_ localName: String) -> String { (localName as NSString).deletingPathExtension }

    // Where a kept file is on disk (sealed): its bare name, or the full one for a file kept before.
    static func storedURL(_ localName: String) -> URL {
        let bare = mediaDir.appendingPathComponent(diskName(localName))
        if bare.lastPathComponent == localName || FileManager.default.fileExists(atPath: bare.path) { return bare }
        let legacy = mediaDir.appendingPathComponent(localName)
        return FileManager.default.fileExists(atPath: legacy.path) ? legacy : bare
    }

    // A kept file, readable: its plain copy in a private temporary folder, made when first needed
    // and gone when COURA leaves the screen (clearOpened); an older plain file as it is.
    static func url(_ localName: String) -> URL {
        let stored = storedURL(localName)
        guard Sealed.isSealed(stored) else { return stored }
        openedLock.lock(); defer { openedLock.unlock() }
        if let u = opened[stored.path], FileManager.default.fileExists(atPath: u.path) { return u }
        let dir = openedRoot.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent(localName)
        guard let plain = Sealed.read(stored), (try? plain.write(to: out, options: [.completeFileProtection])) != nil else { return stored }
        opened[stored.path] = out
        return out
    }

    // The phone's copies of messages' files go with them (Android deleteAssociatedFiles): a deleted,
    // cleared or disappeared photo or voice message must not stay on the phone. Each message has its
    // own copy (a forward makes a new one), so nothing else points at it.
    static func dropFiles<S: Sequence>(_ files: S) where S.Element == Attachment? {
        for f in files { if let n = f?.local { remove(n) } }
    }

    // A kept file removed: its sealed copy, its open one and its bubble thumbnail.
    static func remove(_ localName: String) {
        let stored = storedURL(localName)
        dropOpened(stored)
        try? FileManager.default.removeItem(at: stored)
        try? FileManager.default.removeItem(at: thumbURL(localName))
        BubbleThumbs.forget(localName)
    }

    // The sharp thumbnail a chat bubble shows (Android bubbleThumbnail), sealed like the file, next to it.
    static func thumbURL(_ localName: String) -> URL { mediaDir.appendingPathComponent(diskName(localName) + ".thumb") }

    nonisolated(unsafe) private static var opened: [String: URL] = [:]
    private static let openedLock = NSLock()
    private static var openedRoot: URL { FileManager.default.temporaryDirectory.appendingPathComponent("opened") }
    private static func dropOpened(_ stored: URL) {
        openedLock.lock(); let u = opened.removeValue(forKey: stored.path); openedLock.unlock()
        if let u { try? FileManager.default.removeItem(at: u.deletingLastPathComponent()) }
    }
    // Every plain copy goes (COURA in the background, or starting).
    static func clearOpened() {
        openedLock.lock(); opened = [:]; openedLock.unlock()
        try? FileManager.default.removeItem(at: openedRoot)
    }
}

// Uploads in progress for the whole app (Android UPLOAD_SLOTS / LARGE_UPLOAD): three at a time, a
// large file only one at a time (several large ones shared the connection so badly that an album
// went slower than one after the other; many at once made servers answer 429).
actor UploadSlots {
    static let shared = UploadSlots()
    private var used = 0
    private var largeBusy = false
    func enter(large: Bool) async {
        while used >= 3 || (large && largeBusy) { try? await Task.sleep(nanoseconds: 200_000_000) }
        used += 1
        if large { largeBusy = true }
    }
    func leave(large: Bool) {
        used = max(0, used - 1)
        if large { largeBusy = false }
    }
}
