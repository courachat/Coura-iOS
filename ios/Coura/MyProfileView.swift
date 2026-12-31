import SwiftUI
import PhotosUI
import CoreImage.CIFilterBuiltins

// "My profile", as Android's MyProfileScreen: the header with the scanner, the "My ID" and
// "One-time link" tabs, the avatar with its camera badge, the name (tap to edit), the ID (tap to
// copy), the QR code in its blue frame, and the share buttons.
struct MyProfileView: View {
    @EnvironmentObject var account: Account
    @EnvironmentObject var chats: ChatStore
    @ObservedObject private var photos = ProfilePhotos.shared
    @Environment(\.dismiss) private var dismiss
    // Photo: the picker (for the ID tab or the link tab), the photo to crop, the fullscreen view.
    @State private var picking = false
    @State private var pickingLink = false
    @State private var picked: PhotosPickerItem?
    @State private var cropSource: UIImage?
    @State private var fullscreen = false
    @Environment(\.colorScheme) private var scheme
    @State private var tab = 0
    @State private var qrShare: UIImage?
    @State private var scanning = false
    // The name a link contact sees (Android MyLinkDisplayName), apart from the ID profile's.
    @AppStorage("coura.linkDisplayName") private var linkName = ""
    @AppStorage("coura.linkNameAsked") private var linkNameAsked = false
    // A share waiting for the name question ("qr" or "link").
    @State private var askName: String?
    // The one-time QR shown (renewed every minute) and a one-time link being shared.
    @State private var screenLink: String?
    // When the QR shown was made, and the time now: the ring empties until it renews (Android qrProgress).
    @State private var screenCreatedAt: Int64 = 0
    @State private var nowMs: Int64 = Int64(TrustedClock.now * 1000)
    @State private var sharedLink: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                Text("My profile").font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite)
                    .padding(.leading, 4)
                Spacer()
                // Scan a contact's QR code (Android MyProfileScreen scanner).
                Button { scanning = true } label: {
                    Image(systemName: "qrcode.viewfinder").font(.system(size: 22))
                        .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("profileScan")
            }
            .padding(.horizontal, 4).padding(.vertical, 8)
            .background(Palette.bgDark2)

            HStack(spacing: 0) {
                ForEach([(0, "My ID"), (1, "One-time link")], id: \.0) { index, label in
                    let selected = tab == index
                    VStack(spacing: 0) {
                        Text(LocalizedStringKey(label)).font(roboto(13.5, .semibold))
                            .foregroundStyle(selected ? Palette.accentBlue : Palette.textMuted)
                            .padding(.vertical, 13)
                        Rectangle().fill(selected ? Palette.accentBlue : .clear).frame(height: 3)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { tab = index }
                    .accessibilityIdentifier("profileTab\(index)")
                }
            }
            .background(Palette.bgDark2)
            Rectangle().fill(Palette.border.opacity(0.3)).frame(height: 1)

            ScrollView {
                VStack(spacing: 0) {
                    if tab == 0 { myIdTab } else { linkTab }
                }
                .padding(24)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        // Asked once, on first open, when there is none (Android showNamePrompt).
        .onAppear { if linkName.isEmpty && !linkNameAsked { askName = "open" } }
        // The link shown on the one-time tab was used: nothing left to do here (Android).
        .onReceive(NotificationCenter.default.publisher(for: .linkEstablished)) { _ in if tab == 1 { dismiss() } }
        .overlay {
            if let kind = askName {
                LinkNamePrompt { name in
                    askName = nil
                    linkNameAsked = true
                    if let name, !name.isEmpty { linkName = name }
                    if kind != "open" { shareOneTime(kind) }
                }
            }
        }
        .fullScreenCover(isPresented: $scanning) {
            QrScannerView(onResult: { raw in scanning = false; scanned(raw) }, onDismiss: { scanning = false })
        }
        .sheet(isPresented: Binding(get: { qrShare != nil }, set: { if !$0 { qrShare = nil } })) {
            if let qrShare { ActivityView(items: [qrShare]).presentationDetents([.medium, .large]) }
        }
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
                    if pickingLink { photos.setLinkPhoto(cropped) } else { photos.setMine(cropped, account: account, chats: chats) }
                    Toast.shared.show("✓ Profile photo updated")
                }
            }
        }
        .fullScreenCover(isPresented: $fullscreen) {
            if let img = photos.image(pickingLink ? ProfilePhotos.myLinkKey : ProfilePhotos.myKey) {
                ProfilePhotoFullscreen(image: img, editable: true, onDismiss: { fullscreen = false }, onEdit: {
                    fullscreen = false; picking = true
                }, onDelete: {
                    fullscreen = false
                    if pickingLink { photos.deleteLinkPhoto() } else { photos.deleteMine(account: account, chats: chats) }
                    Toast.shared.show("✓ Profile photo removed")
                })
            }
        }
    }

    private var myId: String { account.couraId ?? "" }

    // No photo yet: the picker; otherwise the photo fullscreen, with change and delete.
    // A scanned code: an invitation connects, another COURA link opens as from another app, a
    // contact's ID (or "add" link) is looked up and its conversation opens.
    private func scanned(_ raw: String) {
        if CouraLink.isType(raw, "invite") { CallLinkSignals.shared.connect(raw); return }
        if NewConversationView.isOtherCouraLink(raw) { CallLinkSignals.shared.open(raw); return }
        var text = raw.trimmingCharacters(in: .whitespaces)
        for prefix in ["https://link.courachat.org/add/", "https://link.coura-app.org/add/", "coura://add/"] where text.lowercased().hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
        }
        // The exact key next to the ID, checked and kept before anything is looked up.
        if Messenger.pinFromCode(text) == false { Toast.shared.show("✗ Invalid format (e.g. KP9-RUJ-RWW)"); return }
        let id = (text.split(separator: "/").first.map(String.init) ?? "").uppercased()
        guard id.range(of: "^[A-Z0-9]{3}-[A-Z0-9]{3}(-[A-Z0-9]{3})?$", options: .regularExpression) != nil else {
            Toast.shared.show("⚠ Invalid QR code"); return
        }
        if id == account.couraId { Toast.shared.show("⚠ This is your own QR code, not a contact's"); return }
        Toast.shared.show("Loading…")
        Task {
            do {
                _ = try await Messenger.fetchPeer(id, relays: RelayPool(), strict: true)
                Toast.shared.show(String(format: String(localized: "✓ Contact scanned: %@", bundle: AppLanguage.bundle), id))
                dismiss()
                CallLinkSignals.shared.openChat = id
            } catch Messenger.Failure.ambiguous {
                Toast.shared.show(String(localized: "⚠ Several accounts match this ID — check the security fingerprint or the QR code before going on", bundle: AppLanguage.bundle))
            } catch let f as Messenger.Failure where f == .idNotFound || f == .keysNotFound {
                Toast.shared.show(String(localized: "✗ ID not found", bundle: AppLanguage.bundle))
            } catch {
                // No relay answered: not "not found", which would be false (as the new chat screen).
                Toast.shared.show(String(localized: "⚠ Unstable connection — try again", bundle: AppLanguage.bundle))
            }
        }
    }

    // A one-time QR code or link to share; asked for a name first, once, when there is none.
    private func shareOneTime(_ kind: String) {
        if linkName.isEmpty && !linkNameAsked { askName = kind; return }
        guard let l = LinkEngine.shared.sharedInvite()?.link else { Toast.shared.show("⚠ Couldn't create the invitation link"); return }
        if kind == "qr" { qrShare = renderQrCard(l, name: linkName, couraId: nil) } else { sharedLink = l }
    }

    private func avatarTapped(link: Bool) {
        pickingLink = link
        if photos.image(link ? ProfilePhotos.myLinkKey : ProfilePhotos.myKey) != nil { fullscreen = true } else { picking = true }
    }
    // My ID, then my exact key: whoever scans or taps it reaches this account (CouraLink.build).
    private var addLink: String {
        "https://link.courachat.org/add/" + (account.pubkeyHex.map { "\(myId)/\($0)" } ?? myId)
    }

    @ViewBuilder private var myIdTab: some View {
        ZStack(alignment: .bottomTrailing) {
            ProfileAvatar(id: myId, name: account.displayName, size: 72, fontSize: 24, photoKey: ProfilePhotos.myKey)
            if photos.image(ProfilePhotos.myKey) == nil { CameraBadge() }
        }
        .contentShape(Circle())
        .onTapGesture { avatarTapped(link: false) }
        .accessibilityIdentifier("myAvatar")
        EditableName(name: $account.displayName).padding(.top, 6)
        IdCopyRow(id: myId).padding(.top, 10)
        QrBox(link: addLink, onScan: { scanning = true }).padding(.top, 18)
        Text("Your permanent ID, QR code and link.\nAnyone who has them can contact you.")
            .font(roboto(13)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center)
            .lineSpacing(3).padding(.horizontal, 8).padding(.top, 14)
        PrimaryShareButton(title: "Share my QR code") { qrShare = renderQrCard(addLink, name: account.displayName, couraId: myId) }.padding(.top, 18)
        OutlinedShareButton(title: "Share my link", shareText: addLink).padding(.top, 8)
    }

    // The one-time QR (renewed every minute, valid 5 min) and the one-time link (24 h), each used
    // once (Android InviteManager).
    @ViewBuilder private var linkTab: some View {
        ZStack(alignment: .bottomTrailing) {
            ZStack {
                Circle().fill(Palette.accentBlue.opacity(0.15))
                if let img = photos.image(ProfilePhotos.myLinkKey) {
                    Image(uiImage: img).resizable().scaledToFill().frame(width: 72, height: 72).clipShape(Circle())
                } else {
                    Image(systemName: "link").font(.system(size: 26, weight: .medium)).foregroundStyle(Palette.accentBlue)
                }
            }
            .frame(width: 72, height: 72)
            if photos.image(ProfilePhotos.myLinkKey) == nil { CameraBadge() }
        }
        .contentShape(Circle())
        .onTapGesture { avatarTapped(link: true) }
        EditableName(name: $linkName).padding(.top, 6)
        QrBox(link: screenLink, onScan: { scanning = true }).padding(.top, 18)
            // Renewed once the one shown is a minute old (its own age, not since this screen opened).
            .task {
                while !Task.isCancelled {
                    nowMs = Int64(TrustedClock.now * 1000)
                    if screenLink == nil || nowMs - screenCreatedAt >= LinkEngine.screenRotateMs {
                        let i = LinkEngine.shared.screenInvite()
                        screenLink = i?.link
                        screenCreatedAt = i?.createdAt ?? nowMs
                        if i == nil { Toast.shared.show("⚠ Couldn't generate the invitation QR code") }
                    }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }
        HStack(spacing: 8) {
            let left = max(0, min(1, 1 - Double(nowMs - screenCreatedAt) / Double(LinkEngine.screenRotateMs)))
            ZStack {
                Circle().stroke(Palette.accentBlue.opacity(0.15), lineWidth: 2)
                Circle().trim(from: 0, to: screenLink == nil ? 0 : left).stroke(Palette.accentBlue, lineWidth: 2).rotationEffect(.degrees(-90))
            }
            .frame(width: 14, height: 14)
            Text("This QR code renews automatically").font(roboto(13)).foregroundStyle(Palette.textMuted)
        }
        .padding(.top, 14)
        Text("To invite someone remotely, share a link (24 h, single use).")
            .font(roboto(13)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center)
            .lineSpacing(3).padding(.horizontal, 8).padding(.top, 6)
        PrimaryShareButton(title: "Share a QR code") { shareOneTime("qr") }.padding(.top, 18)
        Button { shareOneTime("link") } label: {
            HStack(spacing: 6) {
                Image("ic_share").renderingMode(.template).resizable().frame(width: 15, height: 15)
                Text("Share a one-time link").font(roboto(14, .semibold))
            }
            .foregroundStyle(Palette.accentBlue)
            .frame(maxWidth: .infinity).frame(height: 44)
            .background(RoundedRectangle(cornerRadius: 12).fill(Palette.accentBlue.opacity(0.10)))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Palette.accentBlue, lineWidth: 1))
        }
        .padding(.top, 8)
        .sheet(isPresented: Binding(get: { sharedLink != nil }, set: { if !$0 { sharedLink = nil } })) {
            ActivityView(items: [sharedLink ?? ""]).presentationDetents([.medium, .large])
        }
    }
}

private struct CameraBadge: View {
    var body: some View {
        ZStack {
            Circle().fill(Palette.accentBlue)
            Image(systemName: "camera.fill").font(.system(size: 10)).foregroundStyle(.white)
        }
        .frame(width: 22, height: 22)
    }
}

// The name, tap to edit; saved on every keystroke, closed with Done or by leaving the field.
// "Which name should we show?" before the first one-time share without a name (Android
// DisplayNamePrompt): the person who scans sees it; skipping is fine, asked once.
struct LinkNamePrompt: View {
    let onDone: (String?) -> Void
    @State private var name = ""
    var body: some View {
        MaterialAlert(title: "Which name should we show?", confirm: "Save", dismiss: "Skip", onDismiss: { onDone(nil) },
                      onConfirm: { onDone(name.trimmingCharacters(in: .whitespaces)) }) {
            VStack(alignment: .leading, spacing: 10) {
                Text("The person who scans your QR code will see this name. You can change it here at any time.")
                    .font(roboto(14)).foregroundStyle(Palette.textMuted)
                TextField("", text: $name, prompt: Text("Add a display name").foregroundColor(Palette.textMuted.opacity(0.6)))
                    .font(roboto(15)).foregroundStyle(Palette.textWhite).padding(10)
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Palette.border, lineWidth: 1))
                    .onChange(of: name) { _, v in if v.count > Account.displayNameMax { name = String(v.prefix(Account.displayNameMax)) } }
            }
        }
    }
}

private struct EditableName: View {
    @Binding var name: String
    @State private var editing = false
    @FocusState private var focused: Bool

    var body: some View {
        if editing {
            TextField("", text: $name, prompt: Text("Add a display name").foregroundColor(Palette.textMuted.opacity(0.5)))
                .font(roboto(14)).foregroundStyle(Palette.textWhite).multilineTextAlignment(.center)
                .submitLabel(.done)
                .focused($focused)
                .padding(.horizontal, 16).frame(height: 56)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Palette.accentBlue, lineWidth: 1))
                .containerRelativeFrame(.horizontal) { w, _ in w * 0.8 }
                .onChange(of: name) { _, v in if v.count > Account.displayNameMax { name = String(v.prefix(Account.displayNameMax)) } }
                .onSubmit { close() }
                .onChange(of: focused) { _, f in if !f { close() } }
                .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { focused = true } }
                .accessibilityIdentifier("profileNameField")
        } else {
            Text(name.isEmpty ? "My profile" : name)
                .font(roboto(15, .bold))
                .foregroundStyle(name.isEmpty ? Palette.textWhite.opacity(0.85) : Palette.textWhite)
                .onTapGesture { editing = true }
                .accessibilityIdentifier("profileName")
        }
    }

    private func close() {
        guard editing else { return }
        editing = false
        Toast.shared.show("✓ Name saved")
    }
}

// The ID in clear with a copy icon; a tap copies it, the icon turns into a check for a moment.
private struct IdCopyRow: View {
    let id: String
    @State private var copied = false
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let tint = scheme == .dark ? Palette.teal : Palette.accentBlue
        HStack(spacing: 6) {
            Text(id).font(mono(13, .medium)).foregroundStyle(tint)
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: copied ? 13 : 11, weight: copied ? .semibold : .regular))
                .foregroundStyle(copied ? tint : tint.opacity(0.5))
                .frame(width: 14, height: 14)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            UIPasteboard.general.string = id
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            Toast.shared.show("✓ ID copied")
            withAnimation { copied = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { withAnimation { copied = false } }
        }
        .accessibilityIdentifier("profileId")
    }
}

// Blue frame, white card, the QR code with COURA's logo in the middle, and the "Scan" caption.
// My QR code as an image to send, on white so any scanner reads it.
@MainActor func renderQr(_ link: String) -> UIImage? {
    let r = ImageRenderer(content: QrBox(link: link).padding(24).background(Color.white).environment(\.colorScheme, .light))
    r.scale = 3
    return r.uiImage
}

struct QrBox: View {
    let link: String?
    // The QR code itself is the tap target (Android QrBox onScanClick): "Scan" is only a caption.
    var onScan: (() -> Void)? = nil
    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if let link, let image = Self.qrImage(link) {
                    Image(uiImage: image).interpolation(.none).resizable()
                } else {
                    ProgressView().tint(Palette.appAccent).scaleEffect(1.4)
                }
                ZStack {
                    Circle().fill(.white)
                    if let logo = UIImage(named: "coura_logo.webp") {
                        Image(uiImage: logo).resizable().scaledToFill().scaleEffect(1.3)
                    }
                }
                .frame(width: 38, height: 38).clipShape(Circle())
            }
            .frame(width: 200, height: 200)
            .contentShape(Rectangle())
            .onTapGesture { onScan?() }
            HStack(spacing: 6) {
                Image(systemName: "qrcode.viewfinder").font(.system(size: 16))
                Text("Scan").font(roboto(13, .medium))
            }
            .foregroundStyle(Color(hex: 0x6B7280))
            .padding(.top, 10)
        }
        .padding(.top, 14).padding(.horizontal, 14).padding(.bottom, 4)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 16).fill(.white))
        .padding(20)
        .frame(width: 260)
        .background(RoundedRectangle(cornerRadius: 24).fill(Palette.appAccent))
    }

    // High error correction, no margin: the logo covers a few percent of the code (as Android).
    static func qrImage(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "H"
        guard let output = filter.outputImage,
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

private struct PrimaryShareButton: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image("ic_share").renderingMode(.template).resizable().frame(width: 15, height: 15)
                Text(LocalizedStringKey(title)).font(roboto(14, .semibold))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity).frame(height: 44)
            .background(RoundedRectangle(cornerRadius: 12).fill(Palette.appAccent))
        }
    }
}

private struct OutlinedShareButton: View {
    let title: String
    let shareText: String?
    var body: some View {
        let label = HStack(spacing: 6) {
            Image("ic_share").renderingMode(.template).resizable().frame(width: 15, height: 15)
            Text(LocalizedStringKey(title)).font(roboto(14, .semibold))
        }
        .foregroundStyle(Palette.accentBlue)
        .frame(maxWidth: .infinity).frame(height: 44)
        .background(RoundedRectangle(cornerRadius: 12).fill(Palette.accentBlue.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Palette.accentBlue, lineWidth: 1))
        // The bare link, nothing around it: it pastes straight into "New conversation".
        if let shareText { ShareLink(item: shareText) { label } } else { label }
    }
}

// The QR code shared as an image, drawn like Android's drawQrShareCard (1080 px wide, its pixel
// sizes halved at scale 2): COURA's blue deepening downwards with a soft light at the top, "COURA",
// a white card with the photo (or initial, or a silhouette) astride its top edge, the title, the ID
// in plain gray text or the one-time link note, a large crisp QR code with the logo badge, the
// caption, and the website under the card.
@MainActor func renderQrCard(_ link: String, name: String, couraId: String?) -> UIImage? {
    let n = name.trimmingCharacters(in: .whitespaces)
    let title: String, pill: String?, note: String?
    if let couraId {
        title = n.isEmpty ? couraId : n; pill = n.isEmpty ? nil : couraId; note = nil
    } else {
        title = n.isEmpty ? String(localized: "COURA invitation", bundle: AppLanguage.bundle) : n
        pill = nil; note = String(localized: "Single-use link · valid 24 h", bundle: AppLanguage.bundle)
    }
    let titleIsId = couraId != nil && n.isEmpty
    let caption = String(localized: "Scan to join me on COURA", bundle: AppLanguage.bundle)
    guard let qr = crispQr(link, targetPx: 700) else { return nil }
    let photo = ProfilePhotos.shared.image(ProfilePhotos.myKey)

    let w: CGFloat = 540
    let avatarR: CGFloat = 50
    let cardPadTop = avatarR + 22
    let titleBlock: CGFloat = 44
    let pillBlock: CGFloat = pill != nil ? 35 : 0
    let noteBlock: CGFloat = note != nil ? 32 : 0
    let gapToQr: CGFloat = 18
    let qrSize = qr.size
    let captionBlock: CGFloat = 46
    let cardPadBottom: CGFloat = 30
    let cardH = cardPadTop + titleBlock + pillBlock + noteBlock + gapToQr + qrSize + captionBlock + cardPadBottom
    let margin: CGFloat = 45, headerH: CGFloat = 55, gapHeaderCard = avatarR + 35, footerH: CGFloat = 65
    let h = (margin + headerH + gapHeaderCard + cardH + footerH).rounded()

    let format = UIGraphicsImageRendererFormat()
    format.scale = 2
    format.opaque = true
    return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: format).image { ctx in
        let cg = ctx.cgContext
        let space = CGColorSpaceCreateDeviceRGB()
        // Background gradient, then the soft light at the top left.
        if let g = CGGradient(colorsSpace: space, colors: [UIColor(hex: 0x1a73c8).cgColor, UIColor(hex: 0x0b3f7a).cgColor] as CFArray, locations: [0, 1]) {
            cg.drawLinearGradient(g, start: .zero, end: CGPoint(x: 0, y: h), options: [])
        }
        if let g = CGGradient(colorsSpace: space, colors: [UIColor(white: 1, alpha: 46.0 / 255).cgColor, UIColor(white: 1, alpha: 0).cgColor] as CFArray, locations: [0, 1]) {
            let c = CGPoint(x: w * 0.2, y: 0)
            cg.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: w * 0.75, options: [])
        }

        // Text drawn on its baseline, centered, as Android's Canvas.drawText.
        func draw(_ s: String, font: UIFont, color: UIColor, kern: CGFloat = 0, baseline: CGFloat, maxWidth: CGFloat = .greatestFiniteMagnitude, vCenter: Bool = false) {
            var text = s
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .kern: kern]
            var size = (text as NSString).size(withAttributes: attrs)
            if size.width > maxWidth {
                while text.count > 1 && size.width > maxWidth {
                    text.removeLast()
                    size = ((text + "…") as NSString).size(withAttributes: attrs)
                }
                text += "…"
            }
            attrs[.kern] = kern
            // vCenter: [baseline] is the text's middle (Android: y - (descent + ascent) / 2).
            let base = vCenter ? baseline + (font.ascender + font.descender) / 2 : baseline
            (text as NSString).draw(at: CGPoint(x: (w - size.width) / 2, y: base - font.ascender), withAttributes: attrs)
        }

        draw("COURA", font: .systemFont(ofSize: 38, weight: .bold), color: .white, kern: 38 * 0.18, baseline: margin + headerH / 2, vCenter: true)

        // White card with a soft shadow.
        let cardLeft: CGFloat = 40, cardRight = w - 40
        let cardTop = margin + headerH + gapHeaderCard
        let cardRect = CGRect(x: cardLeft, y: cardTop, width: cardRight - cardLeft, height: cardH)
        cg.saveGState()
        cg.setShadow(offset: CGSize(width: 0, height: 7), blur: 20, color: UIColor(white: 0, alpha: 70.0 / 255).cgColor)
        UIColor.white.setFill()
        UIBezierPath(roundedRect: cardRect, cornerRadius: 28).fill()
        cg.restoreGState()

        // Avatar astride the card's top edge.
        let cx = w / 2, cy = cardTop
        UIColor.white.setFill()
        UIBezierPath(ovalIn: CGRect(x: cx - avatarR - 5, y: cy - avatarR - 5, width: (avatarR + 5) * 2, height: (avatarR + 5) * 2)).fill()
        let avatarRect = CGRect(x: cx - avatarR, y: cy - avatarR, width: avatarR * 2, height: avatarR * 2)
        cg.saveGState()
        UIBezierPath(ovalIn: avatarRect).addClip()
        if let photo {
            let side = min(photo.size.width, photo.size.height)
            let scale = avatarR * 2 / side
            let dw = photo.size.width * scale, dh = photo.size.height * scale
            photo.draw(in: CGRect(x: cx - dw / 2, y: cy - dh / 2, width: dw, height: dh))
        } else {
            UIColor(hex: 0x1a73c8).setFill()
            UIBezierPath(rect: avatarRect).fill()
            if let first = n.first {
                draw(String(first).uppercased(), font: .systemFont(ofSize: 48, weight: .bold), color: .white, baseline: cy, vCenter: true)
            } else {
                // Neutral silhouette: head and shoulders, clipped to the circle.
                UIColor(white: 1, alpha: 235.0 / 255).setFill()
                let hr = avatarR * 0.36
                UIBezierPath(ovalIn: CGRect(x: cx - hr, y: cy - avatarR * 0.18 - hr, width: hr * 2, height: hr * 2)).fill()
                UIBezierPath(ovalIn: CGRect(x: cx - avatarR * 0.72, y: cy + avatarR * 0.30, width: avatarR * 1.44, height: avatarR * 1.15)).fill()
            }
        }
        cg.restoreGState()

        // Title, then the ID or the link note.
        let textMaxW = (cardRight - cardLeft) - 45
        var y = cardTop + cardPadTop
        let titleFont: UIFont = titleIsId ? .monospacedSystemFont(ofSize: 31, weight: .bold) : .systemFont(ofSize: 31, weight: .bold)
        draw(title, font: titleFont, color: UIColor(hex: 0x111B21), kern: titleIsId ? 31 * 0.06 : 0, baseline: y + 30, maxWidth: textMaxW)
        y += titleBlock
        if let pill {
            draw(pill, font: .monospacedSystemFont(ofSize: 20, weight: .bold), color: UIColor(hex: 0x4b5563), kern: 20 * 0.12, baseline: y + 13, vCenter: true)
            y += pillBlock
        }
        if let note {
            draw(note, font: .systemFont(ofSize: 17), color: UIColor(hex: 0x6b7280), baseline: y + 18)
            y += noteBlock
        }
        y += gapToQr
        qr.image.draw(in: CGRect(x: (w - qrSize) / 2, y: y, width: qrSize, height: qrSize))
        y += qrSize + 20
        draw(caption, font: .systemFont(ofSize: 20), color: UIColor(hex: 0x374151), baseline: y + 20)

        // Footer: the website, light on the blue.
        draw("courachat.org", font: .systemFont(ofSize: 17), color: UIColor(white: 1, alpha: 200.0 / 255), kern: 17 * 0.04, baseline: cardRect.maxY + 41)
    }
}

// QR code drawn module by module at an exact pixel size (Android crispQrBitmap): white quiet zone of
// 2 modules, close to [targetPx] pixels wide, then the logo badge (radius 11 % of the side). Returns
// the image and its side in points (scale 2).
@MainActor private func crispQr(_ text: String, targetPx: Int) -> (image: UIImage, size: CGFloat)? {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(text.utf8)
    filter.correctionLevel = "H"
    guard let output = filter.outputImage,
          let cgQr = CIContext().createCGImage(output, from: output.extent) else { return nil }
    // Core Image adds a quiet zone of 1 module on each side.
    let n = Int(output.extent.width) - 2
    let module = max(1, targetPx / (n + 4))
    let px = module * (n + 4)
    let side = CGFloat(px) / 2
    let format = UIGraphicsImageRendererFormat()
    format.scale = 2
    format.opaque = true
    let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { ctx in
        let cg = ctx.cgContext
        UIColor.white.setFill()
        cg.fill(CGRect(x: 0, y: 0, width: side, height: side))
        cg.interpolationQuality = .none
        let m = CGFloat(module) / 2
        // The Core Image code with its 1-module margin, placed so the matrix sits 2 modules in.
        let inner = CGFloat(n + 2) * m
        cg.saveGState()
        cg.translateBy(x: 0, y: side)
        cg.scaleBy(x: 1, y: -1)
        cg.draw(cgQr, in: CGRect(x: m, y: m, width: inner, height: inner))
        cg.restoreGState()
        // Logo badge: white circle, the logo cropped past its safe-zone padding (x1.3).
        let r = side * 0.11
        let c = CGPoint(x: side / 2, y: side / 2)
        let badge = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
        UIColor.white.setFill()
        UIBezierPath(ovalIn: badge).fill()
        if let logo = UIImage(named: "coura_logo.webp") {
            cg.saveGState()
            UIBezierPath(ovalIn: badge).addClip()
            let d = r * 2 * 1.3
            logo.draw(in: CGRect(x: c.x - d / 2, y: c.y - d / 2, width: d, height: d))
            cg.restoreGState()
        }
    }
    return (image, side)
}
