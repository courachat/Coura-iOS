import SwiftUI

// "Invite a friend", as Android's InviteFriendScreen: the share badge and headline, the three ways
// to invite, and the download QR code to show in person.
struct InviteFriendView: View {
    @EnvironmentObject var account: Account
    @State private var showQr = false
    @State private var oneTimeShare: String?
    private let downloadLink = "https://courachat.org/install"

    var body: some View {
        SettingsPage(title: "Invite a friend") {
            VStack(spacing: 0) {
                ZStack {
                    Circle().fill(Palette.appAccent.opacity(0.14))
                    Image("ic_share_circles").renderingMode(.template).resizable().frame(width: 34, height: 34)
                        .foregroundStyle(Palette.appAccent)
                }
                .frame(width: 72, height: 72)
                Text("Invite your friends to COURA").font(roboto(19, .semibold)).foregroundStyle(Palette.textWhite)
                    .multilineTextAlignment(.center).padding(.top, 16)
                Text("A private messenger, no phone number, no ads.").font(roboto(14)).foregroundStyle(Palette.textMuted)
                    .multilineTextAlignment(.center).lineSpacing(3).padding(.top, 6)
            }
            .padding(.horizontal, 32).padding(.top, 28).padding(.bottom, 4)

            InfoSectionTitle(text: "How to invite")
            InfoCard {
                ShareLink(item: String(localized: "Hey! Join me on COURA, a secure and private messenger.\nGet the app: \(downloadLink)", bundle: AppLanguage.bundle)) {
                    InviteRow(icon: "coura_save", title: "Just the app", subtitle: "No ID or link.")
                }
                .buttonStyle(.plain)
                ShareLink(item: String(localized: "Hey! Join me on COURA, a secure and private messenger.\nGet the app: \(downloadLink)\nThen add me with my ID: \(account.couraId ?? "")", bundle: AppLanguage.bundle)) {
                    InviteRow(icon: "mi_badge", title: "With my ID", subtitle: "Anyone with your ID can message you.")
                }
                .buttonStyle(.plain)
                // A new one-time link each time, shared with the download link (Android createShared).
                Button {
                    guard let link = LinkEngine.shared.sharedInvite()?.link else {
                        Toast.shared.show("⚠ Couldn't create the invitation link"); return
                    }
                    oneTimeShare = String(localized: "Hey! Join me on COURA, a secure and private messenger.\nGet the app: \(downloadLink)\nThen open this link to add me (valid 24 h): \(link)", bundle: AppLanguage.bundle)
                } label: {
                    InviteRow(icon: "mi_link", title: "With a one-time link", subtitle: "Valid 24 h, for one person.")
                }
                .buttonStyle(.plain)
            }
            InfoSectionTitle(text: "In person")
            InfoCard {
                Button { showQr = true } label: {
                    InviteRow(icon: "mi_qr_code_2", title: "Show the download QR code", subtitle: "Your friend scans it to install COURA.")
                }
                .buttonStyle(.plain)
            }
        }
        .overlay {
            if showQr {
                ZStack {
                    Color.black.opacity(0.8).ignoresSafeArea().onTapGesture { showQr = false }
                    VStack(spacing: 0) {
                        VStack(spacing: 0) {
                            QrCodeImage(text: downloadLink).frame(width: 240, height: 240)
                            Text("Scan to install COURA").font(roboto(14)).foregroundStyle(Color(hex: 0x374151)).padding(.top, 12)
                        }
                        .padding(20)
                        .background(RoundedRectangle(cornerRadius: 20).fill(.white))
                        Button { showQr = false } label: {
                            Text("Close").font(roboto(15, .semibold)).foregroundStyle(.white).padding(16)
                        }
                    }
                }
            }
        }
        .sheet(isPresented: Binding(get: { oneTimeShare != nil }, set: { if !$0 { oneTimeShare = nil } })) {
            if let oneTimeShare { ActivityView(items: [oneTimeShare]).presentationDetents([.medium, .large]) }
        }
    }
}

private struct InviteRow: View {
    let icon: String
    let title: String
    let subtitle: String
    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle().fill(Palette.appAccent.opacity(0.14))
                Image(icon).renderingMode(.template).resizable().frame(width: 20, height: 20).foregroundStyle(Palette.appAccent)
            }
            .frame(width: 38, height: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text(LocalizedStringKey(title)).font(roboto(17)).foregroundStyle(Palette.textWhite).fixedSize(horizontal: false, vertical: true)
                Text(LocalizedStringKey(subtitle)).font(roboto(15)).foregroundStyle(Palette.settingsSubText).fixedSize(horizontal: false, vertical: true).lineSpacing(3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Palette.textMuted).frame(width: 22, height: 22)
        }
        .padding(.horizontal, 16).padding(.vertical, 13).contentShape(Rectangle())
    }
}

// A plain QR code (high error correction), drawn sharp.
struct QrCodeImage: View {
    let text: String
    var body: some View {
        if let image = makeQr(text) {
            Image(uiImage: image).interpolation(.none).resizable()
        }
    }
}

func makeQr(_ text: String) -> UIImage? {
    guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    filter.setValue(Data(text.utf8), forKey: "inputMessage")
    filter.setValue("H", forKey: "inputCorrectionLevel")
    guard let output = filter.outputImage, let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
    return UIImage(cgImage: cg)
}

// "Help", as Android's HelpScreen hub: learn, about COURA, get in touch, troubleshooting.
struct HelpView: View {
    private struct Item: Identifiable {
        let id = UUID()
        let icon: String
        let color: UInt32
        let title: String
        let desc: String
        var note: String? = nil
        var url: String? = nil
        var tappable = true
        var dest: String? = nil
    }

    private var sections: [(String, [Item])] {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        return [
            ("Learn", [Item(icon: "mi_menu_book", color: 0x3b82f6, title: "User guide", desc: "Getting started, messaging, security", dest: "guide")]),
            ("Coura", [
                Item(icon: "mi_info", color: 0x60a5fa, title: "About COURA", desc: "Philosophy, architecture and honest limits", dest: "about"),
                Item(icon: "mi_code", color: 0x818cf8, title: "Source code", desc: "License and GitHub repository", dest: "source"),
                Item(icon: "mi_public", color: 0x0ea5e9, title: "Website", desc: "www.courachat.org", url: "https://www.courachat.org"),
                Item(icon: "mi_gavel", color: 0x94a3b8, title: "Terms & privacy policy", desc: "Terms of use and privacy policy", dest: "legal"),
                Item(icon: "mi_lightbulb", color: 0xfacc15, title: "Version", desc: version, tappable: false),
            ]),
            ("Get in touch", [
                Item(icon: "mi_campaign", color: 0x6366f1, title: "Official COURA channel", desc: "News and announcements", url: OfficialChannel.link),
                Item(icon: "mi_forum", color: 0x0ea5e9, title: "Write to the team", desc: "Privately, without revealing your ID",
                     note: "This subscribes you to the official channel. You can leave it whenever you want.", dest: "team"),
                Item(icon: "mi_mail", color: 0x22c55e, title: "Email", desc: "contact@courachat.org", url: "mailto:contact@courachat.org?subject=" + (String(localized: "COURA – ", bundle: AppLanguage.bundle).addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")),
            ]),
            ("Troubleshooting", [Item(icon: "mi_warning", color: 0xef4444, title: "Debug log", desc: "To help us fix a bug", dest: "debug")]),
        ]
    }

    var body: some View {
        SettingsPage(title: "Help") {
            ForEach(sections, id: \.0) { title, items in
                InfoSectionTitle(text: title)
                InfoCard {
                    ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                        row(item)
                        if i < items.count - 1 {
                            Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 66)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func row(_ item: Item) -> some View {
        let content = HStack(spacing: 14) {
            ZStack {
                Circle().fill(Color(hex: item.color).opacity(0.14))
                Image(item.icon).renderingMode(.template).resizable().frame(width: 20, height: 20)
                    .foregroundStyle(Color(hex: item.color))
            }
            .frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(LocalizedStringKey(item.title)).font(roboto(17)).foregroundStyle(Palette.textWhite).fixedSize(horizontal: false, vertical: true)
                Text(LocalizedStringKey(item.desc)).font(roboto(15)).foregroundStyle(Palette.settingsSubText).fixedSize(horizontal: false, vertical: true).lineSpacing(3)
                if let note = item.note {
                    Text(LocalizedStringKey(note)).font(roboto(13)).foregroundStyle(Palette.textMuted.opacity(0.8)).fixedSize(horizontal: false, vertical: true).lineSpacing(3).padding(.top, 1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if item.tappable {
                Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Palette.textMuted).frame(width: 22, height: 22).padding(.leading, -6)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12).contentShape(Rectangle())
        if let dest = item.dest {
            NavigationLink {
                switch dest {
                case "guide": UserGuideView()
                case "about": AboutCouraView()
                case "source": SourceCodeView()
                case "team": TeamChatView()
                case "debug": DebugLogView()
                default: LegalView()
                }
            } label: { content }
            .buttonStyle(.plain)
            .accessibilityIdentifier("help-hub-" + dest)
        } else if let url = item.url, url.hasPrefix("https://link.courachat.org/") {
            // A COURA link opens in the app (the official channel's join screen).
            Button { CallLinkSignals.shared.open(url) } label: { content }.buttonStyle(.plain)
        } else if let url = item.url, url.hasPrefix("mailto:"), let link = URL(string: url) {
            // The mail app, already addressed (Android); a long press copies the address.
            Link(destination: link) { content }.buttonStyle(.plain)
                .simultaneousGesture(LongPressGesture(minimumDuration: 0.5).onEnded { _ in
                    UIPasteboard.general.string = "contact@courachat.org"
                    Toast.shared.show(String(localized: "✓ Email copied", bundle: AppLanguage.bundle))
                })
        } else if let url = item.url, let link = URL(string: url) {
            Link(destination: link) { content }.buttonStyle(.plain)
        } else {
            content
        }
    }
}
