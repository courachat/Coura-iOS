import Foundation
import CryptoKit
import Security

// What COURA keeps on the phone, encrypted with a key of its own (Android: SQLCipher for the
// database, MediaVault for the files), on top of iOS file protection: conversations, groups,
// channels, links, Signal keys, photos and the files of messages. One key per account, in the
// Keychain of this device only; a file written by an earlier version (plain) still reads, and is
// sealed the next time it is written.
enum Sealed {
    private static let magic = Data("CSE1".utf8)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var keys: [String: SymmetricKey] = [:]

    // The account a file belongs to, from where it is (its space's folder).
    static func space(for url: URL) -> AccountSpace {
        let root = AccountSpace.supportRoot.appendingPathComponent("vault").standardizedFileURL.path + "/"
        let p = url.standardizedFileURL.path
        if p.hasPrefix(root), let id = p.dropFirst(root.count).split(separator: "/").first { return .vault(String(id)) }
        return .primary
    }

    // Nil while the Keychain cannot be read (before the first unlock): nothing is read or written
    // then, and a new key is made only when there truly is none yet.
    static func key(_ space: AccountSpace) -> SymmetricKey? {
        lock.lock(); defer { lock.unlock() }
        if let k = keys[space.id] { return k }
        let name = space.key("coura.storeKey")
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "org.courachat.coura",
                                    kSecAttrAccount as String: name, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        let raw: Data
        if status == errSecSuccess, let d = item as? Data, d.count == 32 { raw = d }
        else if status == errSecItemNotFound {
            raw = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            Keychain.set(raw, for: name)
            guard Keychain.get(name) == raw else { return nil }
        } else { return nil }
        let k = SymmetricKey(data: raw)
        keys[space.id] = k
        return k
    }

    // The account left the phone: its key goes, what it sealed can no longer be read.
    static func forget(_ space: AccountSpace) {
        lock.lock(); keys[space.id] = nil; lock.unlock()
        Keychain.delete(space.key("coura.storeKey"))
    }

    static func seal(_ data: Data, for url: URL) -> Data? {
        guard let k = key(space(for: url)), let box = try? AES.GCM.seal(data, using: k), let combined = box.combined else { return nil }
        return magic + combined
    }

    static func open(_ data: Data, for url: URL) -> Data? {
        guard data.starts(with: magic) else { return data }
        guard let k = key(space(for: url)), let box = try? AES.GCM.SealedBox(combined: data.dropFirst(magic.count)) else { return nil }
        return try? AES.GCM.open(box, using: k)
    }

    static func isSealed(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        return (try? h.read(upToCount: 4)) == magic
    }

    // Secrets kept in an account's settings (a channel's keys, messages waiting to go out), sealed
    // like its files; an older plain value still reads.
    static func inDefaults(_ data: Data, space: AccountSpace = .current) -> Data? { seal(data, for: space.dir) }
    static func fromDefaults(_ data: Data?, space: AccountSpace = .current) -> Data? { data.flatMap { open($0, for: space.dir) } }

    static func write(_ data: Data, to url: URL) throws {
        guard let sealed = seal(data, for: url) else { throw CocoaError(.fileWriteUnknown) }
        try sealed.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func read(_ url: URL) -> Data? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return open(d, for: url)
    }
}
