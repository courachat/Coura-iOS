import SwiftUI

// Key mode (Android KeyModeState / encryptTextSym): a text is also encrypted with a key the two
// people agreed on elsewhere (coura-core password encryption, base64), and only shows once that key
// is typed. The decrypted text is kept in memory only: the key is asked again each time.
@MainActor
final class KeyMode: ObservableObject {
    // This account's own (AccountSpace).
    static var shared: KeyMode { AccountSpace.current.object(KeyMode.self) { KeyMode() } }
    let space = AccountSpace.current
    @Published var enabled = AccountSpace.current.defaults.bool(forKey: "coura.keymode") {
        didSet { space.defaults.set(enabled, forKey: "coura.keymode") }
    }
    @Published var key = ""
    @Published var decrypted: [String: String] = [:]
    // Keyed files opened with their key (Android KeyedDecryptState.decryptedFiles), memory only.
    @Published var decryptedFiles: [String: Attachment] = [:]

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
        VStack(spacing: 0) {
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
            square(asset: "coura_copy") { UIPasteboard.general.string = mode.key }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(height: 48)
        .background(Palette.bgDark2)
        // How hard the key is to guess, as in the Files tab: shown, never blocking (Android).
        if !mode.key.isEmpty {
            StrengthMeter(key: mode.key)
                .padding(.leading, 34).padding(.trailing, 12).padding(.bottom, 8)
                .frame(maxWidth: .infinity).background(Palette.bgDark2)
        }
        Divider().overlay(Palette.border)
        }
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


extension KeyMode {
    // Read again only with the key once the conversation is left (Android KeyedDecryptState.clear):
    // the texts are forgotten and the decrypted files taken off the phone.
    func forgetDecrypted() {
        decrypted = [:]
        FileTransfer.dropFiles(decryptedFiles.values.map { Optional($0) })
        decryptedFiles = [:]
    }
}

// A keyed text in a bubble: mine says the recipient types the key; theirs asks for it, then shows
// the text until the conversation is left. A keyed file, once its key is right, shows as the file it
// is (photo, video, voice, audio, document), as a received one (Android KeyedFileReceivedContent).
struct KeyedContent: View {
    let id: String
    let blob: String
    let sent: Bool
    // A keyed file: where its encrypted file is; the decrypted text is then its descriptor.
    var fileUrl: String? = nil
    // The message's time, for the decrypted file's own bubble.
    var ts: Int64 = 0
    var peer: String = ""
    @ObservedObject var mode = KeyMode.shared
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject var settings: AppSettings
    @State private var input = ""
    @State private var show = false
    @State private var wrong = false
    @State private var working = false

    var body: some View {
        if sent {
            HStack(spacing: 5) {
                Image("coura_lock").renderingMode(.template).resizable().frame(width: 11, height: 11)
                    .foregroundStyle(Color.white.opacity(0.45))
                Text("Encrypted · recipient enters the key").font(roboto(13)).foregroundStyle(Color.white.opacity(0.75))
            }
        } else if let f = mode.decryptedFiles[id] {
            decryptedFile(f)
        } else if fileUrl == nil, let text = mode.decrypted[id] {
            // Same size and line height as any text (Android 16 sp, 25.6 sp lines).
            let size = MessageFontSize.size(settings.messageFontSize)
            Text(text).font(roboto(size)).foregroundStyle(Palette.textWhite).lineSpacing(size * 0.43)
                .padding(.vertical, size * 0.2)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 5) {
                    Image("coura_lock").renderingMode(.template).resizable().frame(width: 11, height: 11)
                        .foregroundStyle(Palette.textWhite.opacity(0.45))
                    (fileUrl != nil ? Text("Encrypted file — enter the key") : Text("Encrypted — enter the key")).font(roboto(13)).foregroundStyle(Palette.textWhite.opacity(0.75))
                }
                HStack(spacing: 8) {
                    ZStack(alignment: .trailing) {
                        Group {
                            if show { TextField("", text: $input, prompt: Text("Shared key…").foregroundColor(Palette.textWhite.opacity(0.5))) }
                            else { SecureField("", text: $input, prompt: Text("Shared key…").foregroundColor(Palette.textWhite.opacity(0.5))) }
                        }
                        .font(roboto(13)).foregroundStyle(Palette.textWhite).tint(Palette.textWhite)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .padding(.trailing, input.isEmpty ? 0 : 24)
                        if !input.isEmpty {
                            Button { show.toggle() } label: {
                                Image(systemName: show ? "eye" : "eye.slash").font(.system(size: 12)).foregroundStyle(Palette.textWhite.opacity(0.6))
                                    .frame(width: 22, height: 22)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10).frame(height: 36)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Palette.surfaceBg))
                    Button(action: read) {
                        Group {
                            if working { ProgressView().tint(.white).frame(width: 40, height: 32) }
                            else { Text("Read").font(roboto(13, .bold)).foregroundStyle(.white).padding(.horizontal, 16).padding(.vertical, 8) }
                        }
                        // Blue in the light theme, green in the dark one (Android).
                        .background(RoundedRectangle(cornerRadius: 8).fill(scheme == .dark ? Color(hex: 0x00a884) : Palette.appAccent))
                    }
                    .buttonStyle(.plain)
                    .disabled(working)
                }
                if wrong {
                    Text(fileUrl != nil ? "Wrong key or file not found" : "Wrong key").font(roboto(11)).foregroundStyle(Color(hex: 0xff8888))
                }
            }
            .frame(minWidth: 230)
        }
    }

    // The text with the key; a file: its descriptor, then the file fetched and opened with its own
    // key, kept on the phone only until the conversation is left.
    private func read() {
        guard !input.isEmpty, !working else { return }
        wrong = false
        guard let plain = KeyMode.decrypt(blob, key: input) else { wrong = true; return }
        guard let fileUrl else { mode.decrypted[id] = plain; return }
        guard let d = try? JSONSerialization.jsonObject(with: Data(plain.utf8)) as? [String: Any],
              let k = (d["k"] as? String).flatMap({ Data(base64Encoded: $0) }) else { wrong = true; return }
        working = true
        let mid = id
        Task {
            defer { working = false }
            // Already fetched while it waited to appear (KeyedPredownload); else fetched now.
            let pre = KeyedPredownload.shared.body(mid)
            let fetched: Data?
            if let pre { fetched = pre } else { fetched = await FileTransfer.download(fileUrl) }
            guard let body = fetched, let data = try? FileTransfer.open(body, key: k) else { wrong = true; return }
            KeyedPredownload.shared.forget(mid)
            let name = d["fileName"] as? String ?? "file"
            let mime = d["fileMime"] as? String ?? "application/octet-stream"
            let voice = d["isVoice"] as? Bool == true
            guard let local = FileTransfer.store(data, id: "k_" + mid, ext: (name as NSString).pathExtension) else { wrong = true; return }
            var a = Attachment(kind: voice ? "audio" : Attachment.kindOf(mime: mime), name: name, mime: mime,
                               size: (d["fileSize"] as? NSNumber)?.int64Value ?? Int64(data.count), url: nil, key: nil, inline: nil, local: local,
                               duration: voice ? (d["voiceDuration"] as? NSNumber)?.intValue : nil, width: nil, height: nil)
            if a.kind == "image", let img = UIImage(data: data) { a.width = Int(img.size.width); a.height = Int(img.size.height) }
            mode.decryptedFiles[mid] = a
            mode.decrypted[mid] = (d["caption"] as? String) ?? ""
        }
    }

    // Shown with the bubble of its actual type, as a received file (no download, no menu).
    @ViewBuilder private func decryptedFile(_ f: Attachment) -> some View {
        let m = ChatStore.Message(id: "k_" + id, text: mode.decrypted[id] ?? "", ts: ts, sent: false, status: "delivered", file: f)
        switch f.kind {
        case "audio":
            VoiceBubble(message: m, file: f, avatarId: peer, avatarName: "", onDownload: {})
                .padding(.horizontal, -12).padding(.vertical, -7)
        case "image", "video":
            VStack(alignment: .leading, spacing: 0) {
                MediaBubble(message: m, file: f, onOpen: {}, showTime: m.text.isEmpty).padding(3)
                if !m.text.isEmpty { CaptionLine(message: m, fg: Palette.textWhite).frame(maxWidth: 256, alignment: .leading) }
            }
            .padding(.horizontal, -12).padding(.top, -8).padding(.bottom, -7)
        case "audiofile":
            AudioFileBubble(message: m, file: f, onDownload: {}).padding(.horizontal, -12).padding(.vertical, -7)
        default:
            DocumentBubble(message: m, file: f, onOpen: {}).padding(.horizontal, -12).padding(.vertical, -7)
        }
    }
}

// A file received in key mode appears in the conversation only once fully downloaded (Android
// KeyedFilePreDownloadCache): no "downloading" bubble, the message is simply absent until then.
// Only the network part is done early, the still-encrypted envelope on disk; never the decryption.
@MainActor
final class KeyedPredownload: ObservableObject {
    static let shared = KeyedPredownload()
    @Published private(set) var ready: Set<String> = []
    private var running: Set<String> = []
    private var dir: URL { FileManager.default.temporaryDirectory.appendingPathComponent("keyed_predownload", isDirectory: true) }
    private func file(_ id: String) -> URL { dir.appendingPathComponent(id + ".env") }

    func isReady(_ id: String) -> Bool {
        // Read during the view update: never publishes a change from here.
        ready.contains(id) || FileManager.default.fileExists(atPath: file(id).path)
    }

    func ensure(_ id: String, url: String) {
        guard !isReady(id), !running.contains(id) else { return }
        running.insert(id)
        let dest = file(id), folder = dir
        Task {
            defer { running.remove(id) }
            guard let body = await FileTransfer.download(url) else { return }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if (try? body.write(to: dest, options: .atomic)) != nil { ready.insert(id) }
        }
    }

    func body(_ id: String) -> Data? { try? Data(contentsOf: file(id)) }
    func forget(_ id: String) { try? FileManager.default.removeItem(at: file(id)) }
}
