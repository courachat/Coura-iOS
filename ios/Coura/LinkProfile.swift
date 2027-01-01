import SwiftUI
import PhotosUI
import CryptoKit

// "My profile for this contact" (Android MyProfileForContactScreen): for a contact met through a
// one-time link, a photo and a name of its own, never the main ones. Both travel only inside that
// conversation's encrypted channel ("link_photo_set" with the image inline, "link_photo_removed",
// "link_name_set"). Reusing one photo for two link contacts would let them compare, so each sent
// photo's fingerprint is kept and a reuse is warned about.
@MainActor
enum LinkProfile {
    private static let d = AccountSpace.current.defaults
    private static func nameKey(_ conv: String) -> String { "coura.link.sentName." + conv }
    private static let hashesKey = "coura.link.sentPhotoHashes"
    static func sentPhotoKey(_ conv: String) -> String { "sent-" + conv }

    static func sentName(_ conv: String) -> String { d.string(forKey: nameKey(conv)) ?? "" }

    // Small enough to travel inline: centered square, smaller and smaller until the base64 fits
    // (Android compressToBase64).
    static func compressInline(_ image: UIImage) -> String {
        let attempts: [(CGFloat, CGFloat)] = [(640, 0.6), (640, 0.45), (480, 0.45), (480, 0.3), (320, 0.3), (256, 0.25), (192, 0.2)]
        for (size, quality) in attempts {
            if let data = ProfilePhotos.compress(image, maxSide: size, quality: quality) {
                let b64 = data.base64EncodedString()
                if b64.count <= 12_000 { return "data:image/jpeg;base64," + b64 }
            }
        }
        let data = ProfilePhotos.compress(image, maxSide: 128, quality: 0.15) ?? Data()
        return "data:image/jpeg;base64," + data.base64EncodedString()
    }

    static func hash(_ b64: String) -> String { SHA256.hash(data: Data(b64.utf8)).map { String(format: "%02x", $0) }.joined() }

    // Another link conversation this image already went to, if any.
    static func reuse(_ hash: String, excluding conv: String) -> String? {
        let all = d.dictionary(forKey: hashesKey) as? [String: [String]] ?? [:]
        return all[hash]?.first { $0 != conv }
    }

    private static func send(_ conv: String, _ body: [String: Any]) async -> Bool {
        await LinkEngine.shared.sendText(conv, text: jsonString(body), id: UUID().uuidString.lowercased(),
                                         ts: Int64(TrustedClock.now * 1000))
    }

    // Kept here even when the send fails: like every link message, it goes when the link is back.
    static func sendPhoto(_ conv: String, b64: String, hash: String) async -> Bool {
        let ok = await send(conv, ["type": "link_photo_set", "data": b64])
        let pure = b64.components(separatedBy: "base64,").last ?? b64
        ProfilePhotos.shared.setStored(sentPhotoKey(conv), jpeg: Data(base64Encoded: pure))
        var all = d.dictionary(forKey: hashesKey) as? [String: [String]] ?? [:]
        if !(all[hash] ?? []).contains(conv) { all[hash, default: []].append(conv) }
        d.set(all, forKey: hashesKey)
        return ok
    }

    static func removePhoto(_ conv: String) async {
        _ = await send(conv, ["type": "link_photo_removed"])
        ProfilePhotos.shared.setStored(sentPhotoKey(conv), jpeg: nil)
    }

    // An emptied field sends my usual nickname: on the other side a name is always a real string.
    static func commitName(_ conv: String, draft: String, fallback: String) {
        let clean = LinkEngine.sanitize(draft)
        guard clean != sentName(conv) else { return }
        d.set(clean, forKey: nameKey(conv))
        let toSend = clean.isEmpty ? fallback : clean
        guard !toSend.isEmpty else { return }
        Task {
            if await send(conv, ["type": "link_name_set", "data": toSend]) { Toast.shared.show("✓ Name saved") }
        }
    }

    static func reset() {
        for k in d.dictionaryRepresentation().keys where k.hasPrefix("coura.link.sentName.") { d.removeObject(forKey: k) }
        d.removeObject(forKey: hashesKey)
    }
}

struct MyProfileForContactView: View {
    let convId: String
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject var account: Account
    @ObservedObject private var photos = ProfilePhotos.shared
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var editing = false
    @FocusState private var focused: Bool
    @State private var picking = false
    @State private var picked: PhotosPickerItem?
    @State private var cropSource: UIImage?
    @State private var fullscreen = false
    @State private var pending: (b64: String, hash: String)?
    @State private var reused = false
    @State private var confirmChecked = false
    @State private var askRemove = false

    private var placeholder: String { account.displayName.isEmpty ? String(localized: "Link contact", bundle: AppLanguage.bundle) : account.displayName }

    var body: some View {
        let photo = photos.image(LinkProfile.sentPhotoKey(convId))
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { commit(); dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                Text("My profile for this contact").font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite)
                Spacer()
            }
            .padding(.horizontal, 4).padding(.vertical, 8)
            .background(Palette.bgDark2)
            Rectangle().fill(Palette.border).frame(height: 1)
            ScrollView {
                VStack(spacing: 0) {
                    ZStack {
                        Circle().fill(Palette.surfaceBg2)
                        if let photo {
                            Image(uiImage: photo).resizable().scaledToFill().frame(width: 96, height: 96).clipShape(Circle())
                        } else {
                            Image(systemName: "camera.badge.ellipsis").font(.system(size: 30)).foregroundStyle(Palette.textMuted)
                        }
                    }
                    .frame(width: 96, height: 96)
                    .onTapGesture { if photo != nil { fullscreen = true } else { picking = true } }
                    .padding(.top, 32)
                    (photo != nil ? Text("Change photo") : Text("Choose a photo")).font(roboto(13, .semibold)).foregroundStyle(Palette.accentBlue)
                        .padding(.top, 10).onTapGesture { picking = true }
                    Rectangle().fill(Palette.border).frame(height: 1).padding(.top, 28)
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Name sent to this contact").font(roboto(12)).kerning(1).foregroundStyle(scheme == .dark ? Palette.teal : Palette.accentBlue)
                        if editing {
                            TextField(placeholder, text: $draft)
                                .font(roboto(15)).foregroundStyle(Palette.textWhite)
                                .focused($focused)
                                .submitLabel(.done)
                                .onSubmit { commit(); editing = false }
                                .onChange(of: draft) { _, v in if v.count > Account.displayNameMax { draft = String(v.prefix(Account.displayNameMax)) } }
                                .onChange(of: focused) { _, f in if !f && editing { commit(); editing = false } }
                                .padding(.horizontal, 14).frame(height: 50)
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(focused ? Palette.accentBlue : Palette.border, lineWidth: 1))
                                .padding(.top, 10)
                            Text("Confirm").font(roboto(14, .semibold)).foregroundStyle(.white)
                                .padding(.horizontal, 18).padding(.vertical, 10)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Palette.accentBlue))
                                .onTapGesture { commit(); editing = false }
                                .padding(.top, 10)
                        } else {
                            HStack(spacing: 8) {
                                Image("coura_edit").renderingMode(.template).resizable().frame(width: 16, height: 16).foregroundStyle(Palette.accentBlue)
                                Text(draft.isEmpty ? placeholder : draft).font(roboto(15)).foregroundStyle(Palette.textWhite)
                            }
                            .padding(.top, 10)
                            .contentShape(Rectangle())
                            .onTapGesture { editing = true; focused = true }
                        }
                        Text("This name replaces your usual nickname for this contact only. If this contact already renamed you on their side, their choice takes priority.")
                            .font(roboto(11)).foregroundStyle(Palette.textMuted).lineSpacing(2).padding(.top, 8)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 24)
                }
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { draft = LinkProfile.sentName(convId) }
        .photosPicker(isPresented: $picking, selection: $picked, matching: .images)
        .onChange(of: picked) { _, item in
            guard let item else { return }
            picked = nil
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let img = UIImage(data: data) { cropSource = img }
                else { Toast.shared.show("⛔ Could not load the photo") }
            }
        }
        .fullScreenCover(isPresented: Binding(get: { cropSource != nil }, set: { if !$0 { cropSource = nil } })) {
            if let src = cropSource {
                ProfilePhotoCropView(source: src, onCancel: { cropSource = nil }) { cropped in
                    cropSource = nil
                    let b64 = LinkProfile.compressInline(cropped)
                    let h = LinkProfile.hash(b64)
                    confirmChecked = false
                    reused = LinkProfile.reuse(h, excluding: convId) != nil
                    pending = (b64, h)
                }
            }
        }
        .fullScreenCover(isPresented: $fullscreen) {
            if let img = photos.image(LinkProfile.sentPhotoKey(convId)) {
                ProfilePhotoFullscreen(image: img, editable: true, onDismiss: { fullscreen = false },
                                       onEdit: { fullscreen = false; picking = true }, onDelete: { fullscreen = false; askRemove = true })
            }
        }
        .overlay {
            if pending != nil && reused {
                ConfirmDialog(title: "Image already used",
                              message: "You've already sent this photo to another link contact. Reusing it could let those two people realize they're talking to the same person.",
                              confirm: "Continue anyway", onCancel: { pending = nil }) { reused = false }
            } else if let p = pending {
                SendPhotoDialog(checked: $confirmChecked, onCancel: { pending = nil }) {
                    pending = nil
                    Task {
                        let ok = await LinkProfile.sendPhoto(convId, b64: p.b64, hash: p.hash)
                        Toast.shared.show(ok ? "✓ Photo sent" : "⚠ Photo saved, it will be sent once you reconnect")
                    }
                }
            } else if askRemove {
                ConfirmDialog(title: "Remove the photo?", message: "The photo will no longer be shown to this contact.",
                              confirm: "Remove", danger: true, onCancel: { askRemove = false }) {
                    askRemove = false
                    Task { await LinkProfile.removePhoto(convId) }
                }
            }
        }
    }

    private func commit() { LinkProfile.commitName(convId, draft: draft, fallback: account.displayName) }
}

// A plain two-button dialog in COURA's style.
private struct ConfirmDialog: View {
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    let confirm: LocalizedStringKey
    var danger = false
    let onCancel: () -> Void
    let onConfirm: () -> Void
    var body: some View {
        ZStack {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture(perform: onCancel)
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(roboto(16, .bold)).foregroundStyle(Palette.textWhite)
                Text(message).font(roboto(13)).foregroundStyle(Palette.textMuted).lineSpacing(3)
                HStack(spacing: 20) {
                    Spacer()
                    Button(action: onCancel) { Text("Cancel").font(roboto(14, .semibold)).foregroundStyle(Palette.textMuted) }
                    Button(action: onConfirm) { Text(confirm).font(roboto(14, .semibold)).foregroundStyle(danger ? Palette.danger : Palette.accentBlue) }
                }
                .padding(.top, 8)
            }
            .padding(24)
            .background(RoundedRectangle(cornerRadius: 20).fill(Palette.bgDark2))
            .padding(.horizontal, 32)
        }
    }
}

// Asked on every send (never remembered): a photo once delivered cannot be taken back.
private struct SendPhotoDialog: View {
    @Binding var checked: Bool
    let onCancel: () -> Void
    let onSend: () -> Void
    var body: some View {
        ZStack {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture(perform: onCancel)
            VStack(alignment: .leading, spacing: 12) {
                Text("Send this photo?").font(roboto(16, .bold)).foregroundStyle(Palette.textWhite)
                Text("Choose a photo different from your usual profile photo.").font(roboto(13)).foregroundStyle(Palette.textMuted).lineSpacing(3)
                HStack(spacing: 10) {
                    Image(systemName: checked ? "checkmark.square.fill" : "square").font(.system(size: 20))
                        .foregroundStyle(checked ? Palette.accentBlue : Palette.textMuted)
                    Text("I confirm this isn't my main profile photo").font(roboto(12)).foregroundStyle(Palette.textWhite)
                }
                .contentShape(Rectangle())
                .onTapGesture { checked.toggle() }
                .padding(.top, 2)
                HStack(spacing: 20) {
                    Spacer()
                    Button(action: onCancel) { Text("Cancel").font(roboto(14, .semibold)).foregroundStyle(Palette.textMuted) }
                    Button(action: onSend) { Text("Send").font(roboto(14, .semibold)).foregroundStyle(checked ? Palette.accentBlue : Palette.textMuted) }
                        .disabled(!checked)
                }
                .padding(.top, 8)
            }
            .padding(24)
            .background(RoundedRectangle(cornerRadius: 20).fill(Palette.bgDark2))
            .padding(.horizontal, 32)
        }
    }
}
