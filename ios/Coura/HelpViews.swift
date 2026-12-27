import SwiftUI

// Help, as Android's HelpScreen: the user guide (searchable topics, each a timeline of steps with
// highlighted words and a tip), About COURA, Source code and the legal texts.
struct HelpStep { let text: String; let highlights: [String] }
struct HelpTopic {
    let icon: String
    let color: UInt32
    let title: String
    let intro: String
    let steps: [HelpStep]
    let tip: String
    let tipIcon: String
    let tipColor: UInt32
    let tipLinked: Bool
}

// A text in the chosen language (the English key otherwise).
func tr(_ english: String) -> String { String(localized: String.LocalizationValue(english), bundle: AppLanguage.bundle) }

// Emoji at the start of a highlight drawn as the matching icon (Android EMOJI_TO_ICON).
private let emojiIcons: [(String, String, UInt32)] = [
    ("🚀", "mi_rocket_launch", 0xff6b35), ("🔗", "mi_link", 0x3b82f6), ("🔑", "mi_published_with_changes", 0xf59e0b),
    ("💬", "mi_chat", 0x0ea5e9), ("⏱", "mi_timer", 0xf97316), ("📞", "mi_call", 0x22c55e), ("🗝", "mi_key", 0xeab308),
    ("📁", "mi_folder", 0xfbbf24), ("✈️", "mi_airplanemode_active", 0x38bdf8), ("✈", "mi_airplanemode_active", 0x38bdf8),
    ("🛡", "mi_shield", 0x14b8a6), ("✅", "mi_check_circle", 0x22c55e), ("🎭", "mi_theater_comedy", 0xd946ef),
    ("🔒", "coura_lock", 0xfacc15), ("🧹", "mi_cleaning_services", 0x2dd4bf), ("💣", "mi_warning", 0xef4444),
    ("ℹ️", "mi_info", 0x60a5fa), ("ℹ", "mi_info", 0x60a5fa), ("💡", "mi_lightbulb", 0xfacc15), ("⚠️", "mi_warning", 0xef4444),
    ("⚠", "mi_warning", 0xef4444), ("👥", "mi_group", 0x818cf8), ("📋", "mi_content_paste", 0x94a3b8), ("➕", "mi_add", 0x94a3b8),
    ("🎤", "mi_mic", 0xf43f5e),
]

// A step: the highlighted excerpts in bold color, an emoji leading one shown as its icon.
struct StepText: View {
    let step: HelpStep
    var highlight: Color = Palette.teal
    var body: some View {
        let text = tr(step.text)
        let hls = step.highlights.map(tr)
        var out = Text("")
        var rest = Substring(text)
        while !rest.isEmpty {
            let match = hls.compactMap { h -> (Range<Substring.Index>, String)? in rest.range(of: h).map { ($0, h) } }
                .min { $0.0.lowerBound < $1.0.lowerBound }
            guard let (range, h) = match else { out = out + Text(rest).foregroundColor(Palette.textWhite); break }
            out = out + Text(rest[rest.startIndex..<range.lowerBound]).foregroundColor(Palette.textWhite)
            if let (emoji, icon, color) = emojiIcons.first(where: { h.hasPrefix($0.0) }) {
                out = out + Text(Image(icon).renderingMode(.template)).foregroundColor(Color(hex: color))
                    + Text(String(h.dropFirst(emoji.count))).foregroundColor(highlight).bold()
            } else {
                out = out + Text(h).foregroundColor(highlight).bold()
            }
            rest = rest[range.upperBound...]
        }
        return out.font(roboto(15)).lineSpacing(8)
    }
}

private struct IconBadge: View {
    let icon: String
    let color: UInt32
    var size: CGFloat = 36
    var body: some View {
        Image(icon).renderingMode(.template).resizable().frame(width: size * 0.55, height: size * 0.55)
            .foregroundStyle(Color(hex: color))
            .frame(width: size, height: size).background(Circle().fill(Color(hex: color).opacity(0.14)))
    }
}

private struct HelpRow: View {
    let icon: String
    let color: UInt32
    let title: String
    let desc: String
    var body: some View {
        HStack(spacing: 14) {
            IconBadge(icon: icon, color: color)
            VStack(alignment: .leading, spacing: 2) {
                Text(LocalizedStringKey(title)).font(roboto(17)).foregroundStyle(Palette.textWhite)
                Text(LocalizedStringKey(desc)).font(roboto(15)).foregroundStyle(Palette.settingsSubText).lineSpacing(3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.textMuted)
        }
        .padding(.horizontal, 16).padding(.vertical, 12).contentShape(Rectangle())
    }
}

private struct HelpDivider: View {
    var body: some View { Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 66) }
}

private struct Hero: View {
    let icon: String
    let color: UInt32
    let intro: String
    var sub: String? = nil
    var body: some View {
        VStack(spacing: 0) {
            IconBadge(icon: icon, color: color, size: 64)
            if let sub { Text(sub).font(roboto(14)).foregroundStyle(Palette.textMuted).padding(.top, 8) }
            Text(LocalizedStringKey(intro)).font(roboto(17)).foregroundStyle(Palette.textWhite).multilineTextAlignment(.center)
                .lineSpacing(8).padding(.top, 14)
        }
        .padding(.horizontal, 32).padding(.top, 26).padding(.bottom, 4)
    }
}

private struct TipCard: View {
    let icon: String
    let color: UInt32
    let text: String
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(icon).renderingMode(.template).resizable().frame(width: 20, height: 20).foregroundStyle(Color(hex: color))
            Text(LocalizedStringKey(text)).font(roboto(13)).foregroundStyle(Palette.textWhite.opacity(0.8)).lineSpacing(6)
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 16).fill(Palette.appAccent.opacity(0.08)))
        .padding(.horizontal, 16)
    }
}

struct UserGuideView: View {
    @State private var query = ""
    private let sections: [(String, [String])] = [
        ("GETTING STARTED", ["first-steps", "add-contact", "save-contact", "recovery", "backup", "multi-account", "appearance"]),
        ("MESSAGING", ["send-message", "ttl", "calls", "groups", "channels", "rooms", "certified", "media", "shared-key", "coura-files", "airplane-mode"]),
        ("SECURITY & PRIVACY", ["encryption", "verify", "network", "camouflage", "voice-disguise", "lock", "chat_lock", "clear-conversation", "destroy-data"]),
    ]
    // The guide's list shows each topic's short description (Android help_*_desc).
    private static let descs: [String: String] = HelpDescs.all

    private func fold(_ s: String) -> String { s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil) }

    var body: some View {
        let q = fold(query.trimmingCharacters(in: .whitespaces))
        let all = sections.flatMap(\.1)
        let results = q.isEmpty ? [] : all.filter { k in
            guard let t = HelpData.topics[k] else { return false }
            return fold(tr(t.title)).contains(q) || fold(tr(Self.descs[k] ?? "")).contains(q)
        }
        VStack(spacing: 0) {
            PageHeader(title: "User guide")
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").font(.system(size: 17)).foregroundStyle(Palette.textMuted)
                TextField("", text: $query, prompt: Text("Search the guide").foregroundColor(Palette.textMuted))
                    .font(roboto(15)).foregroundStyle(Palette.textWhite).tint(Palette.appAccent)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark").font(.system(size: 14)).foregroundStyle(Palette.textMuted) }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 14).fill(Palette.infoCard))
            .padding(.horizontal, 16).padding(.top, 16)
            ScrollView {
                VStack(spacing: 0) {
                    if !q.isEmpty {
                        if results.isEmpty {
                            Text("No topic matches your search.").font(roboto(14)).foregroundStyle(Palette.textMuted)
                                .multilineTextAlignment(.center).padding(32)
                        } else {
                            InfoCard { list(results) }.padding(.top, 14)
                        }
                    } else {
                        ForEach(sections, id: \.0) { title, keys in
                            InfoSectionTitle(text: title)
                            InfoCard { list(keys) }
                        }
                    }
                }
                .padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }

    @ViewBuilder private func list(_ keys: [String]) -> some View {
        ForEach(Array(keys.enumerated()), id: \.element) { i, k in
            if let t = HelpData.topics[k] {
                NavigationLink { HelpTopicView(topic: t) } label: {
                    HelpRow(icon: t.icon, color: t.color, title: t.title, desc: Self.descs[k] ?? "")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("help-" + k)
                if i < keys.count - 1 { HelpDivider() }
            }
        }
    }
}

// A topic: badge and intro, the steps as a numbered timeline, then the tip.
struct HelpTopicView: View {
    let topic: HelpTopic
    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: topic.title)
            ScrollView {
                VStack(spacing: 0) {
                    Hero(icon: topic.icon, color: topic.color, intro: topic.intro)
                    InfoCard {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(topic.steps.enumerated()), id: \.offset) { i, step in
                                HStack(alignment: .top, spacing: 14) {
                                    VStack(spacing: 0) {
                                        Text("\(i + 1)").font(roboto(13, .bold)).foregroundStyle(.white)
                                            .frame(width: 28, height: 28).background(Circle().fill(Palette.appAccent))
                                        if i < topic.steps.count - 1 {
                                            RoundedRectangle(cornerRadius: 1).fill(Palette.appAccent.opacity(0.25)).frame(width: 2)
                                                .padding(.vertical, 4)
                                        }
                                    }
                                    .frame(width: 28)
                                    StepText(step: step).frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.top, 4).padding(.bottom, 18)
                                }
                                .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.horizontal, 16).padding(.top, 18).padding(.bottom, 4)
                    }
                    .padding(.top, 18)
                    TipCard(icon: topic.tipIcon, color: topic.tipColor, text: topic.tip).padding(.top, 16)
                }
                .padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }
}

struct AboutCouraView: View {
    var body: some View {
        let t = HelpData.topics["about"]!
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        VStack(spacing: 0) {
            PageHeader(title: t.title)
            ScrollView {
                VStack(spacing: 0) {
                    Hero(icon: t.icon, color: t.color, intro: t.intro, sub: version.isEmpty ? nil : String(localized: "Version \(version)", bundle: AppLanguage.bundle))
                    InfoCard {
                        ForEach(Array(t.steps.enumerated()), id: \.offset) { i, step in
                            StepText(step: step, highlight: Palette.textWhite).frame(maxWidth: .infinity, alignment: .leading).padding(16)
                            if i < t.steps.count - 1 { Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.horizontal, 16) }
                        }
                    }
                    .padding(.top, 18)
                    TipCard(icon: t.tipIcon, color: t.tipColor, text: t.tip).padding(.top, 16)
                }
                .padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }
}

struct SourceCodeView: View {
    // The iOS app's own repository (built in two parts so no tool rewrites the host).
    private let repo = URL(string: "https://git" + "hub.com/courachat/Coura-iOS")!
    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Source code")
            ScrollView {
                VStack(spacing: 0) {
                    Hero(icon: "mi_code", color: 0x818cf8, intro: "License")
                    InfoCard {
                        Text(LocalizedStringKey(HelpDescs.sourceLicenseBody)).font(roboto(14)).foregroundStyle(Palette.textWhite).lineSpacing(8)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                    }
                    .padding(.top, 18)
                    Link(destination: repo) {
                        HStack(spacing: 8) {
                            Image("mi_code").renderingMode(.template).resizable().frame(width: 18, height: 18)
                            Text("View on GitHub").font(roboto(15, .semibold))
                        }
                        .foregroundStyle(.white).frame(maxWidth: .infinity).padding(.vertical, 14)
                        .background(RoundedRectangle(cornerRadius: 14).fill(Palette.appAccent))
                    }
                    .padding(.horizontal, 16).padding(.top, 16)
                }
                .padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }
}

// Terms of use and privacy policy: each article's title as a row, its text unfolding on tap.
struct LegalView: View {
    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Terms & privacy policy")
            ScrollView {
                VStack(spacing: 0) {
                    InfoSectionTitle(text: "Terms of use")
                    InfoCard { articles(HelpDescs.terms) }
                    InfoSectionTitle(text: "Privacy policy")
                    InfoCard { articles(HelpDescs.privacy) }
                }
                .padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }

    @ViewBuilder private func articles(_ list: [(String, String)]) -> some View {
        ForEach(Array(list.enumerated()), id: \.offset) { i, a in
            LegalArticle(title: a.0, text: a.1)
            if i < list.count - 1 { Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.horizontal, 16) }
        }
    }
}

private struct LegalArticle: View {
    let title: String
    let text: String
    @State private var open = false
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(LocalizedStringKey(title)).font(roboto(15, open ? .semibold : .regular)).foregroundStyle(Palette.textWhite)
                Spacer(minLength: 8)
                Image(systemName: "chevron.down").font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.textMuted)
                    .rotationEffect(.degrees(open ? 180 : 0))
            }
            .padding(.horizontal, 16).padding(.vertical, 14).contentShape(Rectangle())
            .onTapGesture { withAnimation(.easeInOut(duration: 0.2)) { open.toggle() } }
            if open {
                Text(LocalizedStringKey(text)).font(roboto(14)).foregroundStyle(Palette.textWhite.opacity(0.8)).lineSpacing(7)
                    .padding(.horizontal, 16).padding(.bottom, 16)
            }
        }
    }
}
