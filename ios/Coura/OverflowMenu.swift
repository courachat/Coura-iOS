import SwiftUI

// The ⋮ menu of the main screen, as in Android's MainActivity: a dimmed screen and a card in the
// top corner, its entries depending on the tab. The card is as wide as its longest entry, except the
// new room's, which wraps instead of widening it.
struct OverflowMenu: View {
    let tab: String
    let onClose: () -> Void
    let onSelect: (String) -> Void
    @EnvironmentObject var settings: AppSettings
    @Environment(\.colorScheme) private var scheme
    @State private var width: CGFloat = 180

    private var items: [String] {
        switch tab {
        case "calls": return ["clear_calls", "settings"]
        case "contacts": return ["add_contact", "settings"]
        case "coura": return ["settings"]
        // Light/dark at hand, under "My profile", then airplane mode.
        default: return ["profile", "theme", "airplane", "new_group", "new_channel", "new_room", "settings"]
        }
    }

    private func label(_ id: String) -> String {
        switch id {
        case "clear_calls": return "Clear call history"
        case "add_contact": return "Add a contact"
        case "profile": return "My profile"
        case "new_group": return "New group"
        case "new_channel": return "New channel"
        case "new_room": return "New ephemeral room"
        // Android trims the string's trailing space: "Airplane mode:OFF".
        case "airplane": return "Airplane mode:"
        // What a tap does: the other theme.
        case "theme": return scheme == .dark ? "Light theme" : "Dark theme"
        default: return "Settings"
        }
    }

    private func text(_ id: String) -> Text {
        let base = Text(LocalizedStringKey(label(id)))
        guard id == "airplane" else { return base }
        // Like the key mode in a chat's menu: ON in blue, OFF in grey.
        return base + (settings.airplane ? Text("ON") : Text("OFF"))
            .foregroundColor(settings.airplane ? Palette.accentBlue : Palette.textMuted)
            .font(roboto(16, .semibold))
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.opacity(0.30).contentShape(Rectangle()).onTapGesture(perform: onClose)
            // Measures the widest entry other than the new room's.
            VStack(alignment: .leading, spacing: 0) {
                ForEach(items.filter { $0 != "new_room" }, id: \.self) { id in
                    text(id).font(roboto(16)).padding(.horizontal, 20).fixedSize()
                }
            }
            .fixedSize()
            .hidden()
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = min(320, max(180, $0)) }

            VStack(alignment: .leading, spacing: 0) {
                ForEach(items, id: \.self) { id in
                    text(id)
                        .font(roboto(16)).foregroundStyle(Palette.textWhite)
                        .lineLimit(2).lineSpacing(0)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20).padding(.vertical, 16)
                        .contentShape(Rectangle())
                        .onTapGesture { onClose(); onSelect(id) }
                        .accessibilityIdentifier("menu-" + id)
                }
            }
            .frame(width: width)
            .background(RoundedRectangle(cornerRadius: 14).fill(Palette.dialogBg)
                .shadow(color: .black.opacity(0.25), radius: 12, y: 6))
            .padding(.top, 52).padding(.trailing, 8)
        }
    }
}
