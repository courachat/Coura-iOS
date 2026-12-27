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
        let now = UInt64(Date().timeIntervalSince1970)
        let params = FileAuthorizationParams(content: "Upload COURA", blobHashesHex: [hashHex], serverDomains: [host])
        guard let value = try? couraBlossomBuildAuthorization(action: .upload, params: params, authorPubkeyHex: pub, authorPrivkey: sk,
                                                             createdAtSecs: now, expirationSecs: now + 3600) else { return nil }
        return "Nostr " + value
    }

    // Uploads to the first file server that takes it (Settings → Network → Files); its URL.
    static func upload(_ body: Data, accountSk: Data) async -> String? {
        guard !AppSettings.airplaneOn else { return nil }
        let hashHex = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let list = ServerList.files
        let servers = list.custom.filter(\.active).map(\.address) + (list.useDefaults ? list.enabledDefaults : [])
        for server in servers {
            guard let url = URL(string: server), let auth = authorization(hashHex: hashHex, server: server, accountSk: accountSk) else { continue }
            var req = URLRequest(url: url, timeoutInterval: 120)
            req.httpMethod = "PUT"
            req.setValue(auth, forHTTPHeaderField: "Authorization")
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            guard let (data, resp) = try? await URLSession.shared.upload(for: req, from: body),
                  (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let link = (obj["url"] as? String) ?? (obj["fileUrl"] as? String), !link.isEmpty else { continue }
            return link
        }
        return nil
    }

    // Downloads a file from a received message (https only).
    static func download(_ url: String) async -> Data? {
        guard !AppSettings.airplaneOn, let u = URL(string: url), u.scheme == "https" else { return nil }
        guard let (data, resp) = try? await URLSession.shared.data(from: u),
              (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true else { return nil }
        return data
    }

    // Where the files of conversations are kept, out of backups' reach of other apps.
    static var mediaDir: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("media")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // Saved under an anonymous name (the message id), protected by iOS file encryption.
    static func store(_ data: Data, id: String, ext: String) -> String? {
        let name = id.replacingOccurrences(of: "/", with: "_") + (ext.isEmpty ? "" : "." + ext)
        let url = mediaDir.appendingPathComponent(name)
        do { try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]); return name } catch { return nil }
    }

    static func url(_ localName: String) -> URL { mediaDir.appendingPathComponent(localName) }
}
