import SwiftUI

// Locked conversations, as Android's ChatLock: a locked chat (1-to-1 or group) is hidden everywhere
// (list, search, contacts, badges) and shows again only on the "Locked chats" screen, opened by
// typing the secret code in the chat list's search. Nothing on screen tells that this screen exists.
// The code itself is never kept: "v2:<salt hex>:<hash hex>", Argon2id from coura-core, as on Android.
@MainActor
final class ChatLock: ObservableObject {
    // This account's own (AccountSpace).
    static var shared: ChatLock { AccountSpace.current.object(ChatLock.self) { ChatLock() } }
    let space = AccountSpace.current
    static let minCodeLength = 4

    private struct Stored: Codable { var ids: [String]; var code: String }

    @Published private(set) var ids: Set<String> = []
    @Published private var code = ""
    // The locked chats screen is open; closed when leaving it and on going to the background.
    @Published var revealed = false
    private let url: URL

    private init() {
        let dir = AccountSpace.current.dir
        url = dir.appendingPathComponent("chatlock.json")
        if let data = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(Stored.self, from: data) {
            ids = Set(s.ids); code = s.code
        }
    }

    var hasCode: Bool { !code.isEmpty }
    func isLocked(_ id: String) -> Bool { ids.contains(id) }
    // Hidden from the normal screens: locked, and the locked chats screen not open.
    func hides(_ id: String) -> Bool { !revealed && ids.contains(id) }

    func setLocked(_ list: [String], _ locked: Bool) {
        if locked { ids.formUnion(list) } else { ids.subtract(list) }
        save()
    }

    func setCode(_ newCode: String) async {
        var salt = Data(count: 16)
        _ = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        let s = salt
        let hash = await Task.detached { (try? couraArgon2idHash(password: newCode, salt: s)) ?? Data() }.value
        code = "v2:" + s.hex + ":" + hash.hex
        save()
    }

    // Deliberately slow (Argon2id, memory-hard), off the main thread, one at a time.
    private var checking = false
    func matches(_ candidate: String) async -> Bool {
        let parts = code.split(separator: ":").map(String.init)
        guard candidate.count >= Self.minCodeLength, parts.count == 3, parts[0] == "v2",
              let salt = Data(hex: parts[1]), let expected = Data(hex: parts[2]), !checking else { return false }
        checking = true
        defer { checking = false }
        let hash = await Task.detached { (try? couraArgon2idHash(password: candidate, salt: salt)) ?? Data() }.value
        return !hash.isEmpty && hash == expected
    }

    func eraseAll() {
        ids = []; code = ""; revealed = false
        try? FileManager.default.removeItem(at: url)
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(Stored(ids: Array(ids), code: code)) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
    init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var out = Data()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
            out.append(b)
            i = j
        }
        self = out
    }
}

// Material 3's AlertDialog, as Android draws it: a 28 pt rounded surface, the title, the content,
// then the text buttons at the bottom right.
struct MaterialAlert<Content: View>: View {
    let title: LocalizedStringKey
    var confirm: LocalizedStringKey? = nil
    var confirmColor: Color = Palette.appAccent
    var confirmEnabled = true
    var dismiss: LocalizedStringKey? = "Cancel"
    var background: Color = Palette.bgDark2
    var titleSize: CGFloat = 24
    let onDismiss: () -> Void
    var onConfirm: () -> Void = {}
    @ViewBuilder let content: Content

    var body: some View {
        ZStack {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture(perform: onDismiss)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(roboto(titleSize)).foregroundStyle(Palette.textWhite).padding(.bottom, 16)
                content
                HStack(spacing: 8) {
                    Spacer()
                    if let dismiss {
                        Button(action: onDismiss) {
                            Text(dismiss).font(roboto(14, .medium)).foregroundStyle(Palette.textMuted)
                                .padding(.horizontal, 12).frame(height: 40)
                        }
                        .accessibilityIdentifier("alertDismiss")
                    }
                    if let confirm {
                        Button(action: onConfirm) {
                            Text(confirm).font(roboto(14, .medium)).foregroundStyle(confirmColor.opacity(confirmEnabled ? 1 : 0.38))
                                .padding(.horizontal, 12).frame(height: 40)
                        }
                        .disabled(!confirmEnabled)
                        .accessibilityIdentifier("alertConfirm")
                    }
                }
                .padding(.top, 24)
            }
            .padding(24)
            .frame(maxWidth: 560)
            .background(RoundedRectangle(cornerRadius: 28).fill(background))
            .padding(.horizontal, 36)
        }
    }
}

// A code field: hidden, an eye to show it once something is typed (Android SecretField).
struct SecretField: View {
    @Binding var text: String
    let hint: LocalizedStringKey
    var identifier = "secretField"
    @State private var visible = false
    var body: some View {
        HStack(spacing: 0) {
            ZStack(alignment: .leading) {
                if text.isEmpty { Text(hint).font(roboto(15)).foregroundStyle(Palette.textMuted) }
                Group {
                    if visible { TextField("", text: $text).font(roboto(15)) } else { SecureField("", text: $text).font(.system(size: 15)) }
                }
                .foregroundStyle(Palette.textWhite).tint(Palette.appAccent)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .accessibilityIdentifier(identifier)
            }
            .padding(.vertical, 13)
            if !text.isEmpty {
                Button { visible.toggle() } label: {
                    Image(systemName: visible ? "eye.slash.fill" : "eye.fill").font(.system(size: 18))
                        .foregroundStyle(Palette.textMuted).frame(width: 48, height: 48)
                }
            }
        }
        .padding(.leading, 14).padding(.trailing, 4)
        .frame(minHeight: 48)
        .background(RoundedRectangle(cornerRadius: 12).fill(Palette.surfaceBg))
    }
}

private func newCodeError(_ code: String, _ confirm: String) -> LocalizedStringKey? {
    if code.count < ChatLock.minCodeLength { return "At least 4 characters." }
    if code != confirm { return "The two codes are not the same." }
    return nil
}

// The first lock: the secret code, chosen once. onDone once it is saved.
struct ChatLockSetupDialog: View {
    let onDismiss: () -> Void
    let onDone: () -> Void
    @State private var code = ""
    @State private var confirm = ""
    @State private var tried = false
    @State private var saving = false

    var body: some View {
        let err = newCodeError(code, confirm)
        MaterialAlert(title: "Choose a secret code", confirm: "Save", confirmEnabled: !saving, onDismiss: onDismiss, onConfirm: {
            tried = true
            guard err == nil else { return }
            saving = true
            Task { await ChatLock.shared.setCode(code); onDone() }
        }) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Type it in the chat list's search to find your locked chats. They are hidden everywhere else.")
                    .font(roboto(14)).foregroundStyle(Palette.textMuted).lineSpacing(4)
                SecretField(text: $code, hint: "Secret code", identifier: "lockCode")
                SecretField(text: $confirm, hint: "Confirm the code", identifier: "lockConfirm")
                Text("Choose a code different from your access code.").font(roboto(13)).foregroundStyle(Palette.textMuted).lineSpacing(3)
                if tried, let err { Text(err).font(roboto(13)).foregroundStyle(Palette.danger) }
            }
        }
    }
}

// Change the code (the current one first), or, forgotten, choose a new one with the account's
// recovery code (Android ChatLockCodeDialog).
struct ChatLockCodeDialog: View {
    let onDismiss: () -> Void
    @EnvironmentObject var account: Account
    @State private var forgot = false
    @State private var proof = ""
    @State private var code = ""
    @State private var confirm = ""
    @State private var error: LocalizedStringKey?
    @State private var busy = false

    var body: some View {
        MaterialAlert(title: "Change the secret code", confirm: "Save", confirmEnabled: !busy, onDismiss: onDismiss, onConfirm: save) {
            VStack(alignment: .leading, spacing: 10) {
                if forgot {
                    Text("Type your COURA recovery code to choose a new secret code.")
                        .font(roboto(14)).foregroundStyle(Palette.textMuted).lineSpacing(4)
                }
                SecretField(text: $proof, hint: forgot ? "Recovery code" : "Current code")
                SecretField(text: $code, hint: "New code")
                SecretField(text: $confirm, hint: "Confirm the code")
                Text("Choose a code different from your access code.").font(roboto(13)).foregroundStyle(Palette.textMuted).lineSpacing(3)
                if let error { Text(error).font(roboto(13)).foregroundStyle(Palette.danger) }
                if !forgot {
                    Button { forgot = true; error = nil; proof = "" } label: {
                        Text("Forgot the code?").font(roboto(14)).foregroundStyle(Palette.appAccent).padding(.vertical, 4)
                    }
                }
            }
        }
    }

    private func save() {
        if let err = newCodeError(code, confirm) { error = err; return }
        busy = true; error = nil
        Task {
            let ok: Bool
            if forgot {
                let norm: (String) -> String = { $0.uppercased().filter { $0.isLetter || $0.isNumber } }
                ok = account.recoveryCode.map { norm($0) == norm(proof) } ?? false
            } else {
                ok = await ChatLock.shared.matches(proof)
            }
            guard ok else { busy = false; error = forgot ? "Wrong recovery code." : "Wrong code."; return }
            await ChatLock.shared.setCode(code)
            Toast.shared.show("Secret code saved")
            onDismiss()
        }
    }
}
