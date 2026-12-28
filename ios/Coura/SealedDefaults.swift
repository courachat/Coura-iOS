import Foundation

// An account's settings and small records (call log, poll votes, security codes of contacts,
// channel receipts, per-conversation looks…), kept in one file sealed with the account's key
// (Sealed) instead of iOS's plain preferences file: Android keeps them in its SQLCipher database.
// It is a UserDefaults for the rest of the app (and for @AppStorage), so nothing else changes.
// The phone's own settings (app lock, device id, accounts list, airplane mode, Tor, clock) stay in
// the standard preferences, as before.
final class SealedDefaults: UserDefaults {
    private let fileURL: URL
    // Where the values lived before (migrated once, then removed there), and which of them.
    private var legacy: UserDefaults?
    private let legacyKeys: (String) -> Bool
    private var values: [String: Any] = [:]
    private var loaded = false
    // The file is there but cannot be read now (Keychain locked): never overwritten then.
    private var unreadable = false
    private let lock = NSRecursiveLock()

    init(dir: URL, legacy: UserDefaults?, legacyKeys: @escaping (String) -> Bool) {
        fileURL = dir.appendingPathComponent("prefs.sealed")
        self.legacy = legacy
        self.legacyKeys = legacyKeys
        // A suite of its own that is never used: everything goes through the overrides below.
        super.init(suiteName: "coura.sealedPrefs.unused")!
    }

    // Read on first use (not while the account's space is being made: the key comes from it).
    private func load() {
        guard !loaded else { return }
        loaded = true
        if FileManager.default.fileExists(atPath: fileURL.path) {
            if let d = Sealed.read(fileURL),
               let v = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any] { values = v }
            else { unreadable = true }
        }
        // Values of an earlier version, from the plain preferences: moved here once.
        if !unreadable, let old = legacy {
            legacy = nil
            var moved = false
            for (k, v) in old.dictionaryRepresentation() where legacyKeys(k) {
                if values[k] == nil { values[k] = v }
                old.removeObject(forKey: k)
                moved = true
            }
            if moved { save() }
        }
    }

    // Written off the main thread, once for several changes close together.
    private static let writer = DispatchQueue(label: "coura.sealedPrefs", qos: .utility)
    private var saveScheduled = false
    private func save() {
        guard !unreadable, !saveScheduled else { return }
        saveScheduled = true
        Self.writer.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.saveScheduled = false
            let snapshot = self.values
            self.lock.unlock()
            if let d = try? PropertyListSerialization.data(fromPropertyList: snapshot, format: .binary, options: 0) { try? Sealed.write(d, to: self.fileURL) }
        }
    }

    private func value(_ key: String) -> Any? { lock.lock(); defer { lock.unlock() }; load(); return values[key] }

    private func store(_ value: Any?, _ key: String) {
        lock.lock()
        load()
        // The same value again: nothing to write, nobody to tell.
        if (value == nil && values[key] == nil) || ((value as? NSObject).map { v in (values[key] as? NSObject)?.isEqual(v) == true } ?? false) {
            lock.unlock(); return
        }
        willChangeValue(forKey: key)
        if let value { values[key] = value } else { values[key] = nil }
        save()
        didChangeValue(forKey: key)
        lock.unlock()
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }

    override func object(forKey defaultName: String) -> Any? { value(defaultName) }
    override func value(forKey key: String) -> Any? { value(key) }
    override func set(_ value: Any?, forKey defaultName: String) { store(value, defaultName) }
    override func setValue(_ value: Any?, forKey key: String) { store(value, key) }
    override func removeObject(forKey defaultName: String) { store(nil, defaultName) }
    override func set(_ value: Int, forKey defaultName: String) { store(value, defaultName) }
    override func set(_ value: Float, forKey defaultName: String) { store(value, defaultName) }
    override func set(_ value: Double, forKey defaultName: String) { store(value, defaultName) }
    override func set(_ value: Bool, forKey defaultName: String) { store(value, defaultName) }
    override func set(_ url: URL?, forKey defaultName: String) { store(url?.absoluteString, defaultName) }

    override func string(forKey defaultName: String) -> String? { value(defaultName) as? String }
    override func data(forKey defaultName: String) -> Data? { value(defaultName) as? Data }
    override func array(forKey defaultName: String) -> [Any]? { value(defaultName) as? [Any] }
    override func stringArray(forKey defaultName: String) -> [String]? { value(defaultName) as? [String] }
    override func dictionary(forKey defaultName: String) -> [String: Any]? { value(defaultName) as? [String: Any] }
    override func url(forKey defaultName: String) -> URL? { (value(defaultName) as? String).flatMap(URL.init(string:)) }
    override func bool(forKey defaultName: String) -> Bool {
        switch value(defaultName) {
        case let n as NSNumber: return n.boolValue
        case let s as String: return ["yes", "true", "1"].contains(s.lowercased())
        default: return false
        }
    }
    override func integer(forKey defaultName: String) -> Int {
        switch value(defaultName) {
        case let n as NSNumber: return n.intValue
        case let s as String: return Int(s) ?? 0
        default: return 0
        }
    }
    override func double(forKey defaultName: String) -> Double {
        switch value(defaultName) {
        case let n as NSNumber: return n.doubleValue
        case let s as String: return Double(s) ?? 0
        default: return 0
        }
    }
    override func float(forKey defaultName: String) -> Float { Float(double(forKey: defaultName)) }

    override func dictionaryRepresentation() -> [String: Any] { lock.lock(); defer { lock.unlock() }; load(); return values }
    override func synchronize() -> Bool { true }
    override func register(defaults registrationDictionary: [String: Any]) {}
}
