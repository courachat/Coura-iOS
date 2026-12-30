import SwiftUI
import UniformTypeIdentifiers

// "Save the file" (Android SaveFileModal): a plain copy on the device, or an encrypted .coura copy
// only COURA can open with the key chosen here. Several files: the same key for all of them.
struct SaveFilesSheet: View {
    let files: [Attachment]
    let onClose: () -> Void
    @State private var encrypted = false
    @State private var key = ""
    @State private var keyError = ""
    @State private var working = false
    @State private var docs: [ExportDoc] = []
    @State private var exporting = false
    @State private var exportName = ""

    var body: some View {
        ZStack {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture { if !working { onClose() } }
            VStack(alignment: .leading, spacing: 12) {
                Text(files.count == 1 ? String(localized: "Save the file", bundle: AppLanguage.bundle)
                                      : String(format: String(localized: "Save %lld files", bundle: AppLanguage.bundle), files.count))
                    .font(roboto(18, .semibold)).foregroundStyle(Palette.textWhite)
                Text(files.count == 1 ? files[0].name : String(format: String(localized: "%lld files selected", bundle: AppLanguage.bundle), files.count))
                    .font(roboto(13)).foregroundStyle(Palette.textMuted).lineLimit(1)
                choice("ctx.save.standard", "Saved on your device", icon: "square.and.arrow.down", on: !encrypted) { encrypted = false; save() }
                choice("Encrypted .coura", "Saved on your device, readable only in COURA with your key", icon: "lock", on: encrypted) { encrypted = true }
                if encrypted {
                    SecureField("", text: $key, prompt: Text("Encryption key").foregroundColor(Palette.textMuted))
                        .font(roboto(15)).foregroundStyle(Palette.textWhite).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .padding(12).overlay(RoundedRectangle(cornerRadius: 12).stroke(keyError.isEmpty ? Palette.border : Palette.danger, lineWidth: 1))
                    if !keyError.isEmpty { Text(keyError).font(roboto(12)).foregroundStyle(Palette.danger) }
                    Button { save() } label: {
                        HStack { if working { ProgressView().tint(.white) } else { Text("Save").font(roboto(15, .semibold)) } }
                            .foregroundStyle(.white).frame(maxWidth: .infinity).frame(height: 46)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Palette.appAccent))
                    }
                    .disabled(working)
                }
                Button(action: onClose) { Text("Cancel").font(roboto(14)).foregroundStyle(Palette.textMuted).frame(maxWidth: .infinity).frame(height: 36) }
            }
            .padding(20)
            .background(RoundedRectangle(cornerRadius: 24).fill(Palette.dialogBg))
            .padding(.horizontal, 24)
        }
        // One file keeps its name (".coura" added when encrypted); several go together.
        .fileExporter(isPresented: Binding(get: { exporting && docs.count == 1 }, set: { if !$0 { exporting = false } }), document: docs.first,
                      contentType: .data, defaultFilename: exportName) { r in
            if case .success = r { Toast.shared.show("✓ File saved") }
            onClose()
        }
        .fileExporter(isPresented: Binding(get: { exporting && docs.count > 1 }, set: { if !$0 { exporting = false } }), documents: docs, contentType: .data) { r in
            if case .success = r { Toast.shared.show("✓ File saved") }
            onClose()
        }
    }

    private func choice(_ title: LocalizedStringKey, _ body: LocalizedStringKey, icon: String, on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 18)).foregroundStyle(Palette.appAccent).frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(roboto(15, .semibold)).foregroundStyle(Palette.textWhite)
                    Text(body).font(roboto(12)).foregroundStyle(Palette.textMuted)
                }
                Spacer()
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 14).fill(on ? Palette.appAccent.opacity(0.1) : Palette.surfaceBg2))
        }
        .buttonStyle(.plain)
    }

    private func save() {
        if encrypted && key.trimmingCharacters(in: .whitespaces).isEmpty { keyError = String(localized: "Enter a key.", bundle: AppLanguage.bundle); return }
        keyError = ""
        working = true
        let list = files, k = key, enc = encrypted
        Task.detached {
            var out: [ExportDoc] = []
            for f in list {
                guard let url = f.localURL, FileManager.default.fileExists(atPath: url.path) else { continue }
                if enc {
                    let dest = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".coura")
                    guard (try? CouraContainer.encrypt(password: k, input: url, name: f.name, mime: f.mime, output: dest)) != nil,
                          let d = try? Data(contentsOf: dest) else { continue }
                    try? FileManager.default.removeItem(at: dest)
                    out.append(ExportDoc(data: d))
                } else if let d = try? Data(contentsOf: url) {
                    out.append(ExportDoc(data: d))
                }
            }
            await MainActor.run {
                working = false
                if out.isEmpty { Toast.shared.show("No downloaded file to save"); onClose(); return }
                docs = out
                exportName = list.count == 1 ? list[0].name + (enc ? ".coura" : "") : ""
                exporting = true
            }
        }
    }
}
