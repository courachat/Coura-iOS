import SwiftUI

// Avatars with colored initials, the same palette and the same color pick as the Android app
// (ui/components/Avatar.kt): an ID always gets the same color on both platforms.
enum AvatarColors {
    static let dark: [UInt32] = [0x253f6b, 0x0f4d38, 0x33245a, 0x564218, 0x54201e, 0x0f4d32, 0x25285e, 0x541f44]
    static let lightBg: [UInt32] = [0xdce8f9, 0xdaf1e7, 0xe9def7, 0xfaebd2, 0xf9dedc, 0xd9f2e4, 0xdfe0f7, 0xf7dfec]
    static let lightText: [UInt32] = [0x3b6bb0, 0x1f8f63, 0x7a4fb0, 0xb8802a, 0xbf5148, 0x1f9e73, 0x5457b0, 0xb84c85]
    static let bright: [UInt32] = [0x3b82f6, 0x06d6a0, 0x8b5cf6, 0xf59e0b, 0xef4444, 0x10b981, 0x6366f1, 0xec4899]

    // Kotlin's `hash = c.code + ((hash shl 5) - hash)` on 32-bit ints (UTF-16 code units, overflow
    // wrapping), then abs % size, as Android computes it.
    static func index(_ id: String, _ size: Int) -> Int {
        var hash: Int32 = 0
        for unit in id.utf16 { hash = Int32(unit) &+ ((hash << 5) &- hash) }
        let magnitude = hash == Int32.min ? Int64(Int32.min) : Int64(abs(hash))
        return Int(((magnitude % Int64(size)) + Int64(size)) % Int64(size))
    }

    static func background(_ id: String, dark isDark: Bool) -> Color {
        Color(hex: isDark ? dark[index(id, dark.count)] : lightBg[index(id, lightBg.count)])
    }
    static func text(_ id: String, dark isDark: Bool) -> Color {
        isDark ? .white : Color(hex: lightText[index(id, lightText.count)])
    }
    static func brightColor(_ id: String) -> Color { Color(hex: bright[index(id, bright.count)]) }
}

// Initials as Android's profileInitials: two words → their first letters, one word → its first two,
// no name → the ID's first two.
func profileInitials(name: String, id: String) -> String {
    let words = name.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    if words.count >= 2 { return (String(words[0].prefix(1)) + String(words[1].prefix(1))).uppercased() }
    if words.count == 1 { return String(words[0].prefix(2)).uppercased() }
    return String(id.prefix(2)).uppercased()
}

struct ProfileAvatar: View {
    let id: String
    var name: String = ""
    var size: CGFloat = 52
    var fontSize: CGFloat? = nil
    var isGroup = false
    // The stored photo to show instead of the initials (my own under ProfilePhotos.myKey).
    var photoKey: String? = nil
    @ObservedObject private var photos = ProfilePhotos.shared
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let isDark = scheme == .dark
        ZStack {
            Circle().fill(AvatarColors.background(id, dark: isDark))
            if let img = photos.image(photoKey ?? id) {
                Image(uiImage: img).resizable().scaledToFill().frame(width: size, height: size).clipShape(Circle())
            } else if isGroup {
                Image(systemName: "person.2.fill")
                    .font(roboto(size * 0.42))
                    .foregroundStyle(AvatarColors.text(id, dark: isDark))
            } else {
                Text(profileInitials(name: name, id: id))
                    .font(roboto(fontSize ?? size / 2.4, .bold))
                    .foregroundStyle(AvatarColors.text(id, dark: isDark))
            }
        }
        .frame(width: size, height: size)
    }
}
