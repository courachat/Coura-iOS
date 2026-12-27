import SwiftUI

// Two accounts on one phone (Android AccountManager), "accounts share nothing": each account's
// files, settings and keys live in their own vault. The account in use has its data in the usual
// places; the other one's is put away under Application Support/vault/<id> (files and settings) and
// in the Keychain under its own names (keys). Switching puts the current one away, brings the other
// back, and COURA restarts on it. The account put away receives nothing until it is back.
@MainActor
enum AccountVault {
    static let maxAccounts = 2
    private static let fm = FileManager.default
    private static let accountKeys = ["coura.privkey", "coura.pubkey", "coura.id", "coura.recovery"]
    // Device-bound, never per account: the app lock, the device id, airplane mode, the vault itself.
    private static let globalPrefixes = ["coura.lock.", "coura.deviceId", "coura.vault.", "coura.airplane", "coura.tor."]

    private static var support: URL { fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0] }
    private static var vaultRoot: URL { support.appendingPathComponent("vault") }
    private static func dir(_ id: String) -> URL { vaultRoot.appendingPathComponent(id) }

    struct Stored: Codable { var id: String; var name: String }

    // Accounts put away, with the name each one showed.
    static var stored: [Stored] {
        guard let ids = try? fm.contentsOfDirectory(atPath: vaultRoot.path) else { return [] }
        return ids.compactMap { id in
            guard let d = try? Data(contentsOf: dir(id).appendingPathComponent("vault.json")) else { return nil }
            return try? JSONDecoder().decode(Stored.self, from: d)
        }
    }

    private static func isGlobal(_ key: String) -> Bool { globalPrefixes.contains { key.hasPrefix($0) } }

    // The current account's data into its vault; the usual places left empty.
    private static func stash(_ account: Account) throws {
        guard let id = account.couraId else { return }
        let target = dir(id)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        for name in (try? fm.contentsOfDirectory(atPath: support.path)) ?? [] where name != "vault" && name != "tor" {
            let to = target.appendingPathComponent(name)
            try? fm.removeItem(at: to)
            try fm.moveItem(at: support.appendingPathComponent(name), to: to)
        }
        var defaults: [String: Any] = [:]
        for (k, v) in UserDefaults.standard.dictionaryRepresentation() where k.hasPrefix("coura.") && !isGlobal(k) {
            defaults[k] = v
            UserDefaults.standard.removeObject(forKey: k)
        }
        let plist = try PropertyListSerialization.data(fromPropertyList: defaults, format: .binary, options: 0)
        try plist.write(to: target.appendingPathComponent("defaults.plist"), options: .completeFileProtectionUntilFirstUserAuthentication)
        for k in accountKeys {
            if let d = Keychain.get(k) { Keychain.set(d, for: "coura.vault." + id + "." + k) }
            Keychain.delete(k)
        }
        let name = account.displayName.isEmpty ? id : account.displayName
        try JSONEncoder().encode(Stored(id: id, name: name)).write(to: target.appendingPathComponent("vault.json"))
    }

    // A put-away account back in the usual places.
    private static func unstash(_ id: String) throws {
        let source = dir(id)
        for name in (try? fm.contentsOfDirectory(atPath: source.path)) ?? [] where !["defaults.plist", "vault.json"].contains(name) {
            let to = support.appendingPathComponent(name)
            try? fm.removeItem(at: to)
            try fm.moveItem(at: source.appendingPathComponent(name), to: to)
        }
        if let d = try? Data(contentsOf: source.appendingPathComponent("defaults.plist")),
           let defaults = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any] {
            for (k, v) in defaults { UserDefaults.standard.set(v, forKey: k) }
        }
        for k in accountKeys {
            if let d = Keychain.get("coura.vault." + id + "." + k) { Keychain.set(d, for: k) }
            Keychain.delete("coura.vault." + id + "." + k)
        }
        try? fm.removeItem(at: source)
        // Watched again from scratch the next time it is put away.
        UserDefaults.standard.removeObject(forKey: "coura.vault.seen." + id)
    }

    // To the other account; COURA restarts on it.
    static func switchTo(_ id: String, account: Account) {
        do {
            try stash(account)
            try unstash(id)
            UserDefaults.standard.synchronize()
            exit(0)
        } catch {
            Toast.shared.show("Something went wrong. Try again.")
        }
    }

    // A second account: the current one is put away and COURA restarts on its welcome screen, where
    // the new one is created or recovered.
    static func addAccount(account: Account) {
        guard stored.count + 1 < maxAccounts else { Toast.shared.show("Can't add this account (limit reached)."); return }
        do {
            try stash(account)
            UserDefaults.standard.synchronize()
            exit(0)
        } catch {
            Toast.shared.show("Something went wrong. Try again.")
        }
    }

    // The account put away is not running, but its mailbox is watched on the relays with its public
    // key (kept in the Keychain under its vault name): something new for it is announced, so nothing
    // is missed while the other account is shown. Opening it needs switching to it.
    static func watchOthers() async {
        guard !Net.blocked else { return }
        for s in stored {
            guard let pub = Keychain.string("coura.vault." + s.id + ".coura.pubkey") else { continue }
            let key = "coura.vault.seen." + s.id
            let now = Int(Date().timeIntervalSince1970)
            guard let since = UserDefaults.standard.object(forKey: key) as? Int else { UserDefaults.standard.set(now, forKey: key); continue }
            let events = await RelayPool().query(["kinds": [1059], "#p": [pub], "since": since + 1], timeout: 6)
            let newest = events.compactMap { $0["created_at"] as? Int }.filter { $0 > since }.max()
            guard let newest else { continue }
            UserDefaults.standard.set(newest, forKey: key)
            Notifier.shared.otherAccount(id: s.id, name: s.name)
        }
    }

    // "Destroy all accounts": every account put away goes too, its files and its Keychain keys.
    static func destroyStored() {
        for s in stored {
            for k in accountKeys { Keychain.delete("coura.vault." + s.id + "." + k) }
            UserDefaults.standard.removeObject(forKey: "coura.vault.seen." + s.id)
            try? fm.removeItem(at: dir(s.id))
        }
    }

    // Destroying the current account while another is put away: that one comes back.
    static func bringBackAfterWipe() {
        guard let other = stored.first else { return }
        try? unstash(other.id)
    }
}

// Settings → Add an account / Switch account (Android AccountManagementScreen).
struct AccountsView: View {
    @EnvironmentObject var account: Account
    @State private var confirm: AccountVault.Stored?
    @State private var adding = false

    var body: some View {
        let others = AccountVault.stored
        VStack(spacing: 0) {
            PageHeader(title: others.isEmpty ? "Add an account" : "Switch account")
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(others.isEmpty ? "Add a second account — for example a personal one and a work one, each with its own conversations, fully separate."
                                        : "Switching accounts signs you out of the current one first — keep both recovery codes saved before switching for the first time.")
                        .font(roboto(14)).foregroundStyle(Palette.textMuted).lineSpacing(3).padding(.horizontal, 20).padding(.top, 18)
                    InfoCard {
                        accountRow(id: account.couraId ?? "", name: account.displayName, current: true)
                        ForEach(others, id: \.id) { o in
                            Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 70)
                            accountRow(id: o.id, name: o.name, current: false).onTapGesture { confirm = o }
                        }
                    }
                    if others.isEmpty {
                        InfoCard {
                            option("Create a new account", "A new ID and a new recovery code, separate from your current account.") { adding = true }
                            Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 16)
                            option("Recover an existing account", "With its 48-character recovery code.") { adding = true }
                        }
                    }
                }
                .padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .overlay {
            if let o = confirm {
                MaterialAlert(title: "Switch account", confirm: "Continue", titleSize: 17, onDismiss: { confirm = nil },
                              onConfirm: { confirm = nil; AccountVault.switchTo(o.id, account: account) }) {
                    Text("COURA will restart").font(roboto(14)).foregroundStyle(Palette.textMuted)
                }
            }
            if adding {
                MaterialAlert(title: "Add an account", confirm: "Continue", titleSize: 17, onDismiss: { adding = false },
                              onConfirm: { adding = false; AccountVault.addAccount(account: account) }) {
                    Text("COURA will restart").font(roboto(14)).foregroundStyle(Palette.textMuted)
                }
            }
        }
    }

    private func accountRow(id: String, name: String, current: Bool) -> some View {
        HStack(spacing: 14) {
            ProfileAvatar(id: id, name: name, size: 40, fontSize: 14, photoKey: current ? ProfilePhotos.myKey : nil)
            VStack(alignment: .leading, spacing: 2) {
                Text(name.isEmpty ? String(localized: "Main account", bundle: AppLanguage.bundle) : name).font(roboto(16, .medium)).foregroundStyle(Palette.textWhite)
                Text(id).font(mono(12)).foregroundStyle(Palette.textMuted)
            }
            Spacer()
            if current { Image(systemName: "checkmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.appAccent) }
        }
        .padding(.horizontal, 16).padding(.vertical, 12).contentShape(Rectangle())
    }

    private func option(_ title: LocalizedStringKey, _ body: LocalizedStringKey, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(roboto(16)).foregroundStyle(Palette.textWhite)
                Text(body).font(roboto(13)).foregroundStyle(Palette.textMuted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
