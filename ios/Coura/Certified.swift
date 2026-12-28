import SwiftUI

// Channels COURA has checked belong to who they say (Android CertifiedChannels): their links are
// written into the app, the badge tied to each one's key, never to a name or picture. Certifying a
// channel = adding its link here (see courachat.org/certification).
enum CertifiedChannels {
    static let links = [OfficialChannel.link]
    static let ids: Set<String> = Set(links.compactMap { try? couraChannelLinkParse(linkOrToken: $0).channelPkHex })
    static let url = URL(string: "https://www.courachat.org/certification")!
}
func isCertifiedChannel(_ id: String) -> Bool { CertifiedChannels.ids.contains(id) }
func isOfficialChannel(_ id: String) -> Bool { id == OfficialChannel.channelId }

// What a channel is called under its name when no subscriber count shows (Android channelLabelOf).
func channelLabel(_ id: String) -> String {
    if isOfficialChannel(id) { return String(localized: "Official COURA channel", bundle: AppLanguage.bundle) }
    if isCertifiedChannel(id) { return String(localized: "Certified channel", bundle: AppLanguage.bundle) }
    return String(localized: "Channel", bundle: AppLanguage.bundle)
}

// "courachat.org" in a text becomes a blue link to the certification page.
func withCertificationLink(_ text: String) -> AttributedString {
    var out = AttributedString(text)
    if let r = out.range(of: "courachat.org") {
        out[r].link = CertifiedChannels.url
        out[r].foregroundColor = Color(hex: 0x1D9BF0)
    }
    return out
}

// Blue seal with a white check, after a certified channel's name (Android OfficialBadge).
struct OfficialBadge: View {
    var size: CGFloat = 17
    var body: some View {
        ZStack {
            Circle().fill(.white).frame(width: size * 0.5, height: size * 0.5)
            Image(systemName: "checkmark.seal.fill").resizable().scaledToFit().foregroundStyle(Color(hex: 0x1D9BF0)).frame(width: size, height: size)
        }
        .frame(width: size, height: size)
        .accessibilityLabel(Text("Certified channel"))
    }
}

// A channel's name on one line, with the badge when it is certified (Android ChannelTitle).
struct ChannelTitle: View {
    let id: String
    let name: String
    var size: CGFloat = 17
    var badgeSize: CGFloat = 17
    var body: some View {
        HStack(spacing: 5) {
            Text(name).font(roboto(size, .bold)).foregroundStyle(Palette.textWhite).lineLimit(1)
            if isCertifiedChannel(id) { OfficialBadge(size: badgeSize) }
        }
    }
}

// "Official COURA channel" / "Certified channel" in blue with ⓘ; a tap explains the badge in a
// small window rather than a paragraph under every certified name (Android CertifiedLabel).
struct CertifiedLabel: View {
    let id: String
    var size: CGFloat = 13
    @State private var open = false
    var body: some View {
        Button { open = true } label: {
            HStack(spacing: 4) {
                Text(channelLabel(id)).font(roboto(size, .medium))
                Image(systemName: "info.circle").font(.system(size: 13))
            }
            .foregroundStyle(Color(hex: 0x1D9BF0))
            .padding(.horizontal, 4).padding(.vertical, 2)
        }
        .buttonStyle(.plain)
        .alert(channelLabel(id), isPresented: $open) {
            Button(String(localized: "OK", bundle: AppLanguage.bundle)) {}
        } message: {
            Text(String(localized: "COURA has checked that this channel really belongs to its owner.", bundle: AppLanguage.bundle)
                 + "\n\n" + String(localized: "More details at courachat.org", bundle: AppLanguage.bundle))
        }
    }
}
