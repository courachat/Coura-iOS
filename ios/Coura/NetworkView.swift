import SwiftUI

// "Network and servers", as Android's NetworkServersScreen: Tor, COURA airplane mode, and the three
// kinds of servers.
struct NetworkView: View {
    @EnvironmentObject var settings: AppSettings
    @State private var sub: Sub?
    @State private var refresh = 0
    enum Sub: Hashable, Identifiable { case messages, files, calls; var id: Self { self } }

    // "7 built-in · no custom", or "Only yours · 2 custom" (Android servers_summary_*).
    private var relaySummary: String {
        own(count: RelaySettings.custom.count, builtIn: RelaySettings.enabledDefaults.count, useDefaults: RelaySettings.useDefaults)
    }

    private func own(count n: Int, builtIn: Int, useDefaults: Bool) -> String {
        let own = n == 0 ? String(localized: "no custom", bundle: AppLanguage.bundle) : String(localized: "\(n) custom", bundle: AppLanguage.bundle)
        return useDefaults
            ? String(localized: "\(builtIn) built-in · \(own)", bundle: AppLanguage.bundle)
            : String(localized: "Only yours · \(own)", bundle: AppLanguage.bundle)
    }

    private func summary(_ l: ServerList) -> String {
        own(count: l.custom.count, builtIn: l.enabledDefaults.count, useDefaults: l.useDefaults)
    }

    var body: some View {
        SettingsPage(title: "Network and servers") {
            InfoSectionTitle(text: "Network privacy")
            InfoCard {
                // Tor comes last to iOS: until it routes the traffic, the switch stays off rather than
                // claiming a protection that is not there.
                IconToggleRow(icon: "coura_tor", iconSize: 22, gap: 20, title: "Tor",
                              note: "Route all app traffic through the Tor network to hide your IP address and strengthen your anonymity. Applies to every account on this phone.",
                              isOn: .constant(false))
            }
            InfoSectionTitle(text: "Cut the connection")
            InfoCard {
                IconToggleRow(icon: "coura_airplane", iconSize: 24, gap: 18, title: "COURA airplane mode",
                              note: "When this mode is on, COURA cuts all its internet connections. Nothing is sent or received from the app.",
                              isOn: $settings.airplane)
            }
            InfoSectionTitle(text: "Servers")
            InfoCard {
                CategoryRow(icon: "coura_chat", title: "Messages", summary: relaySummary)
                    .id(refresh)
                    .onTapGesture { sub = .messages }
                    .accessibilityIdentifier("servers-messages")
                CardDivider()
                CategoryRow(icon: "coura_file", title: "Files", summary: summary(.files))
                    .id(refresh)
                    .onTapGesture { sub = .files }
                    .accessibilityIdentifier("servers-files")
                CardDivider()
                CategoryRow(icon: "coura_phone", title: "Calls", summary: summary(.calls))
                    .id(refresh)
                    .onTapGesture { sub = .calls }
                    .accessibilityIdentifier("servers-calls")
            }
        }
        .onAppear { refresh += 1 }
        .navigationDestination(item: $sub) { s in
            switch s {
            case .messages: MessageServersView()
            case .files: OtherServersView(kind: .files)
            case .calls: OtherServersView(kind: .calls)
            }
        }
    }
}

// Between two rows of a card, inset like the rows' text (Android InfoCardDivider).
struct CardDivider: View {
    var body: some View {
        Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 58)
    }
}

private struct IconToggleRow: View {
    let icon: String
    let iconSize: CGFloat
    let gap: CGFloat
    let title: String
    let note: String
    @Binding var isOn: Bool
    var body: some View {
        HStack(spacing: 0) {
            Image(icon).renderingMode(.template).resizable().frame(width: iconSize, height: iconSize)
                .foregroundStyle(Palette.textMuted)
            VStack(alignment: .leading, spacing: 3) {
                Text(LocalizedStringKey(title)).font(roboto(17)).foregroundStyle(Palette.textWhite).fixedSize(horizontal: false, vertical: true)
                Text(LocalizedStringKey(note)).font(roboto(15)).foregroundStyle(Palette.settingsSubText).fixedSize(horizontal: false, vertical: true).lineSpacing(3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, gap).padding(.trailing, 12)
            CouraSwitch(isOn: $isOn)
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .contentShape(Rectangle())
        .onTapGesture { isOn.toggle() }
    }
}

private struct CategoryRow: View {
    let icon: String
    let title: String
    let summary: String
    var body: some View {
        HStack(spacing: 0) {
            Image(icon).renderingMode(.template).resizable().frame(width: 22, height: 22)
                .foregroundStyle(Palette.textMuted)
            VStack(alignment: .leading, spacing: 0) {
                Text(LocalizedStringKey(title)).font(roboto(17)).foregroundStyle(Palette.textWhite).fixedSize(horizontal: false, vertical: true)
                Text(summary).font(roboto(15)).foregroundStyle(Palette.settingsSubText).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 20)
            Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Palette.textMuted).frame(width: 22, height: 22)
        }
        .padding(.horizontal, 16).padding(.vertical, 13)
        .contentShape(Rectangle())
    }
}
