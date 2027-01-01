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
    @State private var showKey = false
    @State private var saved = 0
    @Environment(\.colorScheme) private var scheme
    @FocusState private var keyFocused: Bool

    // Files already encrypted (.coura): saved as they are at once, no choice asked (Android).
    private var allCoura: Bool { !files.isEmpty && files.allSatisfy { $0.name.lowercased().hasSuffix(".coura") } }

    var body: some View {
        ZStack {
            // Kept so the save sheet has a view to hang on while nothing else shows.
            Color.clear.frame(width: 1, height: 1)
            if !allCoura {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture { if !working { onClose() } }
            VStack(alignment: .leading, spacing: 10) {
                Text(files.count == 1 ? String(localized: "Save the file", bundle: AppLanguage.bundle)
                                      : String(format: String(localized: "Save %lld files", bundle: AppLanguage.bundle), files.count))
                    .font(roboto(18, .semibold)).foregroundStyle(Palette.textWhite).padding(.horizontal, 4)
                Text(files.count == 1 ? files[0].name : String(format: String(localized: "%lld files selected", bundle: AppLanguage.bundle), files.count))
                    .font(roboto(13)).foregroundStyle(Palette.textMuted).lineLimit(1).truncationMode(.middle)
                    .padding(.horizontal, 4)
                // Two separate cards with a thin outline (Android SaveChoiceRow).
                choice("ctx.save.standard", "Saved on your device", icon: "mi_download", expanded: nil) { encrypted = false; save() }
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Palette.border, lineWidth: 1))
                    .padding(.top, 6)
                VStack(spacing: 0) {
                    choice("Encrypted .coura", "Saved on your device, readable only in COURA with your key", icon: "coura_lock", expanded: encrypted) {
                        withAnimation(.easeInOut(duration: 0.2)) { encrypted.toggle() }
                        if encrypted { keyFocused = true }
                    }
                    if encrypted {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 0) {
                                Group {
                                    if showKey { TextField("", text: $key, prompt: Text("Encryption key").foregroundColor(Palette.textMuted)) }
                                    else { SecureField("", text: $key, prompt: Text("Encryption key").foregroundColor(Palette.textMuted)) }
                                }
                                .font(roboto(15)).foregroundStyle(Palette.textWhite).tint(Palette.appAccent)
                                .textInputAutocapitalization(.never).autocorrectionDisabled().focused($keyFocused)
                                .padding(.vertical, 13)
                                .onChange(of: key) { _, _ in keyError = "" }
                                // The eye shows what was typed (as the Files tab's key field).
                                if !key.isEmpty {
                                    Button { showKey.toggle() } label: {
                                        Image(systemName: showKey ? "eye.slash" : "eye").font(.system(size: 17)).foregroundStyle(Palette.textMuted)
                                            .frame(width: 36, height: 36)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.leading, 14).padding(.trailing, 6)
                            .background(RoundedRectangle(cornerRadius: 12).fill(scheme == .dark ? Palette.surfaceBg : Color.white))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(!keyError.isEmpty ? Palette.danger : keyFocused ? Palette.appAccent : Palette.border,
                                                                              lineWidth: keyFocused || !keyError.isEmpty ? 1.5 : 1))
                            if !keyError.isEmpty { Text(keyError).font(roboto(12.5)).foregroundStyle(Palette.danger).padding(.top, 6).padding(.leading, 4) }
                            Button { save() } label: {
                                HStack { if working { ProgressView().tint(.white) } else { Text("Save encrypted").font(roboto(15, .semibold)) } }
                                    .foregroundStyle(.white).frame(maxWidth: .infinity).frame(height: 48)
                                    .background(RoundedRectangle(cornerRadius: 12).fill(Palette.appAccent))
                            }
                            .buttonStyle(.plain)
                            .disabled(working)
                            .padding(.top, 12)
                        }
                        .padding(.horizontal, 14).padding(.top, 2).padding(.bottom, 14)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Palette.border, lineWidth: 1))
                Button(action: onClose) { Text("Cancel").font(roboto(14)).foregroundStyle(Palette.textMuted).frame(maxWidth: .infinity).frame(height: 40) }
                    .disabled(working)
            }
            .padding(.horizontal, 20).padding(.top, 22).padding(.bottom, 8)
            .background(RoundedRectangle(cornerRadius: 24).fill(Palette.dialogBg))
            .padding(.horizontal, 24)
            }
        }
        .onAppear { if allCoura { encrypted = false; save() } }
        // One file keeps its name (".coura" added when encrypted); several go together.
        .fileExporter(isPresented: Binding(get: { exporting && docs.count == 1 }, set: { if !$0 { exporting = false } }), document: docs.first,
                      contentType: .data, defaultFilename: exportName) { r in
            if case .success = r { Toast.shared.show(saved == 1 ? String(localized: "✓ File saved", bundle: AppLanguage.bundle) : String(format: String(localized: "✓ %lld files saved", bundle: AppLanguage.bundle), saved)) }
            onClose()
        }
        .fileExporter(isPresented: Binding(get: { exporting && docs.count > 1 }, set: { if !$0 { exporting = false } }), documents: docs, contentType: .data) { r in
            if case .success = r { Toast.shared.show(saved == 1 ? String(localized: "✓ File saved", bundle: AppLanguage.bundle) : String(format: String(localized: "✓ %lld files saved", bundle: AppLanguage.bundle), saved)) }
            onClose()
        }
    }

    // Icon in a tinted circle, title and one-line explanation; the encrypted choice's chevron turns
    // while its key field is open.
    private func choice(_ title: LocalizedStringKey, _ body: LocalizedStringKey, icon: String, expanded: Bool?, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(icon).renderingMode(.template).resizable().frame(width: 20, height: 20).foregroundStyle(Palette.appAccent)
                    .frame(width: 38, height: 38).background(Circle().fill(Palette.appAccent.opacity(0.14)))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(roboto(15, .medium)).foregroundStyle(Palette.textWhite)
                    Text(body).font(roboto(13)).foregroundStyle(Palette.textMuted).lineSpacing(1)
                }
                Spacer(minLength: 0)
                if let expanded {
                    Image(systemName: "chevron.down").font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.textMuted)
                        .rotationEffect(.degrees(expanded ? 180 : 0)).padding(.leading, 8)
                }
            }
            .padding(14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(working)
    }

    private func save() {
        if encrypted && key.trimmingCharacters(in: .whitespaces).isEmpty { keyError = String(localized: "Enter a key.", bundle: AppLanguage.bundle); return }
        saved = files.count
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
                          let d = try? Data(contentsOf: dest) else {
                        await MainActor.run { keyError = String(localized: "Encryption error.", bundle: AppLanguage.bundle) }
                        continue
                    }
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
                exportName = list.count == 1 ? (enc ? (list[0].name as NSString).deletingPathExtension + ".coura" : list[0].name) : ""
                exporting = true
            }
        }
    }
}
