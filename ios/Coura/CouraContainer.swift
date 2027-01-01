import Foundation

// The .coura container, exactly as Android's CouraContainerCrypto writes and reads it (CPA2 format:
// Argon2id key from the password, then ChaCha20-Poly1305 chunks, see coura-core password_crypto):
// the 36-byte header, then the sealed chunks. The plaintext stream starts with
// [4-byte big-endian length][JSON {"name","mime"}], then the file itself. A file sealed on one
// platform opens on the other.
enum CouraContainer {
    static let chunkSize = 1024 * 1024
    static let headerLength = 36
    static let magic = Data("CPA2".utf8)

    enum Failure: Error { case unreadable, wrongKeyOrCorrupt }

    static func isCoura(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        return (try? h.read(upToCount: 4)) == magic
    }

    // Seals `input` (its name and type in front) into `output`, one chunk in memory at a time.
    static func encrypt(password: String, input: URL, name: String, mime: String, output: URL,
                        progress: (Double) -> Void = { _ in }) throws {
        guard let reader = try? FileHandle(forReadingFrom: input) else { throw Failure.unreadable }
        defer { try? reader.close() }
        let total = (try? FileManager.default.attributesOfItem(atPath: input.path)[.size] as? Int) ?? 0
        try encrypt(password: password, source: { try reader.read(upToCount: $0) }, total: total, name: name, mime: mime,
                    output: output, progress: progress)
    }

    // Seals a stream (`source` gives up to n bytes, nil or empty at the end): a folder is zipped
    // on the fly into this, never written out in clear.
    static func encrypt(password: String, source: (Int) throws -> Data?, total: Int, name: String, mime: String, output: URL,
                        progress: (Double) -> Void = { _ in }) throws {
        let meta = Data(jsonString(["name": name, "mime": mime]).utf8)
        var prefix = Data()
        prefix.append(contentsOf: withUnsafeBytes(of: UInt32(meta.count).bigEndian, Array.init))
        prefix.append(meta)
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let writer = try FileHandle(forWritingTo: output)
        defer { try? writer.close() }

        let initial = try couraPasswordFileEncryptorNew(password: password, chunkSize: UInt32(chunkSize))
        try writer.write(contentsOf: initial.header)
        let enc = initial.encryptor

        // The logical stream: prefix, then the file. Read one chunk ahead to know which is last.
        var pending = prefix
        var read = 0
        var shown = -1
        func nextChunk() throws -> Data {
            while pending.count < chunkSize, let more = try source(chunkSize), !more.isEmpty {
                pending.append(more)
                read += more.count
                // By whole percents: no redraw for every block read (Android).
                if total > 0 {
                    let pct = Int(Int64(read) * 100 / Int64(total))
                    if pct != shown { shown = pct; progress(Double(pct) / 100) }
                }
            }
            let chunk = pending.prefix(chunkSize)
            pending = pending.dropFirst(chunk.count)
            return Data(chunk)
        }
        var current = try nextChunk()
        while true {
            let next = try nextChunk()
            let isLast = next.isEmpty
            try writer.write(contentsOf: try enc.sealChunk(plaintext: current, isLast: isLast))
            if isLast { break }
            current = next
        }
    }

    // Opens a .coura into `outputDir`, under its original name. Returns that file and its type.
    static func decrypt(password: String, input: URL, outputDir: URL) throws -> (url: URL, name: String, mime: String) {
        guard let reader = try? FileHandle(forReadingFrom: input) else { throw Failure.unreadable }
        defer { try? reader.close() }
        guard let header = try reader.read(upToCount: headerLength), header.count == headerLength,
              header.prefix(4) == magic else { throw Failure.wrongKeyOrCorrupt }
        // chunk_size, big-endian: the last 4 bytes of the header.
        let size = header.suffix(4).reduce(0) { ($0 << 8) | Int($1) }
        let sealedSize = size + 16
        guard let dec = try? couraPasswordFileDecryptorNew(password: password, header: header) else {
            throw Failure.wrongKeyOrCorrupt
        }

        let temp = outputDir.appendingPathComponent(UUID().uuidString)
        FileManager.default.createFile(atPath: temp.path, contents: nil)
        let writer = try FileHandle(forWritingTo: temp)
        var name = "file"
        var mime = "application/octet-stream"
        var metaBuffer: Data? = Data()
        do {
            var current = try reader.read(upToCount: sealedSize) ?? Data()
            while !current.isEmpty {
                let next = try reader.read(upToCount: sealedSize) ?? Data()
                let plain = try dec.openChunk(ciphertextWithTag: current, isLast: next.isEmpty)
                if var buffered = metaBuffer {
                    buffered.append(plain)
                    if buffered.count >= 4 {
                        let metaLen = buffered.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
                        if buffered.count >= 4 + metaLen {
                            let json = (try? JSONSerialization.jsonObject(with: buffered.subdata(in: 4..<(4 + metaLen)))) as? [String: Any]
                            name = (json?["name"] as? String) ?? name
                            mime = (json?["mime"] as? String) ?? mime
                            try writer.write(contentsOf: buffered.subdata(in: (4 + metaLen)..<buffered.count))
                            metaBuffer = nil
                        } else { metaBuffer = buffered }
                    } else { metaBuffer = buffered }
                } else {
                    try writer.write(contentsOf: plain)
                }
                current = next
            }
            try writer.close()
        } catch {
            try? writer.close()
            try? FileManager.default.removeItem(at: temp)
            throw Failure.wrongKeyOrCorrupt
        }
        guard metaBuffer == nil else {
            try? FileManager.default.removeItem(at: temp)
            throw Failure.wrongKeyOrCorrupt
        }
        // Only the last path part of the stored name: a name cannot point outside the folder.
        let safeName = (name as NSString).lastPathComponent.isEmpty ? "file" : (name as NSString).lastPathComponent
        let final = outputDir.appendingPathComponent(safeName)
        try? FileManager.default.removeItem(at: final)
        try FileManager.default.moveItem(at: temp, to: final)
        return (final, safeName, mime)
    }

    // A strong key, as Android's generateStrongKey: 20 characters with at least one lowercase, one
    // uppercase, one digit and one symbol, look-alike characters left out, shuffled.
    static func strongKey(length: Int = 20) -> String {
        let lower = Array("abcdefghijkmnopqrstuvwxyz"), upper = Array("ABCDEFGHJKLMNPQRSTUVWXYZ")
        let digits = Array("23456789"), symbols = Array("!@#$%&*+-=?_")
        let all = lower + upper + digits + symbols
        var g = SystemRandomNumberGenerator()
        var chars = [lower, upper, digits, symbols].map { $0.randomElement(using: &g)! }
        while chars.count < length { chars.append(all.randomElement(using: &g)!) }
        chars.shuffle(using: &g)
        return String(chars)
    }
}
