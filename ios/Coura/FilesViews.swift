import SwiftUI
import UniformTypeIdentifiers
import QuickLook

// The Files tab's pages, as Android's FilesScreen: "Encrypt a file" (a file, a key, a .coura to save
// or share) and "Decrypt a .coura" (the file opens in COURA). Everything happens on the phone; the
// files made here wait in a private temporary folder and go when the page closes.

struct PickedFile { let url: URL; let name: String; let size: Int; let mime: String }

func describe(_ url: URL) -> PickedFile {
    let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
    return PickedFile(url: url, name: url.lastPathComponent, size: values?.fileSize ?? -1,
                      mime: values?.contentType?.preferredMIMEType ?? "application/octet-stream")
}

// A private working folder for this page, emptied when it closes.
func workDir() -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("coura-files-" + UUID().uuidString)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

// Copies a picked file (security-scoped) into the working folder, so it can be read at leisure.
func importPicked(_ url: URL, into dir: URL) -> PickedFile? {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    let copy = dir.appendingPathComponent(url.lastPathComponent)
    try? FileManager.default.removeItem(at: copy)
    guard (try? FileManager.default.copyItem(at: url, to: copy)) != nil else { return nil }
    var p = describe(copy)
    p = PickedFile(url: copy, name: url.lastPathComponent, size: p.size, mime: p.mime)
    return p
}

func sizeText(_ size: Int) -> String {
    size < 0 ? "" : ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
}

struct FilesPageHeader: View {
    let title: String
    let onBack: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button(action: onBack) {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                Text(LocalizedStringKey(title)).font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite).padding(.leading, 4)
                Spacer()
            }
            .padding(.horizontal, 4).padding(.vertical, 8)
            .background(Palette.bgDark2)
            Rectangle().fill(Palette.border).frame(height: 1)
        }
    }
}

struct FilesSectionTitle: View {
    let text: String
    var body: some View {
        Text(LocalizedStringKey(text)).font(roboto(14, .semibold)).foregroundStyle(Palette.appAccent)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 22).padding(.bottom, 8)
    }
}

struct PickButton: View {
    let label: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: "folder.fill").font(.system(size: 28)).foregroundStyle(Palette.appAccent)
                Text(LocalizedStringKey(label)).font(roboto(15, .semibold)).foregroundStyle(Palette.appAccent)
            }
            .frame(maxWidth: .infinity).frame(height: 120)
            .background(RoundedRectangle(cornerRadius: 16).fill(Palette.appAccent.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Palette.appAccent.opacity(0.5), lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("pickFile")
    }
}

struct FileCard: View {
    let file: PickedFile
    let onChange: (() -> Void)?
    var body: some View {
        let ext = (file.name as NSString).pathExtension.uppercased()
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(Palette.surfaceBg2)
                if ext == "COURA" {
                    Image("ic_file_lock").renderingMode(.template).resizable().frame(width: 26, height: 26).foregroundStyle(Palette.appAccent)
                } else if !ext.isEmpty && ext.count <= 5 {
                    Text(ext).font(roboto(ext.count <= 3 ? 13 : ext.count == 4 ? 12 : 10, .bold)).foregroundStyle(Palette.appAccent)
                } else {
                    Image(systemName: "doc.text").font(.system(size: 22)).foregroundStyle(Palette.appAccent)
                }
            }
            .frame(width: 52, height: 52)
            VStack(alignment: .leading, spacing: 0) {
                Text(file.name).font(roboto(15)).foregroundStyle(Palette.textWhite).lineLimit(2)
                Text(sizeText(file.size)).font(roboto(12)).foregroundStyle(Palette.textMuted)
            }
            Spacer()
            if let onChange {
                Button(action: onChange) { Text("Change").font(roboto(14, .medium)).foregroundStyle(Palette.appAccent) }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Palette.surfaceBg))
    }
}

// The key bar: the field with its eye, a new strong key, copy (Android KeyBar).
struct KeyBar: View {
    @Binding var key: String
    let enabled: Bool
    @State private var show = false
    var body: some View {
        HStack(spacing: 8) {
            ZStack(alignment: .trailing) {
                Group {
                    if show {
                        TextField("", text: $key, prompt: Text("Encryption key").foregroundColor(Palette.textMuted))
                    } else {
                        SecureField("", text: $key, prompt: Text("Encryption key").foregroundColor(Palette.textMuted))
                    }
                }
                .font(roboto(14)).foregroundStyle(Palette.textWhite)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .disabled(!enabled)
                .padding(.trailing, key.isEmpty ? 0 : 30)
                .accessibilityIdentifier("keyField")
                if !key.isEmpty {
                    Button { show.toggle() } label: {
                        Image(systemName: show ? "eye.slash.fill" : "eye.fill").font(.system(size: 13)).foregroundStyle(Palette.textMuted)
                            .frame(width: 26, height: 26)
                    }
                }
            }
            .padding(.horizontal, 10).frame(maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 8).fill(Palette.surfaceBg))
            Button {
                key = CouraContainer.strongKey()
                show = true
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath").font(.system(size: 15)).foregroundStyle(Palette.textWhite)
                    .frame(width: 34, height: 34).background(RoundedRectangle(cornerRadius: 8).fill(Palette.surfaceBg2))
            }
            .disabled(!enabled)
            .accessibilityIdentifier("newKey")
            Button {
                guard !key.isEmpty else { return }
                // A secret: off the clipboard after two minutes, and never synced to other devices.
                UIPasteboard.general.setItems([[UTType.plainText.identifier: key]],
                                              options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
                Toast.shared.show("Key copied")
            } label: {
                Image(systemName: "doc.on.doc").font(.system(size: 14)).foregroundStyle(Palette.textWhite)
                    .frame(width: 34, height: 34).background(RoundedRectangle(cornerRadius: 8).fill(Palette.surfaceBg2))
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8).frame(height: 52)
        .background(RoundedRectangle(cornerRadius: 12).fill(Palette.bgDark2))
    }
}

// What the key is worth, no rule imposed: weak, strong, very strong (Android StrengthMeter).
struct StrengthMeter: View {
    let key: String
    var body: some View {
        let classes = [key.contains { $0.isLowercase }, key.contains { $0.isUppercase }, key.contains { $0.isNumber },
                       key.contains { !$0.isLetter && !$0.isNumber }].filter { $0 }.count
        let s = key.count >= 16 && classes >= 3 ? 2 : key.count >= 10 && classes >= 2 ? 1 : 0
        let (label, color): (String, Color) = s == 2 ? ("Very strong", Color(hex: 0x16A34A))
            : s == 1 ? ("Strong", Color(hex: 0x84CC16)) : ("Weak", Palette.danger)
        HStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { i in
                RoundedRectangle(cornerRadius: 2).fill(i <= s ? color : Palette.textMuted.opacity(0.25)).frame(height: 4)
            }
            Text(LocalizedStringKey(label)).font(roboto(12, .semibold)).foregroundStyle(color).padding(.leading, 6)
        }
        .padding(.top, 8)
    }
}

struct PrimaryButton: View {
    let title: String
    let enabled: Bool
    var color: Color = Palette.appAccent
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(LocalizedStringKey(title)).font(roboto(16, .bold)).foregroundStyle(enabled ? .white : Palette.textMuted.opacity(0.6))
                .frame(maxWidth: .infinity).frame(height: 52)
                .background(RoundedRectangle(cornerRadius: 12).fill(enabled ? color : Color(hex: 0xE2E2E2)))
        }
        .disabled(!enabled)
    }
}

struct EncryptFileView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var dir = workDir()
    @State private var file: PickedFile?
    @State private var key = ""
    @State private var picking = false
    @State private var progress: Double?
    @State private var result: URL?
    @State private var error = ""
    @State private var exporting = false
    @State private var original: URL?
    @State private var saved = false

    private var outName: String {
        let base = file.map { ($0.name as NSString).deletingPathExtension } ?? ""
        return (base.isEmpty ? "coura" : base) + ".coura"
    }

    var body: some View {
        VStack(spacing: 0) {
            FilesPageHeader(title: "Encrypt a file") { if result != nil { reset() } else { dismiss() } }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let done = result { doneView(done) } else { form }
                }
                .padding(20)
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.item]) { r in
            if case .success(let url) = r, let p = importPicked(url, into: dir) { file = p; original = url; error = "" }
        }
        .fileExporter(isPresented: $exporting, document: result.map { FileDoc(url: $0) }, contentType: .data,
                      defaultFilename: outName) { r in
            switch r {
            case .success: saved = true; Toast.shared.show(".coura file saved.")
            // Cancelled by the user: nothing failed.
            case .failure(let e): if (e as? CocoaError)?.code != .userCancelled { Toast.shared.show("Upload failed") }
            }
        }
        .onDisappear { try? FileManager.default.removeItem(at: dir) }
    }

    @ViewBuilder private var form: some View {
        FilesSectionTitle(text: "File")
        if let f = file { FileCard(file: f, onChange: progress == nil ? { picking = true } : nil) }
        else { PickButton(label: "Choose a file") { picking = true } }
        FilesSectionTitle(text: "Key")
        KeyBar(key: $key, enabled: progress == nil)
        if !key.isEmpty { StrengthMeter(key: key) }
        if !error.isEmpty { Text(error).font(roboto(13)).foregroundStyle(Palette.danger).padding(.top, 10) }
        Spacer().frame(height: 24)
        if let p = progress {
            Text("Encrypting…").font(roboto(14)).foregroundStyle(Palette.textWhite).padding(.bottom, 8)
            // Spinning while the key is derived from the password (deliberately slow), then the share done.
            if p < 0 { ProgressView().tint(Palette.appAccent).frame(maxWidth: .infinity) }
            else { ProgressView(value: p).tint(Palette.appAccent) }
        } else {
            PrimaryButton(title: "Encrypt", enabled: file != nil && !key.isEmpty, action: encrypt)
                .accessibilityIdentifier("encrypt")
        }
    }

    @ViewBuilder private func doneView(_ done: URL) -> some View {
        VStack(spacing: 4) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 52)).foregroundStyle(Color(hex: 0x16A34A))
            Text("File encrypted").font(roboto(18, .bold)).foregroundStyle(Palette.textWhite).padding(.top, 6)
            Text(outName).font(roboto(13)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        ResultButtons(done: done, outName: outName, onSave: { exporting = true })
        FilesSectionTitle(text: "Your key")
        KeyBar(key: $key, enabled: false)
        Text("Keep your key safe: without it, nobody can open this file, not even you.")
            .font(roboto(13)).foregroundStyle(Palette.textMuted).lineSpacing(3).padding(.top, 10)
        if let orig = original {
            DestroyOriginal(saved: saved, folder: false) {
                let k = key
                return await Task.detached { () -> Int in
                    guard CouraContainer.verify(password: k, input: done) else { return 1 }
                    let scoped = orig.startAccessingSecurityScopedResource()
                    defer { if scoped { orig.stopAccessingSecurityScopedResource() } }
                    return destroyFile(orig) ? 0 : 2
                }.value
            }
        }
        Button { reset() } label: {
            Text("Encrypt another file").font(roboto(14, .medium)).foregroundStyle(Palette.appAccent)
        }
        .frame(maxWidth: .infinity).padding(.top, 20)
    }

    private func encrypt() {
        guard let f = file else { return }
        error = ""
        progress = -1
        let k = key, out = dir.appendingPathComponent(UUID().uuidString + ".coura")
        Task.detached {
            let ok = (try? CouraContainer.encrypt(password: k, input: f.url, name: f.name, mime: f.mime, output: out) { p in
                Task { @MainActor in progress = p }
            }) != nil
            await MainActor.run {
                progress = nil
                if ok { result = out } else { error = String(localized: "Encryption error.", bundle: AppLanguage.bundle) }
            }
        }
    }

    private func reset() {
        if let r = result { try? FileManager.default.removeItem(at: r) }
        result = nil; file = nil; key = ""; original = nil; saved = false
    }
}

struct DecryptFileView: View {
    // A .coura received in a conversation: opened straight on the key (Android showDecryptModal).
    var preset: URL? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var dir = workDir()
    @State private var file: PickedFile?
    @State private var key = ""
    @State private var picking = false
    @State private var busy = false
    @State private var shown = false
    @State private var error = ""
    @State private var preview: URL?
    @State private var archive: (url: URL, name: String)?

    // The decrypted files (a folder too, shown by ArchiveView) go when the page closes; not on the
    // form, which disappears when the archive page takes its place.
    var body: some View {
        ZStack { content }
            .onAppear {
                if let preset, file == nil {
                    file = importPicked(preset, into: dir)
                    if file == nil { error = String(localized: "File not found", bundle: AppLanguage.bundle) }
                }
            }
            .onDisappear { try? FileManager.default.removeItem(at: dir) }
    }

    @ViewBuilder private var content: some View {
        if let a = archive {
            ArchiveView(zip: a.url, name: a.name) { archive = nil }
                .toolbar(.hidden, for: .navigationBar)
        } else { form }
    }

    private var form: some View {
        VStack(spacing: 0) {
            FilesPageHeader(title: "Decrypt a .coura") { dismiss() }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    FilesSectionTitle(text: ".coura file")
                    if let f = file { FileCard(file: f, onChange: busy ? nil : { picking = true }) }
                    else { PickButton(label: "Choose a .coura file") { picking = true } }
                    FilesSectionTitle(text: "Key")
                    // Opened from a conversation: which key (Android coura_file_open_body).
                    if preset != nil {
                        Text("Enter the key used when the file was saved").font(roboto(12)).foregroundStyle(Palette.textMuted).padding(.bottom, 8)
                    }
                    // Paste while empty, then the eye that shows what was typed (Android); a red
                    // outline on a wrong key.
                    HStack {
                        Group {
                            if shown { TextField("", text: $key, prompt: Text("Decryption key").foregroundColor(Palette.textMuted)) }
                            else { SecureField("", text: $key, prompt: Text("Decryption key").foregroundColor(Palette.textMuted)) }
                        }
                        .font(roboto(15)).foregroundStyle(Palette.textWhite)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .disabled(busy)
                        if key.isEmpty {
                            Button {
                                if let s = UIPasteboard.general.string { key = s.trimmingCharacters(in: .whitespacesAndNewlines) }
                            } label: { Text("Paste").font(roboto(15, .medium)).foregroundStyle(Palette.appAccent) }
                        } else {
                            Button { shown.toggle() } label: {
                                Image(shown ? "mo_visibility_off" : "mo_visibility").renderingMode(.template).resizable()
                                    .frame(width: 22, height: 22).foregroundStyle(Palette.textMuted).frame(width: 40, height: 40)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.leading, 18).padding(.trailing, 6).frame(height: 60)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Palette.surfaceBg))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(error.isEmpty ? Color.clear : Palette.danger, lineWidth: 1.5))
                    if !error.isEmpty { Text(error).font(roboto(13)).foregroundStyle(Palette.danger).padding(.top, 10) }
                    Spacer().frame(height: 24)
                    if busy {
                        Text("Decrypting…").font(roboto(14)).foregroundStyle(Palette.textWhite).padding(.bottom, 8)
                        ProgressView().tint(Palette.appAccent)
                    } else {
                        PrimaryButton(title: "Decrypt", enabled: file != nil && !key.isEmpty, color: Color(hex: 0x16A34A), action: decrypt)
                    }
                    Text("The file opens in COURA. You can then save it as it originally was.")
                        .font(roboto(12)).foregroundStyle(Palette.textMuted).lineSpacing(3).padding(.top, 16)
                }
                .padding(20)
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.item]) { r in
            guard case .success(let url) = r else { return }
            if url.pathExtension.lowercased() != "coura" { Toast.shared.show("Select a .coura file"); return }
            if let p = importPicked(url, into: dir) { file = p; error = "" }
        }
        // The system viewer: images, videos, PDFs, documents; its share button saves the original.
        .fullScreenCover(isPresented: Binding(get: { preview != nil }, set: { if !$0 { preview = nil } })) {
            if let preview { DecryptedFileViewer(url: preview, onClose: { self.preview = nil }) }
        }
    }

    private func decrypt() {
        guard let f = file else { return }
        busy = true
        error = ""
        let k = key, out = dir
        Task.detached {
            let r = try? CouraContainer.decrypt(password: k, input: f.url, outputDir: out)
            await MainActor.run {
                busy = false
                if let r, r.mime == "application/zip", r.name.lowercased().hasSuffix(".zip") { archive = (r.url, r.name) }
                else if let r { preview = r.url } else { error = String(localized: "Wrong key or corrupted file.", bundle: AppLanguage.bundle) }
            }
        }
    }
}

// The .coura handed to the system "save to Files" sheet.
struct FileDoc: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let url: URL
    init(url: URL) { self.url = url }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { try FileWrapper(url: url) }
}

// A .coura received in a conversation (Android FileViewer's decrypt dialog): its key asked in a
// dialog, then the file shown as it originally was (an archive as its list).
struct CouraKeyDialog: View {
    let url: URL
    let onClose: () -> Void
    @State private var key = ""
    @State private var shown = false
    @State private var error = ""
    @State private var busy = false
    @State private var preview: URL?
    @State private var archive: (url: URL, name: String)?
    @State private var dir = workDir()
    @FocusState private var focused: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture(perform: onClose)
            VStack(alignment: .leading, spacing: 0) {
                Text("Open a .coura file").font(roboto(15, .bold)).foregroundStyle(Palette.textWhite)
                Text("Enter the key used when the file was saved").font(roboto(12)).foregroundStyle(Palette.textMuted).padding(.top, 4)
                HStack(spacing: 0) {
                    Group {
                        if shown { TextField("", text: $key, prompt: Text("Decryption key").foregroundColor(Palette.textMuted)) }
                        else { SecureField("", text: $key, prompt: Text("Decryption key").foregroundColor(Palette.textMuted)) }
                    }
                    .font(roboto(13)).foregroundStyle(Palette.textWhite).tint(Palette.textWhite)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().focused($focused)
                    .onChange(of: key) { _, _ in error = "" }
                    // Same eye as the Files tab's key field: shows what was typed.
                    if !key.isEmpty {
                        Button { shown.toggle() } label: {
                            Image(shown ? "mo_visibility_off" : "mo_visibility").renderingMode(.template).resizable()
                                .frame(width: 20, height: 20).foregroundStyle(Palette.textMuted).frame(width: 32, height: 32)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.leading, 12).padding(.trailing, 4).frame(height: 40)
                .background(RoundedRectangle(cornerRadius: 8).fill(Palette.surfaceBg))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Palette.border, lineWidth: 1))
                .padding(.top, 16)
                if !error.isEmpty { Text(error).font(roboto(12)).foregroundStyle(Palette.danger).padding(.top, 4) }
                HStack(spacing: 8) {
                    Button(action: onClose) {
                        Text("Cancel").font(roboto(13)).foregroundStyle(Palette.textMuted)
                            .frame(maxWidth: .infinity).frame(height: 40)
                            .background(RoundedRectangle(cornerRadius: 8).fill(scheme == .dark ? Color.white.opacity(0.08) : Color(hex: 0xF1F3F6)))
                    }
                    Button(action: decrypt) {
                        Group { if busy { ProgressView().tint(.white) } else { Text("Decrypt").font(roboto(13, .semibold)) } }
                            .foregroundStyle(.white).frame(maxWidth: .infinity).frame(height: 40)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Palette.accentBlue))
                    }
                    .disabled(busy)
                    .accessibilityIdentifier("couraDecrypt")
                }
                .buttonStyle(.plain)
                .padding(.top, 16)
            }
            .padding(20)
            .background(RoundedRectangle(cornerRadius: 16).fill(Palette.dialogBg))
            .padding(.horizontal, 24)
        }
        .onAppear { focused = true }
        .fullScreenCover(isPresented: Binding(get: { preview != nil }, set: { if !$0 { preview = nil; onClose() } })) {
            if let preview { DecryptedFileViewer(url: preview, onClose: { self.preview = nil; onClose() }) }
        }
        .fullScreenCover(isPresented: Binding(get: { archive != nil }, set: { if !$0 { archive = nil; onClose() } })) {
            if let a = archive { NavigationStack { ArchiveView(zip: a.url, name: a.name) { archive = nil; onClose() } } }
        }
    }

    private func decrypt() {
        guard !key.isEmpty else { error = String(localized: "Enter the key.", bundle: AppLanguage.bundle); return }
        busy = true
        let k = key, input = url, out = dir
        Task.detached {
            let r = try? CouraContainer.decrypt(password: k, input: input, outputDir: out)
            await MainActor.run {
                busy = false
                if let r, r.mime == "application/zip", r.name.lowercased().hasSuffix(".zip") { archive = (r.url, r.name) }
                else if let r { key = ""; preview = r.url }
                else { error = String(localized: "Wrong key or corrupted file.", bundle: AppLanguage.bundle) }
            }
        }
    }
}
