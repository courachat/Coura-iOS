import SwiftUI

// Key mode (Android KeyModeState / encryptTextSym): a text is also encrypted with a key the two
// people agreed on elsewhere (coura-core password encryption, base64), and only shows once that key
// is typed. The decrypted text is kept in memory only: the key is asked again each time.
@MainActor
final class KeyMode: ObservableObject {
    static let shared = KeyMode()
    @Published var enabled = UserDefaults.standard.bool(forKey: "coura.keymode") {
        didSet { UserDefaults.standard.set(enabled, forKey: "coura.keymode") }
    }
    @Published var key = ""
    @Published var decrypted: [String: String] = [:]

    static func encrypt(_ text: String, key: String) -> String? {
        (try? couraPasswordEncrypt(password: key, plaintext: Data(text.utf8)))?.base64EncodedString()
    }

    static func decrypt(_ blob: String, key: String) -> String? {
        guard let d = Data(base64Encoded: blob), let p = try? couraPasswordDecrypt(password: key, blob: d) else { return nil }
        return String(data: p, encoding: .utf8)
    }

    // A strong key: 20 characters with at least one of each kind (Android generateStrongKey).
    static func generate(_ length: Int = 20) -> String {
        let sets = ["abcdefghijkmnopqrstuvwxyz", "ABCDEFGHJKLMNPQRSTUVWXYZ", "23456789", "!@#$%&*+-=?_"].map(Array.init)
        let all = sets.flatMap { $0 }
        var chars = sets.map { $0.randomElement()! }
        while chars.count < length { chars.append(all.randomElement()!) }
        return String(chars.shuffled())
    }
}

// The key field above the writing bar while key mode is on.
struct KeyFieldRow: View {
    @ObservedObject var mode = KeyMode.shared
    @State private var show = false
    var body: some View {
        HStack(spacing: 8) {
            Image("coura_lock").renderingMode(.template).resizable().frame(width: 14, height: 14).foregroundStyle(Color(hex: 0x8b949e))
            ZStack(alignment: .trailing) {
                Group {
                    if show { TextField("", text: $mode.key, prompt: Text("Key shared with the recipient").foregroundColor(Palette.textMuted)) }
                    else { SecureField("", text: $mode.key, prompt: Text("Key shared with the recipient").foregroundColor(Palette.textMuted)) }
                }
                .font(roboto(14)).foregroundStyle(Palette.textWhite).textInputAutocapitalization(.never).autocorrectionDisabled()
                .padding(.trailing, mode.key.isEmpty ? 0 : 30)
                .accessibilityIdentifier("sharedKeyField")
                if !mode.key.isEmpty {
                    Button { show.toggle() } label: {
                        Image(systemName: "eye").font(.system(size: 14)).foregroundStyle(Palette.textMuted).frame(width: 26, height: 26)
                    }
                }
            }
            .padding(.horizontal, 10).frame(maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 8).fill(Palette.surfaceBg))
            square(systemName: "arrow.triangle.2.circlepath") { mode.key = KeyMode.generate() }
            square(asset: "coura_copy") {
                UIPasteboard.general.string = mode.key
                if !mode.key.isEmpty { Toast.shared.show("Key copied") }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(height: 48)
        .background(Palette.bgDark2)
    }

    private func square(systemName: String? = nil, asset: String? = nil, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            Group {
                if let systemName { Image(systemName: systemName).font(.system(size: 14, weight: .semibold)) }
                else if let asset { Image(asset).renderingMode(.template).resizable().frame(width: 16, height: 16) }
            }
            .foregroundStyle(Palette.textWhite).frame(width: 32, height: 32)
            .background(RoundedRectangle(cornerRadius: 8).fill(Palette.surfaceBg2))
        }
        .buttonStyle(.plain)
    }
}

// A keyed text in a bubble: mine says the recipient types the key; theirs asks for it, then shows
// the text until the conversation is left.
struct KeyedContent: View {
    let id: String
    let blob: String
    let sent: Bool
    @ObservedObject var mode = KeyMode.shared
    @State private var input = ""
    @State private var show = false
    @State private var wrong = false

    var body: some View {
        if sent {
            HStack(spacing: 5) {
                Image("coura_lock").renderingMode(.template).resizable().frame(width: 12, height: 12)
                Text("Encrypted · recipient enters the key").font(roboto(13))
            }
            .foregroundStyle(Color.white.opacity(0.75))
        } else if let text = mode.decrypted[id] {
            Text(text).font(roboto(16)).foregroundStyle(Palette.textWhite)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 5) {
                    Image("coura_lock").renderingMode(.template).resizable().frame(width: 11, height: 11)
                        .foregroundStyle(Palette.textWhite.opacity(0.45))
                    Text("Encrypted — enter the key").font(roboto(13)).foregroundStyle(Palette.textWhite.opacity(0.75))
                }
                HStack(spacing: 8) {
                    ZStack(alignment: .trailing) {
                        Group {
                            if show { TextField("", text: $input, prompt: Text("Shared key…").foregroundColor(Palette.textWhite.opacity(0.5))) }
                            else { SecureField("", text: $input, prompt: Text("Shared key…").foregroundColor(Palette.textWhite.opacity(0.5))) }
                        }
                        .font(roboto(13)).foregroundStyle(Palette.textWhite).textInputAutocapitalization(.never).autocorrectionDisabled()
                        if !input.isEmpty {
                            Button { show.toggle() } label: {
                                Image(systemName: show ? "eye" : "eye.slash").font(.system(size: 12)).foregroundStyle(Palette.textWhite.opacity(0.6))
                            }
                        }
                    }
                    .padding(.horizontal, 10).frame(height: 36)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Palette.surfaceBg))
                    Button {
                        guard !input.isEmpty else { return }
                        if let t = KeyMode.decrypt(blob, key: input) { mode.decrypted[id] = t; wrong = false } else { wrong = true }
                    } label: {
                        Text("Read").font(roboto(13, .bold)).foregroundStyle(.white).padding(.horizontal, 16).padding(.vertical, 8)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Palette.appAccent))
                    }
                    .buttonStyle(.plain)
                }
                if wrong { Text("Wrong key").font(roboto(11)).foregroundStyle(Color(hex: 0xff8888)) }
            }
            .frame(minWidth: 230)
        }
    }
}
