import SwiftUI

// COURA's colors, the same values as the Android app (ui/theme/AppColors.kt), light and dark. Each
// follows the phone's appearance, as ThemeState does on Android by default.
enum Palette {
    private static func dynamic(light: UInt32, dark: UInt32, darkAlpha: CGFloat = 1, lightAlpha: CGFloat = 1) -> Color {
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark ? UIColor(hex: dark, alpha: darkAlpha) : UIColor(hex: light, alpha: lightAlpha)
        })
    }

    static let bgDark = dynamic(light: 0xFFFFFF, dark: 0x0d1117)
    // Secondary background (headers, cards).
    static let bgDark2 = dynamic(light: 0xFFFFFF, dark: 0x161b22)
    // Background of the message area only.
    static let chatFeedBg = dynamic(light: 0xE5E7EB, dark: 0x0d1117)
    // COURA brand blue, same in both themes.
    static let accentBlue = Color(hex: 0x2563eb)
    // Buttons, switches, icons, the active tab: everywhere that isn't a message bubble.
    static let appAccent = Color(hex: 0x1a73c8)
    static let textWhite = dynamic(light: 0x111B21, dark: 0xFFFFFF)
    static let textMuted = dynamic(light: 0x111B21, dark: 0xFFFFFF, darkAlpha: 0.65, lightAlpha: 0.65)
    // Explanations under a settings row.
    static let settingsSubText = dynamic(light: 0x111B21, dark: 0xFFFFFF, darkAlpha: 0.78, lightAlpha: 0.78)
    static let teal = Color(hex: 0x06d6a0)
    static let danger = Color(hex: 0xf25f5c)
    static let surfaceBg = dynamic(light: 0xF3F4F6, dark: 0x1c2128)
    static let surfaceBg2 = dynamic(light: 0xD5D9DC, dark: 0x21262d)
    static let border = dynamic(light: 0xC5CAD0, dark: 0x30363d)
    // Outgoing bubble: COURA's original blue by default (Appearance > Chat bubble on Android).
    static let bubbleSent = Color(hex: 0x1a73c8)
    static let bubbleReceived = dynamic(light: 0xFAFAFA, dark: 0x2d3748)
    static let dialogBg = dynamic(light: 0xFFFFFF, dark: 0x1c2128)
    // Info pages (profile, contact info): light grey, the main background in dark mode.
    static let infoPage = dynamic(light: 0xF4F5F6, dark: 0x0d1117)
    static let infoCard = dynamic(light: 0xFFFFFF, dark: 0x161b22)
    static let fabDarkNavy = Color(hex: 0x1a315e)
}

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: alpha)
    }
}

extension UIColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255,
                  alpha: alpha)
    }
}
