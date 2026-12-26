import Foundation

// Where coura-core keeps the Signal keys and sessions it asks the app to store (the KeyValueStore
// callback). For now a single file in Application Support, written atomically and protected by iOS
// file encryption until the phone is first unlocked; the encrypted database (SQLCipher) replaces it
// with the rest of the storage.
final class FileKeyValueStore: KeyValueStore {
    private let url: URL
    private let lock = NSLock()
    private var values: [String: Data]

    init(name: String = "core-store.json") {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent(name)
        if let data = try? Data(contentsOf: url),
           let stored = try? JSONDecoder().decode([String: Data].self, from: data) {
            values = stored
        } else {
            values = [:]
        }
    }

    private func save() throws {
        let data = try JSONEncoder().encode(values)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func get(key: String) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        return values[key]
    }

    func set(key: String, value: Data) throws {
        lock.lock(); defer { lock.unlock() }
        values[key] = value
        // A failed write is retried with the next one; the values stay in memory meanwhile.
        try? save()
    }

    func delete(key: String) throws {
        lock.lock(); defer { lock.unlock() }
        values.removeValue(forKey: key)
        // A failed write is retried with the next one; the values stay in memory meanwhile.
        try? save()
    }

    func listKeys(prefix: String) throws -> [String] {
        lock.lock(); defer { lock.unlock() }
        return values.keys.filter { $0.hasPrefix(prefix) }.sorted()
    }

    // Everything of the account leaves the phone (account erased).
    func eraseAll() {
        lock.lock(); defer { lock.unlock() }
        values = [:]
        try? FileManager.default.removeItem(at: url)
    }
}
