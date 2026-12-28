import Foundation

// Where one account keeps everything (Android: one database and one settings file per account,
// "accounts share nothing"). The first account uses the usual places: the Application Support
// root, the standard settings and the Keychain names as they are. A second one lives in its vault:
// Application Support/vault/<id>, its own settings suite and the Keychain names "coura.vault.<id>.…".
//
// Each account's session runs bound to its space (`bound`, a task-local value), so the stores and
// settings it reaches through `current` are its own, even while the other account is on screen.
// Code with no binding (the screens) reaches the account on screen (`displayed`).
final class AccountSpace: @unchecked Sendable, Identifiable {
    let id: String
    let dir: URL
    let defaults: UserDefaults
    let keyPrefix: String
    private let lock = NSLock()
    private var objects: [ObjectIdentifier: AnyObject] = [:]

    private init(id: String, dir: URL, defaults: UserDefaults, keyPrefix: String) {
        self.id = id
        self.dir = dir
        self.defaults = defaults
        self.keyPrefix = keyPrefix
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    static let supportRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    // The phone's own settings, never an account's (they stay in the standard preferences).
    static let phonePrefixes = ["coura.lock.", "coura.deviceId", "coura.vault.", "coura.airplane", "coura.tor."]
    static func isPhoneKey(_ k: String) -> Bool { phonePrefixes.contains { k.hasPrefix($0) } }
    static let primary = AccountSpace(id: "primary", dir: supportRoot,
                                      defaults: SealedDefaults(dir: supportRoot, legacy: .standard, legacyKeys: { $0.hasPrefix("coura.") && !isPhoneKey($0) }),
                                      keyPrefix: "")

    private static let registryLock = NSLock()
    private static var secondaries: [String: AccountSpace] = [:]
    nonisolated(unsafe) private static var shown: AccountSpace = primary

    // A put-away account's space, the same object each time.
    static func vault(_ id: String) -> AccountSpace {
        registryLock.lock(); defer { registryLock.unlock() }
        if let s = secondaries[id] { return s }
        let dir = supportRoot.appendingPathComponent("vault").appendingPathComponent(id)
        let s = AccountSpace(id: id, dir: dir,
                             defaults: SealedDefaults(dir: dir, legacy: UserDefaults(suiteName: "coura.space." + id), legacyKeys: { _ in true }),
                             keyPrefix: "coura.vault." + id + ".")
        secondaries[id] = s
        return s
    }

    // Forgets a vault's objects (the account left the phone, or moved to the usual places).
    static func dropVault(_ id: String) {
        registryLock.lock(); defer { registryLock.unlock() }
        secondaries[id] = nil
    }

    @TaskLocal static var bound: AccountSpace?

    // The account on screen.
    static var displayed: AccountSpace {
        get { registryLock.lock(); defer { registryLock.unlock() }; return shown }
        set { registryLock.lock(); shown = newValue; registryLock.unlock() }
    }

    // The account this code works for: the session's own when bound, else the one on screen.
    static var current: AccountSpace { bound ?? displayed }
    static var defaults: UserDefaults { current.defaults }

    var isDisplayed: Bool { AccountSpace.displayed === self }

    // This account's copy of a store: made once, bound to this space while it is made so that it
    // keeps its own files and settings.
    func object<T: AnyObject>(_ type: T.Type, _ make: () -> T) -> T {
        lock.lock()
        if let o = objects[ObjectIdentifier(type)] as? T { lock.unlock(); return o }
        lock.unlock()
        let made = AccountSpace.$bound.withValue(self) { make() }
        lock.lock(); defer { lock.unlock() }
        if let o = objects[ObjectIdentifier(type)] as? T { return o }
        objects[ObjectIdentifier(type)] = made
        return made
    }

    // Runs work for this account (its stores, settings and files).
    func run<T>(_ work: () throws -> T) rethrows -> T { try AccountSpace.$bound.withValue(self) { try work() } }
    @MainActor func perform<T>(_ work: @MainActor () async throws -> T) async rethrows -> T { try await AccountSpace.$bound.withValue(self) { try await work() } }

    // This account's Keychain names.
    func key(_ name: String) -> String { keyPrefix + name }
    func privateKey() -> Data? { Keychain.get(key("coura.privkey")) }
}
