import Foundation

// The account of this phone: its identity comes from the recovery code through coura-core, exactly
// as on Android (same code format, same derivation), so a code made on one platform restores the
// same ID on the other.
@MainActor
final class Account: ObservableObject {
    // Where this account keeps its keys, files and settings.
    let space: AccountSpace
    @Published private(set) var couraId: String? = nil
    @Published private(set) var pubkeyHex: String? = nil
    // The name shown on my profile (Android MyDisplayName: 32 characters at most), kept on the phone.
    @Published var displayName: String {
        didSet { space.defaults.set(displayName, forKey: "coura.displayName") }
    }
    static let displayNameMax = 32
    // Signal keys and sessions kept by coura-core (KeyStore.swift).
    let store: FileKeyValueStore

    private enum Key {
        static let privkey = "coura.privkey"
        static let pubkey = "coura.pubkey"
        static let couraId = "coura.id"
        static let recoveryCode = "coura.recovery"
    }

    // Same alphabet as Android (no 0/O, 1/I): 48 characters in 12 groups of 4. 32 symbols divide 256,
    // so taking a byte modulo 32 is unbiased.
    private static let recoveryChars = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")

    init(space: AccountSpace = .current) {
        self.space = space
        store = space.run { FileKeyValueStore() }
        displayName = space.defaults.string(forKey: "coura.displayName") ?? ""
        couraId = Keychain.string(space.key(Key.couraId))
        pubkeyHex = Keychain.string(space.key(Key.pubkey))
    }

    var hasAccount: Bool { couraId != nil }
    // A new ID was just generated: its code is shown before home (Android consumeShowRegeneratedId).
    @Published var showRegeneratedCode = false
    // A new account being made: its code, shown with its ID before home.
    @Published var onboardingCode: String?
    // The last publishing result of this account's directory entry and keys (read by the UI tests).
    @Published var publishStatus = "Publishing…"
    var recoveryCode: String? { Keychain.string(space.key(Key.recoveryCode)) }
    // Read from the Keychain only when needed (signing, encrypting), never kept in a property.
    func privateKey() -> Data? { Keychain.get(space.key(Key.privkey)) }

    static func newRecoveryCode() -> String {
        var bytes = [UInt8](repeating: 0, count: 48)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let raw = String(bytes.map { recoveryChars[Int($0) % recoveryChars.count] })
        return format(raw)
    }

    // Letters and digits only, in capitals, in groups of 4: how a typed or pasted code is kept.
    static func format(_ input: String) -> String {
        let clean = input.uppercased().filter { $0.isLetter || $0.isNumber }
        var groups: [String] = []
        var current = ""
        for c in clean {
            current.append(c)
            if current.count == 4 { groups.append(current); current = "" }
        }
        if !current.isEmpty { groups.append(current) }
        return groups.joined(separator: "-")
    }

    static func isComplete(_ code: String) -> Bool {
        code.filter { $0.isLetter || $0.isNumber }.count == 48
    }

    // Derives the identity from the code (Argon2id: about a second, off the main thread) and keeps
    // it. Used for a new account (with a fresh code) and to recover one.
    func open(withCode code: String) async throws {
        let formatted = Account.format(code)
        let identity = try await Task.detached(priority: .userInitiated) {
            try couraDeriveIdentityFromRecoveryCode(code: formatted)
        }.value
        Keychain.set(identity.privkey, for: space.key(Key.privkey))
        Keychain.setString(identity.pubkeyHex, for: space.key(Key.pubkey))
        Keychain.setString(identity.couraId, for: space.key(Key.couraId))
        Keychain.setString(formatted, for: space.key(Key.recoveryCode))
        pubkeyHex = identity.pubkeyHex
        couraId = identity.couraId
    }

    // Everything of this account leaves the phone.
    func erase() {
        for key in [Key.privkey, Key.pubkey, Key.couraId, Key.recoveryCode] { Keychain.delete(space.key(key)) }
        store.eraseAll()
        displayName = ""
        couraId = nil
        pubkeyHex = nil
    }
}
