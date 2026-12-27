import SwiftUI

// "Settings", as Android's SettingsScreen: the security-code reminder, my profile in its own card,
// then the sections grouped in white cards (no chevrons, no lines between rows), the two
// irreversible identity actions in red, and the version footer.
struct SettingsView: View {
    let onOpen: (String) -> Void
    @EnvironmentObject var account: Account
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var bannerDismissed = false

    private struct Section: Identifiable {
        let id: String
        let label: String
        let icon: String
        var danger = false
    }

    // A single account: "Add an account" (Android shows "Switch account" once a second one exists).
    private let groups: [[Section]] = [
        [.init(id: "appearance", label: "Appearance", icon: "ic_set_appearance"),
         .init(id: "notifications", label: "Notifications", icon: "ic_bell_settings"),
         .init(id: "privacy", label: "Privacy", icon: "ic_set_privacy"),
         .init(id: "chats", label: "Chats", icon: "ic_set_chats")],
        [.init(id: "network", label: "Network and servers", icon: "ic_set_network"),
         .init(id: "account", label: "Add an account", icon: "ic_set_account"),
         .init(id: "recovery", label: "Backup and recovery", icon: "ic_set_recovery")],
        [.init(id: "invite", label: "Invite a friend", icon: "ic_set_invite"),
         .init(id: "help", label: "Help", icon: "ic_set_help")],
        [.init(id: "regenerate", label: "Generate a new ID", icon: "ic_set_regenerate", danger: true),
         .init(id: "destroy", label: "Destroy account", icon: "ic_set_destroy", danger: true)],
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                Text("Settings").font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite).padding(.leading, 4)
                Spacer()
            }
            .padding(.horizontal, 4).padding(.vertical, 8)
            .background(Palette.bgDark2)
            Rectangle().fill(Palette.border).frame(height: 1)

            // No security code yet: the reminder, until closed.
            if !bannerDismissed {
                HStack(spacing: 0) {
                    Image("ic_set_privacy").renderingMode(.template).resizable().frame(width: 22, height: 22)
                        .foregroundStyle(Color(hex: 0xf0b429))
                    VStack(alignment: .leading, spacing: 0) {
                        Text("No security code set").font(roboto(14, .semibold)).foregroundStyle(.white)
                        Text("Set one up to protect your sensitive services.").font(roboto(12))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    .padding(.leading, 12)
                    Spacer(minLength: 8)
                    Button { bannerDismissed = true } label: {
                        Image(systemName: "xmark").font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.white.opacity(0.6)).frame(width: 28, height: 28)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(Color(hex: 0x3d2e0a))
            }

            ScrollView {
                VStack(spacing: 14) {
                    InfoCard {
                        Button { onOpen("profile") } label: {
                            HStack(spacing: 14) {
                                ProfileAvatar(id: account.couraId ?? "", name: account.displayName, size: 48)
                                Text("My profile").font(roboto(19, .semibold)).foregroundStyle(Palette.textWhite)
                                Spacer()
                            }
                            .padding(.horizontal, 16).padding(.vertical, 14).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("settings-profile")
                    }
                    .padding(.top, 2)
                    ForEach(groups.indices, id: \.self) { i in
                        InfoCard {
                            ForEach(groups[i]) { s in
                                Button { onOpen(s.id) } label: {
                                    HStack(spacing: 22) {
                                        Image(s.icon).renderingMode(.template).resizable().frame(width: 26, height: 26)
                                            .foregroundStyle(s.danger ? Palette.danger : Palette.textWhite.opacity(0.75))
                                        Text(LocalizedStringKey(s.label)).font(roboto(18))
                                            .foregroundStyle(s.danger ? Palette.danger : Palette.textWhite)
                                        Spacer()
                                    }
                                    .padding(.horizontal, 18).padding(.vertical, 17).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("settings-" + s.id)
                            }
                        }
                    }
                    VStack(spacing: 2) {
                        Text("COURA v1.0.0").font(mono(11)).foregroundStyle(Palette.textMuted)
                        Text("End-to-end encryption · Decentralized · Zero trace").font(roboto(10))
                            .foregroundStyle(scheme == .dark ? Color.white.opacity(0.4) : Palette.textMuted)
                    }
                    .padding(.vertical, 8)
                }
                .padding(.top, 16)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }
}

// White card on the light grey page (Android InfoCard), the main dark color in dark theme.
struct InfoCard<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(spacing: 0) { content }
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 16).fill(Palette.infoCard))
            .padding(.horizontal, 16)
    }
}
