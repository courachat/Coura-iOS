import SwiftUI

// "Appearance", as Android's AppearanceScreen: the translation note, then the three cards (language
// and theme; chats; home screen and navigation), each row with its current value and a chevron. The
// theme and message-size choices open the same radio dialogs.
struct AppearanceView: View {
    @EnvironmentObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @State private var picker: Picker?
    @State private var showLooks = false
    @State private var showIcons = false
    @AppStorage(BubbleShape.key) private var shapeId = "classic"
    @AppStorage(DisplayMode.key) private var compact = false

    enum Picker: Identifiable { case theme, fontSize, language, shape, displayMode; var id: Self { self } }

    private var themeLabel: String {
        switch settings.themeMode {
        case .system: return "System default"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                Text("Appearance").font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite).padding(.leading, 4)
                Spacer()
            }
            .padding(.horizontal, 4).padding(.vertical, 8)
            .background(Palette.bgDark2)
            Rectangle().fill(Palette.border).frame(height: 1)

            ScrollView {
                VStack(spacing: 0) {
                    // Every language is AI-translated; "Write to the team" opens the official channel.
                    // One sentence with the link inside, so each language places it where it reads.
                    if OfficialChannel.channelId != nil {
                        Text("Some translations in the app are AI-generated and may be inaccurate. If you spot one, let us know: \(Text("Write to the team").foregroundColor(Palette.accentBlue).font(robotoItalic(13, .semibold))).")
                            .font(robotoItalic(13)).foregroundStyle(Palette.textMuted).lineSpacing(3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .onTapGesture { CallLinkSignals.shared.openTeam = true }
                            .accessibilityAddTraits(.isButton)
                            .padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 2)
                    }

                    InfoSectionTitle(text: "Language and theme")
                    InfoCard {
                        AppearanceRow(title: "Language", value: AppLanguage.label(settings.language)) { picker = .language }
                            .accessibilityIdentifier("appearance-language")
                        AppearanceRow(title: "Theme", value: themeLabel) { picker = .theme }
                            .accessibilityIdentifier("appearance-theme")
                    }
                    InfoSectionTitle(text: "Chats")
                    InfoCard {
                        AppearanceRow(title: "Bubble color and wallpaper", value: ChatLooks.summary(bubble: ChatLooks.globalBubble, wallpaper: ChatLooks.globalWallpaper)) { showLooks = true }
                            .accessibilityIdentifier("appearance-looks")
                        AppearanceRow(title: "Bubble shape", value: BubbleShape.label(shapeId)) { picker = .shape }
                            .accessibilityIdentifier("appearance-shape")
                        AppearanceRow(title: "Message text size", value: MessageFontSize.label(settings.messageFontSize)) { picker = .fontSize }
                            .accessibilityIdentifier("appearance-fontsize")
                    }
                    InfoSectionTitle(text: "Home screen and navigation")
                    InfoCard {
                        AppearanceRow(title: "App icon", value: AppIcons.current.isDefault ? "Default" : AppIcons.current.label) { showIcons = true }
                            .accessibilityIdentifier("appearance-icon")
                        AppearanceRow(title: "Display mode", value: compact ? "Compact" : "ctx.display.normal") { picker = .displayMode }
                            .accessibilityIdentifier("appearance-display")
                    }
                }
                .padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .navigationDestination(isPresented: $showLooks) { BubbleWallpaperView() }
        .navigationDestination(isPresented: $showIcons) { AppIconView() }
        .toolbar(.hidden, for: .navigationBar)
        .overlay {
            switch picker {
            case .theme:
                RadioDialog(title: "Choose a theme",
                            options: [("system", "System default"), ("light", "Light"), ("dark", "Dark")],
                            initial: settings.themeMode.rawValue,
                            onCancel: { picker = nil }) { key in
                    settings.themeMode = AppSettings.ThemeMode(rawValue: key) ?? .system
                    picker = nil
                }
            case .fontSize:
                RadioDialog(title: "Message text size",
                            options: MessageFontSize.ids.map { ($0, MessageFontSize.label($0)) },
                            initial: settings.messageFontSize,
                            onCancel: { picker = nil }) { key in
                    settings.messageFontSize = key
                    picker = nil
                }
            case .language:
                LanguagePickerDialog(current: settings.language, onCancel: { picker = nil }) { code in
                    settings.language = code
                    picker = nil
                }
            case .shape: BubbleShapePicker { picker = nil }
            case .displayMode: DisplayModePicker { picker = nil }
            case nil: EmptyView()
            }
        }
    }
}

// The message text sizes (Android MessageFontSizeState), in points.
enum MessageFontSize {
    static let ids = ["small", "normal", "large", "xlarge"]
    static func size(_ id: String) -> CGFloat {
        switch id { case "small": return 14; case "large": return 18; case "xlarge": return 20; default: return 16 }
    }
    static func label(_ id: String) -> String {
        switch id { case "small": return "Small"; case "large": return "Large"; case "xlarge": return "Extra large"; default: return "Normal" }
    }
}

// Small grey title above a card (Android InfoSectionTitle).
struct InfoSectionTitle: View {
    let text: String
    var body: some View {
        Text(LocalizedStringKey(text)).font(roboto(14, .semibold)).foregroundStyle(Palette.textMuted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 32).padding(.top, 22).padding(.bottom, 8)
    }
}

private struct AppearanceRow: View {
    let title: String
    let value: String?
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(LocalizedStringKey(title)).font(roboto(17)).foregroundStyle(Palette.textWhite)
                    if let value { Text(LocalizedStringKey(value)).font(roboto(13.5)).foregroundStyle(Palette.textMuted) }
                }
                Spacer(minLength: 6)
                Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Palette.textMuted).frame(width: 22, height: 22)
            }
            .padding(.horizontal, 16).padding(.vertical, 14).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// Android's choice dialog: dimmed screen, a 300 pt card with radio rows, Cancel and OK in blue.
struct RadioDialog: View {
    let title: String
    let options: [(String, String)]
    let initial: String
    let onCancel: () -> Void
    let onConfirm: (String) -> Void
    // No Cancel/OK: a tap chooses and closes (Android notification content picker).
    var instant = false
    @State private var selected: String?

    var body: some View {
        let current = selected ?? initial
        ZStack {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture(perform: onCancel)
            VStack(alignment: .leading, spacing: 0) {
                Text(LocalizedStringKey(title)).font(roboto(20, .bold)).foregroundStyle(Palette.textWhite).padding(.bottom, 24)
                ForEach(options, id: \.0) { key, label in
                    HStack(spacing: 16) {
                        ZStack {
                            if current == key {
                                Circle().fill(Palette.accentBlue)
                                Circle().fill(.white).frame(width: 10, height: 10)
                            } else {
                                Circle().stroke(Palette.border, lineWidth: 2)
                            }
                        }
                        .frame(width: 22, height: 22)
                        Text(LocalizedStringKey(label)).font(roboto(17)).foregroundStyle(Palette.textWhite)
                        Spacer()
                    }
                    .padding(.vertical, 14).contentShape(Rectangle())
                    .onTapGesture { if instant { onConfirm(key) } else { selected = key } }
                    .accessibilityIdentifier("radio-" + key)
                }
                if !instant {
                HStack(spacing: 24) {
                    Spacer()
                    Button(action: onCancel) { Text("Cancel").font(roboto(15, .bold)).foregroundStyle(Palette.accentBlue).padding(8) }
                    Button { onConfirm(current) } label: {
                        Text("OK").font(roboto(15, .bold)).foregroundStyle(Palette.accentBlue).padding(8)
                    }
                    .accessibilityIdentifier("dialogOk")
                }
                .padding(.top, 16)
                }
            }
            .padding(.horizontal, 24).padding(.vertical, 28)
            .frame(width: 300)
            .background(RoundedRectangle(cornerRadius: 20).fill(Palette.bgDark2))
        }
    }
}
