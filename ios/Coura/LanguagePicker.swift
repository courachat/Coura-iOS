import SwiftUI

// The app's language, as Android's AppLanguage: the system one by default, or one of the 21 the
// app is translated into, the same for every account. Applied to the whole app at once through the
// SwiftUI locale (and the right-to-left layout for Arabic and Persian).
enum AppLanguage {
    // (code, name in that language, its English name: the key of its name in the current language)
    static let all: [(code: String, native: String, english: String)] = [
        ("fr", "Français", "French"), ("en", "English", "English"), ("es", "Español", "Spanish"),
        ("pt-BR", "Português (Brasil)", "Portuguese (Brazil)"), ("pt-PT", "Português (Portugal)", "Portuguese (Portugal)"),
        ("de", "Deutsch", "German"), ("ar", "العربية", "Arabic"), ("ru", "Русский", "Russian"),
        ("zh-Hans", "简体中文", "Chinese (Simplified)"), ("hi", "हिन्दी", "Hindi"), ("fa", "فارسی", "Persian"),
        ("tr", "Türkçe", "Turkish"), ("uk", "Українська", "Ukrainian"), ("id", "Bahasa Indonesia", "Indonesian"),
        ("it", "Italiano", "Italian"), ("nl", "Nederlands", "Dutch"), ("ja", "日本語", "Japanese"),
        ("ko", "한국어", "Korean"), ("sw", "Kiswahili", "Swahili"), ("pl", "Polski", "Polish"),
        ("vi", "Tiếng Việt", "Vietnamese"),
    ]

    static func locale(_ code: String) -> Locale { code.isEmpty ? .autoupdatingCurrent : Locale(identifier: code) }

    static func isRightToLeft(_ code: String) -> Bool {
        let lang = code.isEmpty ? (Locale.preferredLanguages.first ?? "en") : code
        return lang.hasPrefix("ar") || lang.hasPrefix("fa")
    }

    // The row's value in Appearance: the chosen language's own name, or "System language".
    static func label(_ code: String) -> String { all.first { $0.code == code }?.native ?? "System language" }
}

// Android's language dialog: "System language" first, then each language under its own name, with
// its name in the current language below; Cancel and OK.
struct LanguagePickerDialog: View {
    let current: String
    let onCancel: () -> Void
    let onConfirm: (String) -> Void
    @State private var selected: String?
    @Environment(\.locale) private var locale

    var body: some View {
        let chosen = selected ?? current
        // Alphabetical by the name in the app's current language, the line the reader scans.
        let ordered = AppLanguage.all.sorted {
            String(localized: String.LocalizationValue($0.english), locale: locale)
                .localizedCompare(String(localized: String.LocalizationValue($1.english), locale: locale)) == .orderedAscending
        }
        ZStack {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture(perform: onCancel)
            VStack(alignment: .leading, spacing: 0) {
                Text("Language").font(roboto(20, .bold)).foregroundStyle(Palette.textWhite)
                Text("Applies to every account on this phone.").font(roboto(13.5)).foregroundStyle(Palette.textMuted)
                    .padding(.top, 6).padding(.bottom, 18)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        row(code: "", title: Text("System language"), subtitle: Text("(device language)"), chosen: chosen)
                        ForEach(ordered, id: \.code) { l in
                            row(code: l.code, title: Text(verbatim: l.native), subtitle: Text(LocalizedStringKey(l.english)), chosen: chosen)
                        }
                    }
                }
                .frame(maxHeight: 340)
                HStack(spacing: 24) {
                    Spacer()
                    Button(action: onCancel) { Text("Cancel").font(roboto(15, .bold)).foregroundStyle(Palette.accentBlue).padding(8) }
                    Button { onConfirm(chosen) } label: {
                        Text("OK").font(roboto(15, .bold)).foregroundStyle(Palette.accentBlue).padding(8)
                    }
                }
                .padding(.top, 16)
            }
            .padding(.horizontal, 24).padding(.vertical, 28)
            .frame(width: 300)
            .background(RoundedRectangle(cornerRadius: 20).fill(Palette.bgDark2))
        }
    }

    private func row(code: String, title: Text, subtitle: Text, chosen: String) -> some View {
        HStack(spacing: 16) {
            ZStack {
                if chosen == code {
                    Circle().fill(Palette.accentBlue)
                    Circle().fill(.white).frame(width: 10, height: 10)
                } else {
                    Circle().stroke(Palette.border, lineWidth: 2)
                }
            }
            .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 0) {
                title.font(roboto(17)).foregroundStyle(Palette.textWhite)
                subtitle.font(roboto(13)).foregroundStyle(Palette.textWhite.opacity(0.6))
            }
            Spacer()
        }
        .padding(.vertical, 14).contentShape(Rectangle())
        .onTapGesture { selected = code }
        .accessibilityIdentifier("lang-" + (code.isEmpty ? "system" : code))
    }
}
