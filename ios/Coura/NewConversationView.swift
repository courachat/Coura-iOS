import SwiftUI

// "New conversation", as Android's NewConversationScreen: "To" and the ID field with its LINK button
// (the ID is checked on the relays before the conversation opens), then scan a QR code, new group,
// new channel, new ephemeral room, and the saved contacts.
struct NewConversationView: View {
    let onOpen: (String) -> Void
    var onNewGroup: () -> Void = {}
    var onNewChannel: () -> Void = {}
    var onNewRoom: () -> Void = {}
    @EnvironmentObject var chats: ChatStore
    @EnvironmentObject var account: Account
    @State private var scanning = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var input = ""
    @State private var linking = false
    @State private var linked = false
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        let isDark = scheme == .dark
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                Text("To").font(roboto(18)).foregroundStyle(isDark ? .white : .black).padding(.trailing, 6)
                HStack(spacing: 0) {
                    ZStack(alignment: .leading) {
                        if input.isEmpty {
                            Text("ID, NAME OR LINK").font(roboto(13)).kerning(0.5)
                                .foregroundStyle(Palette.textMuted.opacity(0.5)).padding(.horizontal, 16)
                        }
                        TextField("", text: $input)
                            .font(mono(15, .medium)).kerning(1)
                            .textInputAutocapitalization(.characters).autocorrectionDisabled()
                            .foregroundStyle(Palette.textWhite)
                            .padding(.horizontal, 16)
                            .focused($focused)
                            .onSubmit(link)
                            // As typed: upper case, in XXX-XXX-XXX groups (Android formatCouraId); a pasted link stays.
                            .onChange(of: input) { _, v in
                                guard !v.contains("://") else { return }
                                let f = Self.formatId(v)
                                if f != v { input = f }
                            }
                            .accessibilityIdentifier("newConvId")
                    }
                    .frame(minHeight: 56)
                    Button(action: link) {
                        Group {
                            if linking { ProgressView().tint(Palette.textWhite).scaleEffect(0.7) }
                            else {
                                (linked ? Text("✓") : Text("LINK")).font(roboto(14, .semibold)).kerning(0.5)
                                    .foregroundStyle(linked ? Palette.teal : Palette.textWhite)
                            }
                        }
                        .padding(.horizontal, 22).frame(height: 40)
                        .background(RoundedRectangle(cornerRadius: 10).fill(
                            linked ? Color(hex: 0x06d6a0, alpha: 0.10) : isDark ? Color.white.opacity(0.10) : Palette.bgDark))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(
                            linked ? Palette.teal : isDark ? Color.white.opacity(0.25) : Color(hex: 0x9AA3AD),
                            lineWidth: isDark ? 1 : 1.5))
                    }
                    .disabled(input.count < 5 || linking)
                    .padding(.trailing, 8)
                    .accessibilityIdentifier("newConvOpen")
                }
                .background(RoundedRectangle(cornerRadius: 10).fill(Palette.surfaceBg))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Palette.border, lineWidth: 1))
            }
            .padding(.horizontal, 4).padding(.vertical, 8)
            if linked && error == nil {
                Text("✓ Linked · ready to talk").font(roboto(11)).foregroundStyle(Palette.teal)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18).padding(.vertical, 4).background(Palette.bgDark2)
            }
            if let error {
                Text(error).font(roboto(11)).foregroundStyle(Palette.danger)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18).padding(.vertical, 4).background(Palette.bgDark2)
            }
            ScrollView {
                VStack(spacing: 0) {
                    FeedRow(asset: "ic_scan_qr", iconSize: 18, label: "Scan a contact's QR code").contentShape(Rectangle())
                        .onTapGesture { scanning = true }.accessibilityIdentifier("feed-scan")
                    FeedRow(asset: "ic_group", iconSize: 20, label: "New group").contentShape(Rectangle())
                        .onTapGesture(perform: onNewGroup).accessibilityIdentifier("feed-newgroup")
                    FeedRow(asset: "ic_channel_megaphone", iconSize: 20, label: "New channel").contentShape(Rectangle())
                        .onTapGesture(perform: onNewChannel).accessibilityIdentifier("feed-newchannel")
                    FeedRow(systemName: "timer", iconSize: 20, label: "New ephemeral room").contentShape(Rectangle())
                        .onTapGesture(perform: onNewRoom).accessibilityIdentifier("feed-newroom")
                    // Saved contacts and link contacts, by name (Android allRows); the search ignores the dashes.
                    let all = chats.conversations.filter { (LinkEngine.isLink($0.id) ? LinkEngine.shared.isConfirmedContact($0.id) : $0.name != $0.id) && !ChatLock.shared.isLocked($0.id) }
                        .sorted { let a = $0.name.lowercased(), b = $1.name.lowercased(); return a != b ? a < b : $0.id < $1.id }
                    let q = input.replacingOccurrences(of: "-", with: "").lowercased()
                    let contacts = q.isEmpty ? all : all.filter { $0.name.lowercased().contains(q) || $0.id.lowercased().replacingOccurrences(of: "-", with: "").contains(q) }
                    if contacts.isEmpty {
                        (all.isEmpty ? Text("No saved contacts") : Text("No contact found"))
                            .font(roboto(13)).foregroundStyle(Palette.textMuted).padding(.top, 24)
                    } else {
                        ForEach(contacts) { c in
                            Button { onOpen(c.id) } label: {
                                HStack(spacing: 12) {
                                    // Initials on the contact's colour, never a photo here (Android FeedRow).
                                    Text(String(c.shownName.prefix(2)).uppercased()).font(roboto(13, .bold))
                                        .foregroundStyle(AvatarColors.text(c.id, dark: scheme == .dark))
                                        .frame(width: 36, height: 36).background(Circle().fill(AvatarColors.background(c.id, dark: scheme == .dark)))
                                    Text(c.shownName).font(roboto(14, .medium)).foregroundStyle(Palette.textWhite)
                                    Spacer()
                                }
                                .padding(.horizontal, 16).padding(.vertical, 10).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.vertical, 8)
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { focused = true }
        .fullScreenCover(isPresented: $scanning) {
            QrScannerView(onResult: handleScan, onDismiss: { scanning = false })
        }
    }

    // A scanned code (Android ScannedCode): a contact's ID, optionally with its key, from a QR code
    // or an "add" link; anything else is refused.
    private func handleScan(_ raw: String) {
        scanning = false
        // A one-time QR or link: the link handshake, as Android's ScannedCode.Invite.
        if CouraLink.isType(raw, "invite") { CallLinkSignals.shared.connect(raw); dismiss(); return }
        // Any other COURA link (channel, room, group, call): the same path as a link opened from
        // another app, with the same confirmation (Android CouraLinkRouter).
        if Self.isOtherCouraLink(raw) { dismiss(); CallLinkSignals.shared.open(raw); return }
        var text = raw.trimmingCharacters(in: .whitespaces)
        for prefix in ["https://link.courachat.org/add/", "https://link.coura-app.org/add/", "coura://add/"] where text.lowercased().hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
        }
        // The exact key next to the ID, checked and kept before anything is looked up.
        if Messenger.pinFromCode(text) == false { Toast.shared.show("⚠ Invalid QR code"); return }
        let id = (text.split(separator: "/").first.map(String.init) ?? "").trimmingCharacters(in: .whitespaces).uppercased()
        guard !id.isEmpty, id.count <= 64, id.allSatisfy({ ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }) else {
            Toast.shared.show("⚠ Invalid QR code"); return
        }
        if id == account.couraId { Toast.shared.show("⚠ This is your own QR code, not a contact's"); return }
        input = id
        link()
    }

    // As triggerLink on Android: the ID must resolve and have keys before the conversation opens.
    static func formatId(_ raw: String) -> String {
        let clean = String(raw.uppercased().filter { $0.isLetter || $0.isNumber })
        // A dash typed right after a group of three stays: removing it rewrote the field while the
        // person was typing, which could swallow the next key.
        if raw.hasSuffix("-"), clean.count == 3 || clean.count == 6 {
            return formatId(clean) + "-"
        }
        if clean.count <= 3 { return clean }
        let c = Array(clean)
        if c.count <= 6 { return String(c[0..<3]) + "-" + String(c[3...]) }
        return String(c[0..<3]) + "-" + String(c[3..<6]) + "-" + String(c[6..<min(9, c.count)])
    }

    static func isOtherCouraLink(_ raw: String) -> Bool {
        let l = raw.trimmingCharacters(in: .whitespaces).lowercased()
        return CouraLink.isType(l, "call") || CouraLink.isType(l, "join")
            || ["https://link.courachat.org/channel#", "https://link.courachat.org/room#", "coura://channel", "coura://room"].contains { l.hasPrefix($0) }
    }

    private func link() {
        // A COURA link pasted in the field: opened like a scanned one.
        let pasted = input.trimmingCharacters(in: .whitespaces)
        if CouraLink.isType(pasted, "invite") || CouraLink.isType(pasted, "add") || Self.isOtherCouraLink(pasted) { handleScan(pasted); return }
        // An invitation or an ID copied from a mirror of our domain (Android PastedLink): read from
        // its path alone, the host never contacted nor checked.
        if let mirrored = CouraLink.fromMirror(pasted) { handleScan(mirrored); return }
        // Any other link: refused as a link, not as a malformed ID (Android profile_paste_link_invalid).
        if pasted.contains("://") { Toast.shared.show("⚠ Invalid link"); return }
        let id = input.trimmingCharacters(in: .whitespaces).uppercased()
        guard id.count >= 5, !linking else { return }
        if id == account.couraId { error = String(localized: "⚠ This is your own ID", bundle: AppLanguage.bundle); return }
        guard id.range(of: "^[A-Z0-9]{3}-[A-Z0-9]{3}(-[A-Z0-9]{3})?$", options: .regularExpression) != nil else {
            error = String(localized: "✗ Invalid format (e.g. KP9-RUJ-RWW)", bundle: AppLanguage.bundle); return
        }
        linking = true
        error = nil
        Task {
            do {
                _ = try await Messenger.fetchPeer(id, relays: RelayPool(), strict: true)
                chats.openNew(id)
                linked = true
                linking = false
                try? await Task.sleep(nanoseconds: 400_000_000)
                onOpen(id)
            } catch let e {
                linking = false
                clog("LOOKUP", "ID check failed: \(e)")
                // Not found on the relays, or no relay answered (not "not found", which would be false).
                if let f = e as? Messenger.Failure, f == .ambiguous {
                    error = String(localized: "⚠ Several accounts match this ID — check the security fingerprint or the QR code before going on", bundle: AppLanguage.bundle)
                } else if let f = e as? Messenger.Failure, f == .idNotFound || f == .keysNotFound {
                    error = String(localized: "✗ ID not found", bundle: AppLanguage.bundle)
                } else {
                    error = String(localized: "⚠ Unstable connection — try again", bundle: AppLanguage.bundle)
                }
            }
        }
    }
}

private struct FeedRow: View {
    var asset: String? = nil
    var systemName: String? = nil
    let iconSize: CGFloat
    let label: String
    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(Palette.surfaceBg2)
                if let asset {
                    Image(asset).renderingMode(.template).resizable().frame(width: iconSize, height: iconSize)
                } else if let systemName {
                    Image(systemName: systemName).font(.system(size: iconSize - 2))
                }
            }
            .foregroundStyle(Palette.textWhite)
            .frame(width: 40, height: 40)
            Text(LocalizedStringKey(label)).font(roboto(14, .medium)).foregroundStyle(Palette.textWhite)
            Spacer()
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }
}
