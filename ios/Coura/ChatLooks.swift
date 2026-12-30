import SwiftUI

// Bubble color and wallpaper (Android BubbleColorState / ChatWallpaperState): a preset palette and
// preset wallpapers, app-wide by default and overridable for one conversation.
enum ChatLooks {
    static let bubbleKey = "coura.pref.bubbleColor"
    static let wallpaperKey = "coura.pref.wallpaper"
    static let defaultBubble = "blue"
    static let coura = "coura"

    static let palette: [(String, UInt32)] = [
        ("blue", 0x1a73c8), ("sky", 0x0284c7), ("teal", 0x06a884), ("cyan", 0x0891b2),
        ("emerald", 0x059669), ("green", 0x2e8b3d), ("lime", 0x65a30d), ("amber", 0xd97706),
        ("orange", 0xe8650a), ("red", 0xe03131), ("rose", 0xe11d48), ("pink", 0xd6336c),
        ("fuchsia", 0xc026d3), ("purple", 0x7c5cff), ("violet", 0x6d28d9), ("indigo", 0x4338ca),
    ]
    static let wallpapers = ["coura", "default", "slate", "sand", "sage", "mint", "lavender", "peach", "rose",
                             "sky", "forest", "dusk", "midnight", "ocean", "aurora", "sunset", "blush"]
    // Ready-made sets: each wallpaper with a bubble color that reads well on it.
    static let sets: [(String, String)] = [("blue", "coura"), ("cyan", "ocean"), ("emerald", "forest"), ("violet", "midnight"),
                                           ("teal", "aurora"), ("amber", "sand"), ("purple", "lavender"), ("rose", "sunset")]

    // "Seen" ticks: mint, light blue on the bubbles mint barely stands out from (Android seenTickColorFor).
    static func seenTick(_ id: String) -> Color {
        ["teal", "emerald", "green", "lime", "cyan", "amber", "orange"].contains(id) ? Color(hex: 0x9BE7FF) : Color(hex: 0x06d6a0)
    }

    static func color(_ id: String) -> Color {
        Color(hex: palette.first { $0.0 == id }?.1 ?? 0x1a73c8)
    }

    static var globalBubble: String { AccountSpace.current.defaults.string(forKey: bubbleKey) ?? defaultBubble }
    static var globalWallpaper: String { AccountSpace.current.defaults.string(forKey: wallpaperKey) ?? coura }
    static func bubbleOverride(_ conv: String) -> String? { AccountSpace.current.defaults.string(forKey: bubbleKey + "." + conv) }
    static func wallpaperOverride(_ conv: String) -> String? { AccountSpace.current.defaults.string(forKey: wallpaperKey + "." + conv) }
    static func bubble(for conv: String?) -> String { conv.flatMap(bubbleOverride) ?? globalBubble }
    static func wallpaper(for conv: String?) -> String { conv.flatMap(wallpaperOverride) ?? globalWallpaper }

    static func set(bubble: String?, wallpaper: String?, conv: String?) {
        let d = AccountSpace.current.defaults
        let suffix = conv.map { "." + $0 } ?? ""
        if let bubble { d.set(bubble, forKey: bubbleKey + suffix) } else if conv != nil { d.removeObject(forKey: bubbleKey + suffix) }
        if let wallpaper { d.set(wallpaper, forKey: wallpaperKey + suffix) } else if conv != nil { d.removeObject(forKey: wallpaperKey + suffix) }
    }

    static func bubbleLabel(_ id: String) -> String {
        switch id {
        case "sky": return "Sky"; case "teal": return "Teal"; case "cyan": return "Cyan"; case "emerald": return "Emerald"
        case "green": return "Green"; case "lime": return "Lime"; case "amber": return "Amber"; case "orange": return "Orange"
        case "red": return "Red"; case "rose": return "Rose"; case "pink": return "Pink"; case "fuchsia": return "Fuchsia"
        case "purple": return "Purple"; case "violet": return "Violet"; case "indigo": return "Indigo"
        default: return "Default"
        }
    }

    static func wallpaperLabel(_ id: String) -> String {
        switch id {
        case "default": return "Plain"; case "slate": return "Slate"; case "sand": return "Sand"; case "sage": return "Sage"
        case "mint": return "Mint"; case "lavender": return "Lavender"; case "peach": return "Peach"; case "rose": return "ctx.wallpaper.rose"
        case "sky": return "Sky"; case "forest": return "Forest"; case "dusk": return "Dusk"; case "midnight": return "Midnight"
        case "ocean": return "Ocean"; case "aurora": return "Aurora"; case "sunset": return "Sunset"; case "blush": return "Coral"
        default: return "Default"
        }
    }

    // The Appearance row's value: one "Default" while both are untouched.
    static func summary(bubble: String, wallpaper: String) -> String {
        if bubble == defaultBubble && wallpaper == coura { return String(localized: "Default", bundle: AppLanguage.bundle) }
        return String(localized: String.LocalizationValue(bubbleLabel(bubble)), bundle: AppLanguage.bundle) + " · "
            + String(localized: String.LocalizationValue(wallpaperLabel(wallpaper)), bundle: AppLanguage.bundle)
    }
}

// A conversation's "seen" tick color, and its read receipts sent on screen and on each new message.
struct SeenAndReceipts: ViewModifier {
    let conv: String
    let count: Int
    let send: () -> Void
    func body(content: Content) -> some View {
        content
            .environment(\.chatSeenTick, ChatLooks.seenTick(ChatLooks.bubble(for: conv)))
            .onAppear(perform: send)
            .onChange(of: count) { _, _ in send() }
    }
}

// The color of my bubbles in the conversation on screen.
private struct BubbleColorKey: EnvironmentKey { static let defaultValue: Color? = nil }
private struct SeenTickKey: EnvironmentKey { static let defaultValue = Color(hex: 0x06d6a0) }
extension EnvironmentValues {
    var chatSeenTick: Color {
        get { self[SeenTickKey.self] }
        set { self[SeenTickKey.self] = newValue }
    }
    var chatBubbleColor: Color? {
        get { self[BubbleColorKey.self] }
        set { self[BubbleColorKey.self] = newValue }
    }
}

// A wallpaper exactly as the chat paints it (the COURA one is a pattern).
struct ChatWallpaper: View {
    let id: String
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let dark = scheme == .dark
        switch id {
        case "coura": ChatBackground()
        case "default": Palette.chatFeedBg
        case "slate": Color(hex: dark ? 0x111827 : 0xCBD5E1)
        case "sand": Color(hex: 0xE9DCC9)
        case "sage": Color(hex: 0xD8E2D3)
        case "mint": Color(hex: 0xD7F0E3)
        case "lavender": Color(hex: 0xE3DBF5)
        case "peach": Color(hex: 0xFBE0CF)
        case "rose": Color(hex: 0xF1D9D9)
        case "sky": gradient([0x89F7FE, 0x66A6FF])
        case "forest": gradient([0x1E5631, 0x0B1F14])
        case "dusk": gradient([0x1b2735, 0x0d1117])
        case "midnight": gradient([0x0F0C29, 0x302B63, 0x24243E])
        case "ocean": gradient([0x13547a, 0x80d0c7])
        case "aurora": gradient([0x00C9A7, 0x5B247A])
        case "sunset": gradient([0xee9ca7, 0xffdde1])
        case "blush": gradient([0xF093FB, 0xF5576C])
        default: ChatBackground()
        }
    }
    private func gradient(_ c: [UInt32]) -> LinearGradient {
        LinearGradient(colors: c.map { Color(hex: $0) }, startPoint: .top, endPoint: .bottom)
    }
}

// The animated preview at the top of the picker (Android AppearanceLivePreview): two messages
// come in, then "typing…" and a reply, in a loop.
struct AppearanceLivePreview: View {
    let bubble: String
    let wallpaper: String
    var height: CGFloat = 210
    @AppStorage(BubbleShape.key) private var shapeId = "classic"
    @State private var step = 0
    @State private var typing = false
    @State private var reply = false

    var body: some View {
        ZStack(alignment: .bottom) {
            ChatWallpaper(id: wallpaper).animation(.easeInOut(duration: 0.5), value: wallpaper)
            VStack(spacing: 6) {
                Spacer(minLength: 0)
                if step >= 1 { bubbleView("Hey! How do you like the new colors? 🎨", sent: false).transition(.move(edge: .bottom).combined(with: .opacity)) }
                if step >= 2 { bubbleView("Love them 😍", sent: true).transition(.move(edge: .bottom).combined(with: .opacity)) }
                if typing { bubbleView("•••", sent: false).transition(.opacity) }
                if reply { bubbleView("Call tonight?", sent: false).transition(.move(edge: .bottom).combined(with: .opacity)) }
            }
            .padding(12)
        }
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: step)
        .animation(.easeInOut(duration: 0.25), value: typing)
        .animation(.easeInOut(duration: 0.3), value: reply)
        .task {
            try? await Task.sleep(nanoseconds: 250_000_000); step = 1
            try? await Task.sleep(nanoseconds: 650_000_000); step = 2
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_100_000_000); typing = true
                try? await Task.sleep(nanoseconds: 1_500_000_000); typing = false; reply = true
                try? await Task.sleep(nanoseconds: 3_400_000_000); reply = false
                try? await Task.sleep(nanoseconds: 900_000_000)
            }
        }
    }

    private func bubbleView(_ text: String, sent: Bool) -> some View {
        let fill = sent ? ChatLooks.color(bubble) : Palette.bubbleReceived
        return HStack {
            if sent { Spacer() }
            HStack(alignment: .bottom, spacing: 8) {
                Text(LocalizedStringKey(text)).font(roboto(15)).foregroundStyle(sent ? .white : Palette.textWhite)
                if text != "•••" {
                    Text("12:04").font(roboto(11)).foregroundStyle((sent ? Color.white : Palette.textWhite).opacity(0.6))
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(BubbleShape.shape(shapeId, sent: sent).fill(fill))
            .animation(.easeInOut(duration: 0.45), value: bubble)
            if !sent { Spacer() }
        }
    }
}

// "Bubble color and wallpaper" (Android BubbleWallpaperScreen, or ConversationBubbleWallpaperScreen
// for one conversation): the live preview on top, the sets, then the two palettes. A tap applies
// at once.
struct BubbleWallpaperView: View {
    var convId: String? = nil
    @State private var bubble = ChatLooks.globalBubble
    @State private var wallpaper = ChatLooks.globalWallpaper
    @State private var custom = false

    var body: some View {
        VStack(spacing: 0) {
            SubPageHeader(title: "Bubble color and wallpaper")
            AppearanceLivePreview(bubble: bubble, wallpaper: wallpaper)
                .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 2)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if convId != nil {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Customize this conversation").font(roboto(17)).foregroundStyle(Palette.textWhite)
                                Text("Use a different bubble color and wallpaper just for this conversation").font(roboto(13))
                                    .foregroundStyle(Palette.textMuted)
                            }
                            Spacer()
                            CouraSwitch(isOn: Binding(get: { custom }, set: { on in
                                custom = on
                                ChatLooks.set(bubble: on ? bubble : nil, wallpaper: on ? wallpaper : nil, conv: convId)
                                if !on { bubble = ChatLooks.globalBubble; wallpaper = ChatLooks.globalWallpaper }
                            }))
                        }
                        .padding(.horizontal, 16).padding(.vertical, 14)
                        .background(RoundedRectangle(cornerRadius: 16).fill(Palette.infoCard))
                        .padding(.horizontal, 16).padding(.top, 14)
                    }
                    if convId == nil || custom { editor }
                }
                .padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            if let convId {
                custom = ChatLooks.bubbleOverride(convId) != nil || ChatLooks.wallpaperOverride(convId) != nil
                bubble = ChatLooks.bubble(for: convId); wallpaper = ChatLooks.wallpaper(for: convId)
            }
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 0) {
            InfoSectionTitle(text: "Sets")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(ChatLooks.sets, id: \.1) { b, w in setTile(b, w) }
                }
                .padding(.horizontal, 16)
            }
            InfoSectionTitle(text: "Customize")
            VStack(alignment: .leading, spacing: 0) {
                Text("Choose a bubble color").font(roboto(13, .semibold)).foregroundStyle(Palette.textMuted).padding(.horizontal, 16)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 8) {
                    ForEach(ChatLooks.palette, id: \.0) { id, _ in swatch(id) }
                }
                .padding(.top, 8)
                Rectangle().fill(Palette.border.opacity(0.4)).frame(height: 0.5).padding(.horizontal, 16).padding(.vertical, 14)
                Text("Choose a wallpaper").font(roboto(13, .semibold)).foregroundStyle(Palette.textMuted).padding(.horizontal, 16)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 8) {
                    ForEach(ChatLooks.wallpapers, id: \.self) { id in wallTile(id) }
                }
                .padding(.top, 8)
            }
            .padding(.vertical, 14)
            .background(RoundedRectangle(cornerRadius: 16).fill(Palette.infoCard))
            .padding(.horizontal, 16)
        }
    }

    private func apply(bubble b: String? = nil, wallpaper w: String? = nil) {
        if let b { bubble = b }
        if let w { wallpaper = w }
        ChatLooks.set(bubble: b ?? (convId == nil ? nil : bubble), wallpaper: w ?? (convId == nil ? nil : wallpaper), conv: convId)
    }

    private func check(_ on: Bool) -> some View {
        ZStack {
            if on {
                Circle().fill(Palette.accentBlue).frame(width: 20, height: 20)
                Image("mi_check").renderingMode(.template).resizable().frame(width: 13, height: 13).foregroundStyle(.white)
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.55), value: on)
    }

    private func setTile(_ b: String, _ w: String) -> some View {
        let on = bubble == b && wallpaper == w
        return VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                ChatWallpaper(id: w)
                VStack(spacing: 5) {
                    Spacer()
                    RoundedRectangle(cornerRadius: 6).fill(Palette.bubbleReceived).frame(width: 38, height: 12).frame(maxWidth: .infinity, alignment: .leading)
                    RoundedRectangle(cornerRadius: 6).fill(ChatLooks.color(b)).frame(width: 42, height: 12).frame(maxWidth: .infinity, alignment: .trailing)
                }
                .padding(8)
                check(on).padding(6)
            }
            .frame(width: 76, height: 100)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(on ? Palette.accentBlue : Palette.border.opacity(0.6), lineWidth: on ? 2.5 : 1))
            Text(LocalizedStringKey(ChatLooks.wallpaperLabel(w))).font(roboto(12, on ? .semibold : .regular)).foregroundStyle(on ? Palette.textWhite : Palette.textMuted).lineLimit(1)
        }
        .frame(width: 76)
        .contentShape(Rectangle())
        .onTapGesture { apply(bubble: b, wallpaper: w) }
    }

    private func swatch(_ id: String) -> some View {
        let on = bubble == id
        let c = ChatLooks.color(id)
        return VStack(spacing: 3) {
            ZStack {
                Circle().stroke(on ? c : .clear, lineWidth: 2.5).frame(width: 54, height: 54)
                Circle().fill(c).frame(width: 44, height: 44).scaleEffect(on ? 1 : 0.86)
                if on { Image("mi_check").renderingMode(.template).resizable().frame(width: 20, height: 20).foregroundStyle(.white) }
            }
            .animation(.spring(response: 0.3, dampingFraction: 0.6), value: on)
            Text(LocalizedStringKey(ChatLooks.bubbleLabel(id))).font(roboto(11)).foregroundStyle(Palette.textWhite).lineLimit(1).opacity(on ? 1 : 0)
        }
        .contentShape(Rectangle())
        .onTapGesture { apply(bubble: id) }
        .accessibilityIdentifier("bubble-" + id)
    }

    private func wallTile(_ id: String) -> some View {
        let on = wallpaper == id
        return VStack(spacing: 3) {
            ZStack {
                ChatWallpaper(id: id)
                check(on)
            }
            .frame(width: 60, height: 60)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(on ? Palette.accentBlue : Palette.border.opacity(0.6), lineWidth: on ? 2.5 : 1))
            Text(LocalizedStringKey(ChatLooks.wallpaperLabel(id))).font(roboto(11)).foregroundStyle(Palette.textWhite).lineLimit(1).opacity(on ? 1 : 0)
        }
        .contentShape(Rectangle())
        .onTapGesture { apply(wallpaper: id) }
    }
}
