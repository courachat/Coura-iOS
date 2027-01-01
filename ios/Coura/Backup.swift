import SwiftUI
import UniformTypeIdentifiers

// Conversation backup, as Android's ConversationBackup: one account's history in a single .coura
// file kept wherever the user wants, encrypted (CPA2: Argon2id key from the account's recovery
// code, ChaCha20-Poly1305 chunks), so the file is noise without that code. Inside: a manifest, the
// conversations, groups, channels and settings, and optionally the attachments.
//
// What never goes in, by design (as on Android): disappearing and view-once messages, every
// conversation key (sessions renegotiate), identity secrets (they come from the recovery code),
// device-bound settings (app lock, self-destruct code), and one-time link conversations.
enum ConversationBackupIOS {
    static let format = 1
    static let chunk: UInt32 = 65536
    static let lastKey = "coura.backup.last"

    enum Failure: Error { case wrongCode, wrongAccount, notBackup, tooNew, failed }

    struct Payload: Codable {
        var manifest: Manifest
        var chats: [ChatStore.Conversation]
        var groups: [GroupStore.Group]
        var channels: [ChannelRec]
        var channelOwn: [String: Data]
        var channelPq: [String: Data]
        var social: [String: ChannelSocialStore.State]
        var callLog: [CallLogEntry]
        var blocked: [String: String]
        var prefs: [String: String]
        var files: [String: Data]
    }
    struct Manifest: Codable { var format: Int; var platform: String; var account: String; var createdAt: Int64; var withFiles: Bool }

    // Settings carried over (allowlist).
    private static let prefPrefixes = ["coura.pref.", "coura.privacy.", "coura.theme", "coura.fontSize", "coura.language", "coura.displayName",
                                       "coura.relays.", "coura.files.", "coura.calls."]

    @MainActor
    static func export(account: Account, chats: ChatStore, groups: GroupStore, withFiles: Bool) throws -> URL {
        guard let code = account.recoveryCode, let id = account.couraId else { throw Failure.failed }
        let now = Int64(TrustedClock.now * 1000)
        // Disappearing and view-once messages stay out (sent with the promise they would vanish);
        // one-time link conversations too (Android ConversationBackup).
        let convs = chats.conversations.filter { !LinkEngine.isLink($0.id) }.map { c -> ChatStore.Conversation in
            var c = c; c.messages = c.messages.filter { $0.expiresAt == nil && $0.file?.viewOnce != true }; return c
        }
        let grps = groups.groups.map { g -> GroupStore.Group in var g = g; g.messages = g.messages.filter { $0.expiresAt == nil && $0.file?.viewOnce != true }; return g }
        let chs = ChannelStore.shared.channels.filter { !$0.isRoom }
        var own: [String: Data] = [:], pq: [String: Data] = [:]
        for c in chs {
            if let d = Sealed.fromDefaults(AccountSpace.current.defaults.data(forKey: "coura.channelOwn." + c.id)) { own[c.id] = d }
            if let d = Sealed.fromDefaults(AccountSpace.current.defaults.data(forKey: "coura.channelPq." + c.id)) { pq[c.id] = d }
        }
        var prefs: [String: String] = [:]
        for (k, v) in AccountSpace.current.defaults.dictionaryRepresentation() where prefPrefixes.contains(where: { k.hasPrefix($0) }) {
            if let d = try? JSONSerialization.data(withJSONObject: ["v": v]), let s = String(data: d, encoding: .utf8) { prefs[k] = s }
        }
        var files: [String: Data] = [:]
        if withFiles {
            let names = convs.flatMap { $0.messages.compactMap { $0.file?.local } } + grps.flatMap { $0.messages.compactMap { $0.file?.local } }
            for n in Set(names) { if let d = try? Data(contentsOf: FileTransfer.url(n)) { files[n] = d } }
        }
        let payload = Payload(manifest: Manifest(format: format, platform: "ios", account: id, createdAt: now, withFiles: withFiles),
                              chats: convs, groups: grps, channels: chs, channelOwn: own, channelPq: pq,
                              social: ChannelSocialStore.shared.byChannel.filter { k, _ in chs.contains { $0.id == k } },
                              callLog: CallLog.shared.entries, blocked: BlockList.shared.contacts, prefs: prefs, files: files)
        let plain = try JSONEncoder().encode(payload)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("coura-backup-" + f.string(from: Date()) + ".coura")
        // The .coura container Android uses too (its name and type inside, the recovery code as
        // the password, as Android cleans it): COURA for Android opens this backup.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try plain.write(to: tmp, options: .completeFileProtection)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try? FileManager.default.removeItem(at: url)
        try CouraContainer.encrypt(password: code.uppercased().filter { $0.isLetter || $0.isNumber }, input: tmp,
                                   name: "coura-backup.json", mime: "application/json", output: url)
        AccountSpace.current.defaults.set(now, forKey: lastKey)
        return url
    }

    // This app's backup, or one made by COURA for Android (a .coura container holding a zip): both
    // are sealed with the recovery code (CPA2), the chunk size read from the header.
    static func open(_ data: Data, code: String) throws -> Payload {
        guard data.count > 36, data.prefix(4) == Data("CPA2".utf8) else { throw Failure.notBackup }
        let clean = code.uppercased().filter { $0.isLetter || $0.isNumber }
        var plain: Data?
        for pw in [code, clean] where plain == nil { plain = try? decryptAll(data, password: pw) }
        guard let plain else { throw Failure.wrongCode }
        if let p = try? JSONDecoder().decode(Payload.self, from: plain) {
            if p.manifest.format > format { throw Failure.tooNew }
            return p
        }
        // A container: its name and type first (4-byte length, JSON), then the content.
        if plain.count > 4 {
            let metaLen = plain.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            if metaLen > 0, 4 + metaLen <= plain.count,
               (try? JSONSerialization.jsonObject(with: plain.subdata(in: 4..<(4 + metaLen)))) as? [String: Any] != nil {
                let content = plain.subdata(in: (4 + metaLen)..<plain.count)
                if content.prefix(2) == Data("PK".utf8) {
                    do { return try AndroidBackup.payload(zip: content) } catch { throw Failure.notBackup }
                }
                if let p = try? JSONDecoder().decode(Payload.self, from: content) {
                    if p.manifest.format > format { throw Failure.tooNew }
                    return p
                }
            }
        }
        if (try? JSONSerialization.jsonObject(with: plain)) != nil { throw Failure.tooNew }
        throw Failure.notBackup
    }

    private static func decryptAll(_ data: Data, password: String) throws -> Data {
        let header = data.prefix(36)
        let size = header.suffix(4).reduce(0) { ($0 << 8) | Int($1) }
        let dec = try couraPasswordFileDecryptorNew(password: password, header: header)
        var plain = Data()
        var offset = 36
        let sealed = size + 16
        while offset < data.count {
            let end = min(offset + sealed, data.count)
            plain.append(try dec.openChunk(ciphertextWithTag: data.subdata(in: offset..<end), isLast: end == data.count))
            offset = end
        }
        guard dec.isFinished() else { throw Failure.wrongCode }
        return plain
    }

    // The history replaced; groups and channels already here are kept, missing ones added; the
    // block list only grows.
    @MainActor
    static func restore(_ p: Payload, account: Account, chats: ChatStore, groups: GroupStore) throws {
        guard p.manifest.account == account.couraId else { throw Failure.wrongAccount }
        for (name, d) in p.files { try? Sealed.write(d, to: FileTransfer.storedURL(name)) }
        chats.restore(p.chats)
        for g in p.groups where groups.group(g.id) == nil { groups.groups.append(g) }
        groups.save()
        for c in p.channels where ChannelStore.shared.channel(c.id) == nil {
            ChannelStore.shared.upsert(c)
            if let d = p.channelOwn[c.id] { AccountSpace.current.defaults.set(Sealed.inDefaults(d), forKey: "coura.channelOwn." + c.id) }
            if let d = p.channelPq[c.id] { AccountSpace.current.defaults.set(Sealed.inDefaults(d), forKey: "coura.channelPq." + c.id) }
        }
        for (k, s) in p.social where ChannelSocialStore.shared.byChannel[k] == nil { ChannelSocialStore.shared.restore(k, s) }
        CallLog.shared.restore(p.callLog)
        BlockList.shared.merge(p.blocked)
        for (k, s) in p.prefs where prefPrefixes.contains(where: { k.hasPrefix($0) }) {
            if let d = s.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let v = o["v"] {
                AccountSpace.current.defaults.set(v, forKey: k)
            }
        }
        if let name = AccountSpace.current.defaults.string(forKey: "coura.displayName") { account.displayName = name }
    }

    static func message(_ e: Error) -> String {
        switch e as? Failure {
        case .wrongCode: return "This file does not open with this account's recovery code."
        case .wrongAccount: return "This backup belongs to another account."
        case .notBackup: return "This file is not a COURA backup."
        case .tooNew: return "This backup comes from a newer version of COURA. Update the app, then try again."
        default: return "Something went wrong. Try again."
        }
    }
}

// The steps of an export or an import (Android BackupProgressOverlay): each with its circle, the
// current one turning, done ones ticked; at the end a green ✓ or the error, then OK.
struct BackupStepsOverlay: View {
    let titles: [String]
    let step: Int
    let error: String?
    var note: String? = nil
    let onDone: () -> Void
    var body: some View {
        let finished = error != nil || step > titles.count
        VStack(alignment: .leading, spacing: 0) {
            Spacer().frame(height: 40)
            ForEach(Array(titles.enumerated()), id: \.offset) { i, t in
                let n = i + 1
                let done = error == nil && (step > n || step > titles.count)
                let current = error == nil && step == n && !done
                HStack(spacing: 14) {
                    ZStack {
                        Circle().fill(done ? Palette.appAccent : current ? Palette.appAccent.opacity(0.25) : Palette.textMuted.opacity(0.18))
                        if done { Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(.white) }
                        else if current { ProgressView().tint(Palette.appAccent).scaleEffect(0.6) }
                    }
                    .frame(width: 28, height: 28)
                    Text(t).font(roboto(18, done || current ? .semibold : .regular)).foregroundStyle(done || current ? Palette.textWhite : Palette.textMuted)
                }
                .padding(.vertical, 10)
            }
            Spacer()
            if finished {
                VStack(spacing: 18) {
                    ZStack {
                        Circle().fill((error == nil ? Color(hex: 0x22A35A) : Palette.danger).opacity(0.15)).frame(width: 96, height: 96)
                        if error == nil { Image(systemName: "checkmark").font(.system(size: 44, weight: .bold)).foregroundStyle(Color(hex: 0x22A35A)) }
                        else { Text("!").font(roboto(44, .bold)).foregroundStyle(Palette.danger) }
                    }
                    if let error { Text(error).font(roboto(15)).foregroundStyle(Palette.textWhite).multilineTextAlignment(.center) }
                    else if let note { Text(LocalizedStringKey(note)).font(roboto(14)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center) }
                }
                .frame(maxWidth: .infinity)
                .transition(.scale.combined(with: .opacity))
            }
            Spacer()
            Button(action: onDone) {
                Text("OK").font(roboto(16, .semibold)).foregroundStyle(.white)
                    .frame(maxWidth: .infinity).frame(height: 52)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Palette.appAccent.opacity(finished ? 1 : 0.4)))
            }
            .disabled(!finished)
        }
        .padding(24)
        .background(Palette.bgDark.ignoresSafeArea())
        .animation(.easeOut(duration: 0.25), value: finished)
    }
}

// Settings → Backup and recovery → Conversation backup (Android BackupScreen).
struct BackupView: View {
    @EnvironmentObject var account: Account
    @EnvironmentObject var chats: ChatStore
    @EnvironmentObject var groups: GroupStore
    @State private var choosing = false
    // Android BackupProgressOverlay: the steps, the current one turning, then ✓ or the error.
    @State private var titles: [String]?
    @State private var step = 0
    @State private var failure: String?
    @State private var pendingShare: URL?
    @State private var exported: URL?
    @State private var importing = false
    @State private var confirmData: Data?
    @AppStorage(ConversationBackupIOS.lastKey) private var last: Double = 0

    private var lastLine: String {
        guard last > 0 else { return String(localized: "No backup yet", bundle: AppLanguage.bundle) }
        let days = Int((TrustedClock.now * 1000 - last) / 86_400_000)
        if days <= 0 { return String(localized: "Last backup: today", bundle: AppLanguage.bundle) }
        return days == 1 ? String(format: String(localized: "Last backup: %lld day ago", bundle: AppLanguage.bundle), days)
                         : String(format: String(localized: "Last backup: %lld days ago", bundle: AppLanguage.bundle), days)
    }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Conversation backup")
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(lastLine).font(roboto(14, .semibold)).foregroundStyle(Palette.appAccent).padding(.horizontal, 20).padding(.top, 18)
                    Text("A copy of your conversations in a file you keep wherever you want. It is encrypted with your recovery code: without it, nobody can read it.")
                        .font(roboto(14)).foregroundStyle(Palette.textMuted).lineSpacing(3).padding(.horizontal, 20)
                    InfoCard {
                        row("mo_inventory_2", "Export", "Create a backup file of this account") { choosing = true }
                            .accessibilityIdentifier("backup-export")
                        Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 66)
                        row("mi_download", "Import", "Replace this account's history with a backup") { importing = true }
                    }
                    InfoSectionTitle(text: "Good to know")
                    InfoCard {
                        VStack(alignment: .leading, spacing: 12) {
                            tip("Keep this file like your recovery code: together, they give access to your conversations.")
                            tip("Disappearing and view-once messages are never backed up.")
                            tip("One-time link conversations are not backed up.")
                            tip("\"Destroy account\" does not erase this file: delete it yourself if needed.")
                        }
                        .padding(16)
                    }
                }
                .padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let d = try? Data(contentsOf: url) { confirmData = d } else { Toast.shared.show("Something went wrong. Try again.") }
        }
        .sheet(isPresented: Binding(get: { exported != nil }, set: { if !$0 { exported = nil } })) {
            ActivityView(items: [exported as Any]).presentationDetents([.medium, .large])
        }
        .overlay {
            if choosing {
                MaterialAlert(title: "What do you want to back up?", titleSize: 17, onDismiss: { choosing = false }) {
                    VStack(alignment: .leading, spacing: 14) {
                        choice("Messages only", "Smaller file. Photos and files are not included.") { export(false) }
                        choice("Messages and attachments", "Full backup, with photos, videos and files.") { export(true) }
                    }
                }
            }
            if let data = confirmData {
                MaterialAlert(title: "Replace the history?", confirm: "Import", titleSize: 17, onDismiss: { confirmData = nil },
                              onConfirm: { confirmData = nil; restore(data) }) {
                    Text("This account's conversations, contacts and settings on this phone will be replaced by those in the backup. This phone becomes the only one using this account.")
                        .font(roboto(14)).foregroundStyle(Palette.textMuted).lineSpacing(3)
                }
            }
            if let titles {
                BackupStepsOverlay(titles: titles, step: step, error: failure) {
                    self.titles = nil
                    if let u = pendingShare { pendingShare = nil; exported = u }
                }
            }
        }
    }

    private func export(_ withFiles: Bool) {
        choosing = false
        failure = nil
        titles = [String(localized: "Copying the history", bundle: AppLanguage.bundle), String(localized: "Encrypting", bundle: AppLanguage.bundle),
                  String(localized: "Backup complete", bundle: AppLanguage.bundle)]
        step = 1
        Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            step = 2
            try? await Task.sleep(nanoseconds: 100_000_000)
            do {
                let url = try ConversationBackupIOS.export(account: account, chats: chats, groups: groups, withFiles: withFiles)
                step = 4
                pendingShare = url
            } catch {
                failure = ConversationBackupIOS.message(error)
            }
        }
    }

    private func restore(_ data: Data) {
        guard let code = account.recoveryCode else { return }
        failure = nil
        titles = [String(localized: "Decrypting", bundle: AppLanguage.bundle), String(localized: "Restoring", bundle: AppLanguage.bundle),
                  String(localized: "Import complete", bundle: AppLanguage.bundle)]
        step = 1
        Task {
            try? await Task.sleep(nanoseconds: 100_000_000)
            do {
                let p = try ConversationBackupIOS.open(data, code: code)
                step = 2
                try? await Task.sleep(nanoseconds: 100_000_000)
                try ConversationBackupIOS.restore(p, account: account, chats: chats, groups: groups)
                step = 4
            } catch {
                failure = ConversationBackupIOS.message(error)
            }
        }
    }

    private func row(_ icon: String, _ title: LocalizedStringKey, _ sub: LocalizedStringKey, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(icon).renderingMode(.template).resizable().frame(width: 21, height: 21).foregroundStyle(Palette.appAccent)
                    .frame(width: 40, height: 40).background(Circle().fill(Palette.appAccent.opacity(0.14)))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(roboto(17)).foregroundStyle(Palette.textWhite)
                    Text(sub).font(roboto(13)).foregroundStyle(Palette.textMuted)
                }
                Spacer()
            }
            .padding(.horizontal, 16).padding(.vertical, 14).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func tip(_ text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Circle().fill(Palette.appAccent).frame(width: 6, height: 6).padding(.top, 7)
            Text(text).font(roboto(14)).foregroundStyle(Palette.textWhite).lineSpacing(3)
        }
    }

    private func choice(_ title: LocalizedStringKey, _ body: LocalizedStringKey, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(roboto(16, .semibold)).foregroundStyle(Palette.textWhite)
                Text(body).font(roboto(13)).foregroundStyle(Palette.textMuted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14).background(RoundedRectangle(cornerRadius: 12).fill(Palette.surfaceBg2))
        }
        .buttonStyle(.plain)
    }
}

// Right after recovering an account (Android BackupOfferScreen): "Do you have a backup file?",
// opened with the recovery code just typed.
struct BackupOfferView: View {
    let onDone: () -> Void
    @EnvironmentObject var account: Account
    @EnvironmentObject var chats: ChatStore
    @EnvironmentObject var groups: GroupStore
    @State private var importing = false
    @State private var working = false

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Image("mo_inventory_2").renderingMode(.template).resizable().frame(width: 56, height: 56).foregroundStyle(Palette.appAccent)
            Text("Do you have a backup file?").font(roboto(22, .bold)).foregroundStyle(Palette.textWhite).multilineTextAlignment(.center)
            Text("If you exported your conversations from your old phone, add the file now: your recovery code opens it.")
                .font(roboto(15)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center).lineSpacing(4)
            Spacer()
            Button { importing = true } label: {
                Group { if working { ProgressView().tint(.white) } else { Text("Choose the file").font(roboto(16, .semibold)) } }
                    .foregroundStyle(.white).frame(maxWidth: .infinity).frame(height: 52)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Palette.appAccent))
            }
            .disabled(working)
            Button(action: onDone) {
                Text("Continue without").font(roboto(15)).foregroundStyle(Palette.textMuted).frame(maxWidth: .infinity).frame(height: 44)
            }
            .accessibilityIdentifier("backupOfferSkip")
        }
        .padding(.horizontal, 28).padding(.bottom, 20)
        .background(Palette.bgDark.ignoresSafeArea())
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            guard case .success(let url) = result, let code = account.recoveryCode else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { Toast.shared.show("Something went wrong. Try again."); return }
            working = true
            Task {
                try? await Task.sleep(nanoseconds: 100_000_000)
                do {
                    let p = try ConversationBackupIOS.open(data, code: code)
                    try ConversationBackupIOS.restore(p, account: account, chats: chats, groups: groups)
                    Toast.shared.show("Import complete")
                    onDone()
                } catch {
                    working = false
                    Toast.shared.show(ConversationBackupIOS.message(error))
                }
            }
        }
    }
}
