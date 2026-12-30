import SwiftUI
import Combine

// Two accounts on one phone, as Android's AccountManager and ActiveAccountState: both stay
// connected (each reads, decrypts and answers its own messages, and keeps its keys published), the
// one on screen is switched at once. "Accounts share nothing": each has its own space (AccountSpace).

// One account's objects: its identity and stores, made in its own space.
@MainActor
final class AccountSession: ObservableObject, Identifiable {
    let space: AccountSpace
    let account: Account
    let chats: ChatStore
    let groups: GroupStore
    let settings: AppSettings
    nonisolated var id: String { space.id }

    init(_ space: AccountSpace) {
        self.space = space
        account = Account(space: space)
        chats = space.run { ChatStore() }
        groups = space.run { GroupStore() }
        settings = space.run { AppSettings.shared }
    }
}

@MainActor
final class Accounts: ObservableObject {
    static let shared = Accounts()
    static let maxAccounts = 2

    // The accounts added after the first one (in their vaults), with the name given to each.
    struct Entry: Codable, Equatable { var id: String; var label: String? }
    private static let listKey = "coura.vault.accounts"
    private static let shownKey = "coura.vault.shown"
    private static let primaryLabelKey = "coura.vault.label.primary"
    private static let fm = FileManager.default

    @Published private(set) var vaults: [Entry]
    @Published private(set) var shown: AccountSession
    private var sessions: [String: AccountSession] = [:]
    private var watch: AnyCancellable?

    private init() {
        let d = UserDefaults.standard
        var list = d.data(forKey: Self.listKey).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) }
        if list == nil { list = Self.migrateOldVaults(); Self.save(list ?? []) }
        vaults = list ?? []
        let primary = AccountSession(.primary)
        sessions["primary"] = primary
        shown = primary
        let wanted = d.string(forKey: Self.shownKey) ?? "primary"
        if wanted != "primary", vaults.contains(where: { $0.id == wanted }) {
            let s = session(wanted)
            if s.account.hasAccount { shown = s }
        } else if !primary.account.hasAccount, let first = vaults.first {
            shown = session(first.id)
        }
        AccountSpace.displayed = shown.space
        // The first account appearing or leaving (created, recovered, destroyed) changes the list.
        watch = primary.account.$couraId.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.objectWillChange.send() }
    }

    // Every account on this phone: the first one (if it has an identity), then the others.
    var ids: [String] { (session("primary").account.hasAccount ? ["primary"] : []) + vaults.map(\.id) }
    var all: [AccountSession] { (["primary"] + vaults.map(\.id)).map { session($0) } }
    var hasMultiple: Bool { ids.count > 1 }

    func session(_ id: String) -> AccountSession {
        if let s = sessions[id] { return s }
        let s = AccountSession(id == "primary" ? .primary : .vault(id))
        sessions[id] = s
        return s
    }

    // The name each account was given when added (Android getLabel), else a neutral one.
    func label(_ id: String) -> String {
        let given = id == "primary" ? UserDefaults.standard.string(forKey: Self.primaryLabelKey) : vaults.first { $0.id == id }?.label
        if let given, !given.trimmingCharacters(in: .whitespaces).isEmpty { return given }
        if id == "primary" { return String(localized: "Main account", bundle: AppLanguage.bundle) }
        return String(format: String(localized: "Account %@", bundle: AppLanguage.bundle), session(id).account.couraId ?? id)
    }

    // The account on screen changes at once; nothing restarts (Android ActiveAccountState.switchTo).
    func switchTo(_ id: String) {
        guard id != shown.id else { return }
        if CallSession.shared.active || GroupCallEngine.shared.active {
            Toast.shared.show(String(localized: "Finish the call before switching accounts", bundle: AppLanguage.bundle)); return
        }
        let s = session(id)
        Notifier.shared.openConversation = nil
        AccountSpace.displayed = s.space
        shown = s
        UserDefaults.standard.set(id, forKey: Self.shownKey)
    }

    // A new account's place, before its identity is made (create or recover). Nil at the limit.
    func addVault(label: String) -> AccountSession? {
        guard ids.count < Self.maxAccounts else { return nil }
        var bytes = [UInt8](repeating: 0, count: 4)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let id = bytes.map { String(format: "%02x", $0) }.joined()
        vaults.append(Entry(id: id, label: label.trimmingCharacters(in: .whitespaces)))
        Self.save(vaults)
        return session(id)
    }

    // A recovered account already on this phone: refused (Android account_already_added).
    func isDuplicate(_ s: AccountSession) -> Bool {
        guard let mine = s.account.couraId else { return false }
        return ids.contains { $0 != s.id && session($0).account.couraId == mine }
    }

    // An account that left the phone (destroyed, or added then refused): its place is freed and the
    // other one shows. The first account's place stays (empty) for the next one.
    func removed(_ id: String) {
        pendingCalls[id] = nil
        if id != "primary" {
            vaults.removeAll { $0.id == id }
            Self.save(vaults)
            sessions[id] = nil
            UserDefaults.standard.removePersistentDomain(forName: "coura.space." + id)
            try? Self.fm.removeItem(at: AccountSpace.vault(id).dir)
            AccountSpace.dropVault(id)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.primaryLabelKey)
        }
        if shown.id == id {
            let next = ids.first ?? "primary"
            let s = session(next)
            AccountSpace.displayed = s.space
            shown = s
            UserDefaults.standard.set(next, forKey: Self.shownKey)
        }
        objectWillChange.send()
    }

    private static func save(_ list: [Entry]) {
        if let d = try? JSONEncoder().encode(list) { UserDefaults.standard.set(d, forKey: listKey) }
    }

    // Accounts put away by earlier versions (files in vault/<id>, settings in defaults.plist): their
    // settings go to the account's own suite; files and Keychain names stay where they are.
    private static func migrateOldVaults() -> [Entry] {
        let root = AccountSpace.supportRoot.appendingPathComponent("vault")
        guard let ids = try? fm.contentsOfDirectory(atPath: root.path) else { return [] }
        struct Old: Codable { var id: String; var name: String }
        return ids.sorted().compactMap { id in
            let dir = root.appendingPathComponent(id)
            guard let j = try? Data(contentsOf: dir.appendingPathComponent("vault.json")),
                  let old = try? JSONDecoder().decode(Old.self, from: j) else { return nil }
            let plist = dir.appendingPathComponent("defaults.plist")
            if let d = try? Data(contentsOf: plist),
               let values = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any],
               let suite = UserDefaults(suiteName: "coura.space." + id) {
                for (k, v) in values { suite.set(v, forKey: k) }
                try? fm.removeItem(at: plist)
            }
            try? fm.removeItem(at: dir.appendingPathComponent("vault.json"))
            return Entry(id: id, label: old.name == id ? nil : old.name)
        }
    }

    // MARK: calls for the account not on screen

    // Its call signals wait here a moment: "Incoming call" names the account; switching to it hands
    // them to the call screen, which answers as that account (the caller rings for 30 s).
    private var pendingCalls: [String: [(from: String, payload: [String: Any], at: Date)]] = [:]

    func backgroundCallSignal(_ space: AccountSpace, from: String, payload: [String: Any]) {
        let t = payload["type"] as? String ?? ""
        if t == "group-call-join", let gid = payload["groupId"] as? String, let g = session(space.id).groups.group(gid), g.members.contains(from),
           !ChatLock.shared.isLocked(gid) {
            Notifier.shared.groupCall(gid, name: g.name, video: payload["callType"] as? String == "video")
            return
        }
        guard !t.hasPrefix("group-"), !t.hasPrefix("call-link-") else { return }
        var list = (pendingCalls[space.id] ?? []).filter { Date().timeIntervalSince($0.at) < 60 }
        if t == "call-offer" {
            guard BlockList.shared.contacts[from] == nil, !ChatLock.shared.isLocked(from) else { return }
            list = []
            let name = session(space.id).chats.conversation(from)?.name ?? from
            Notifier.shared.incomingCallOther(peer: from, name: name, video: payload["callType"] as? String == "video")
        }
        list.append((from, payload, Date()))
        pendingCalls[space.id] = Array(list.suffix(200))
    }

    func replayCallSignals(for id: String) {
        guard let list = pendingCalls.removeValue(forKey: id) else { return }
        for s in list where Date().timeIntervalSince(s.at) < 60 { CallEngine.shared.handle(from: s.from, payload: s.payload) }
    }
}

// Settings → Add an account / Switch account (Android AccountManagementScreen).
struct AccountsView: View {
    @ObservedObject private var accounts = Accounts.shared
    // nil | "create" | "recover": the back arrow returns from a form to the two choices first.
    @State private var mode: String?
    @State private var busy = false
    @State private var switching = false
    @State private var label = ""
    @State private var code = ""
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let multiple = accounts.hasMultiple
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { if mode != nil { mode = nil; error = nil } else { dismiss() } } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .disabled(busy)
                .accessibilityIdentifier("back")
                (multiple ? Text("Switch account") : mode == "create" ? Text("Create a new account")
                    : mode == "recover" ? Text("Recover an existing account") : Text("Add an account"))
                    .font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite).padding(.leading, 4)
                Spacer()
            }
            .padding(.horizontal, 4).padding(.vertical, 8)
            .background(Palette.bgDark2)
            Rectangle().fill(Palette.border).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if multiple { switcher }
                    else if mode == "create" { form(recover: false) }
                    else if mode == "recover" { form(recover: true) }
                    else { choices }
                }
                .padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .overlay {
            if busy {
                ZStack {
                    Palette.bgDark.ignoresSafeArea()
                    VStack(spacing: 16) {
                        ProgressView().tint(Palette.appAccent).scaleEffect(1.3)
                        Text("Creating…").font(roboto(15)).foregroundStyle(Palette.settingsSubText)
                    }
                }
            }
        }
    }

    private func hero(_ icon: String, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon).font(.system(size: 20)).foregroundStyle(Palette.appAccent)
                .frame(width: 44, height: 44).background(Circle().fill(Palette.appAccent.opacity(0.14)))
            Text(text).font(roboto(14)).foregroundStyle(Palette.textMuted).lineSpacing(3)
        }
        .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 6)
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 12) {
            hero("person.badge.plus", "Add a second account — for example a personal one and a work one, each with its own conversations, fully separate.")
            InfoCard {
                option("person.badge.plus", "Create a new account", "A new ID and a new recovery code, separate from your current account.") { mode = "create" }
                    .accessibilityIdentifier("addAccountCreate")
                Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 56)
                option("key", "Recover an existing account", "With its 48-character recovery code.") { mode = "recover" }
                    .accessibilityIdentifier("addAccountRecover")
            }
        }
    }

    private var switcher: some View {
        VStack(alignment: .leading, spacing: 10) {
            hero("person.2", "Choose which account to show — both stay connected in the background, so you don't miss anything on the other one.")
            ForEach(accounts.ids, id: \.self) { id in
                let s = accounts.session(id)
                let active = id == accounts.shown.id
                InfoCard {
                    Button {
                        guard !active else { return }
                        switching = true
                        accounts.switchTo(id)
                    } label: {
                        HStack(spacing: 14) {
                            ProfileAvatar(id: s.account.couraId ?? id, name: s.account.displayName, size: 44, fontSize: 15,
                                          photoKey: active ? ProfilePhotos.myKey : nil)
                            Text(accounts.label(id)).font(roboto(17, active ? .semibold : .regular)).foregroundStyle(Palette.textWhite)
                            Spacer()
                            if active {
                                Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                                    .frame(width: 24, height: 24).background(Circle().fill(Palette.appAccent))
                            }
                        }
                        .padding(.horizontal, 16).padding(.vertical, 14).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("account-" + id)
                }
            }
            if switching {
                HStack(spacing: 10) {
                    ProgressView().tint(Palette.appAccent)
                    Text("Switching…").font(roboto(15)).foregroundStyle(Palette.settingsSubText)
                }
                .padding(.horizontal, 32).padding(.vertical, 16)
            }
        }
    }

    private func form(recover: Bool) -> some View {
        let ready = !label.trimmingCharacters(in: .whitespaces).isEmpty && (!recover || !code.isEmpty) && !busy
        return VStack(alignment: .leading, spacing: 0) {
            hero(recover ? "key" : "person.badge.plus", recover ? "With its 48-character recovery code." : "A new ID and a new recovery code, separate from your current account.")
            InfoSectionTitle(text: "Account name")
            field(text: $label, placeholder: "Work, Personal…", isMono: false, id: "accountName")
            if recover {
                InfoSectionTitle(text: "Recovery code of this account")
                field(text: $code, placeholder: "A3K9-MX2P-7BNQ-…", isMono: true, id: "accountCode")
                    .onChange(of: code) { _, v in
                        let clean = String(v.uppercased().filter { $0.isLetter || $0.isNumber }.prefix(48))
                        let formatted = Account.format(clean)
                        if formatted != v { code = formatted }
                        error = nil
                    }
            }
            if let error {
                Text(LocalizedStringKey(error)).font(roboto(13)).foregroundStyle(Palette.danger).padding(.horizontal, 20).padding(.top, 8)
            }
            Button { if recover { doRecover() } else { doCreate() } } label: {
                (recover ? Text("Recover") : Text("Create")).font(roboto(15, .semibold)).foregroundStyle(.white.opacity(ready ? 1 : 0.8))
                    .frame(maxWidth: .infinity).padding(.vertical, 14)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Palette.appAccent.opacity(ready ? 1 : 0.35)))
            }
            .disabled(!ready)
            .padding(.horizontal, 16).padding(.top, 24)
            .accessibilityIdentifier("accountSubmit")
        }
        .onChange(of: label) { _, _ in error = nil }
    }

    private func field(text: Binding<String>, placeholder: String, isMono: Bool, id: String) -> some View {
        ZStack(alignment: .leading) {
            if text.wrappedValue.isEmpty {
                Text(LocalizedStringKey(placeholder)).font(isMono ? mono(15) : roboto(15)).foregroundStyle(Palette.textMuted)
            }
            TextField("", text: text, axis: isMono ? .vertical : .horizontal)
                .font(isMono ? mono(15) : roboto(15)).foregroundStyle(Palette.textWhite).tint(Palette.appAccent)
                .lineLimit(isMono ? 3 : 1)
                .textInputAutocapitalization(isMono ? TextInputAutocapitalization.characters : TextInputAutocapitalization.sentences).autocorrectionDisabled(isMono || AccountSpace.current.defaults.object(forKey: "coura.pref.incognitoKeyboard") as? Bool ?? true)
                .disabled(busy)
                .accessibilityIdentifier(id)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(scheme == .dark ? Palette.surfaceBg : .white))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Palette.border, lineWidth: 1))
        .padding(.horizontal, 16)
    }

    private func option(_ icon: String, _ title: LocalizedStringKey, _ body: LocalizedStringKey, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon).font(.system(size: 18)).foregroundStyle(Palette.appAccent).frame(width: 26)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(roboto(16)).foregroundStyle(Palette.textWhite)
                    Text(body).font(roboto(13)).foregroundStyle(Palette.textMuted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(16).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // A brand new account: its code and ID show first, then its name (as the first account's).
    private func doCreate() {
        guard let s = accounts.addVault(label: label) else { error = "Can't add this account (limit reached)."; return }
        busy = true
        let newCode = Account.newRecoveryCode()
        Task {
            do {
                try await s.account.open(withCode: newCode)
                s.account.onboardingCode = newCode
                accounts.switchTo(s.id)
            } catch {
                accounts.removed(s.id)
                busy = false
                self.error = "Something went wrong. Try again."
            }
        }
    }

    // An existing account: its keys from the code, straight in, its backup offered (Android
    // AccountRecoverForm); the phone that had it is destroyed, as with any recovery.
    private func doRecover() {
        guard Account.isComplete(code) else { error = "Invalid code — 48 characters required"; return }
        guard let s = accounts.addVault(label: label) else { error = "This account is already added, or the limit is reached."; return }
        busy = true
        let typed = code
        Task {
            do {
                try await s.account.open(withCode: typed)
                if accounts.isDuplicate(s) {
                    s.account.erase()
                    accounts.removed(s.id)
                    busy = false
                    error = "This account is already added, or the limit is reached."
                    return
                }
                s.space.defaults.set(true, forKey: "coura.backup.offer")
                // This device becomes the account's only one (the marker goes out at the next check).
                ActiveDevice.claim(s.space.defaults)
                // Its channels come back from the relays (§9).
                ChannelBackup.markRestore(s.space.defaults)
                s.space.run { GroupRecovery.markRestored() }
                accounts.switchTo(s.id)
                let rid = s.account.couraId ?? ""
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    Toast.shared.show(String(format: String(localized: "✅ Account recovered: %@", bundle: AppLanguage.bundle), rid))
                }
                Task.detached { _ = await RemoteWipeView.sendCommand(code: typed, excludeDevice: DeviceId.current) { _ in } }
            } catch {
                accounts.removed(s.id)
                busy = false
                self.error = "Invalid code — 48 characters required"
            }
        }
    }
}
