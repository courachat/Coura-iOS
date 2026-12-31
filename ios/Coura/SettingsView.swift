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
    @ObservedObject private var lock = AppLock.shared
    @State private var pendingAction: (() -> Void)?
    @State private var askPin = false
    @State private var showDestroy = false
    @State private var showRegenerate = false

    private struct Section: Identifiable {
        let id: String
        let label: String
        let icon: String
        var danger = false
    }

    // A single account: "Add an account" (Android shows "Switch account" once a second one exists).
    private var groups: [[Section]] { [
        [.init(id: "appearance", label: "Appearance", icon: "ic_set_appearance"),
         .init(id: "notifications", label: "Notifications", icon: "ic_bell_settings"),
         .init(id: "privacy", label: "Privacy", icon: "ic_set_privacy"),
         .init(id: "chats", label: "Chats", icon: "ic_set_chats")],
        [.init(id: "network", label: "Network and servers", icon: "ic_set_network"),
         // One account: add one (a person); two: switch (opposite arrows), as Android.
         .init(id: "account", label: Accounts.shared.hasMultiple ? "Switch account" : "Add an account",
               icon: Accounts.shared.hasMultiple ? "ic_set_switch" : "ic_set_account"),
         .init(id: "recovery", label: "Backup and recovery", icon: "ic_set_recovery")],
        [.init(id: "invite", label: "Invite a friend", icon: "ic_set_invite"),
         .init(id: "help", label: "Help", icon: "ic_set_help")],
        [.init(id: "regenerate", label: "Generate a new ID", icon: "ic_set_regenerate", danger: true),
         .init(id: "destroy", label: "Destroy account", icon: "ic_set_destroy", danger: true)],
    ] }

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

            // No protection anywhere (no phone security, no COURA code): the reminder, until closed.
            if !bannerDismissed && !AppLock.hasDeviceSecurity && !lock.hasPin {
                HStack(spacing: 0) {
                    Image("coura_lock").renderingMode(.template).resizable().frame(width: 22, height: 22)
                        .foregroundStyle(Color(hex: 0xf0b429))
                    VStack(alignment: .leading, spacing: 0) {
                        Text("No security code set").font(roboto(14, .semibold)).foregroundStyle(.white)
                        Text("Set one up to protect your sensitive services.").font(roboto(12))
                            .foregroundStyle(.white.opacity(0.75))
                            .onTapGesture { onOpen("privacy") }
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
                                ProfileAvatar(id: account.couraId ?? "", name: account.displayName, size: 48, photoKey: ProfilePhotos.myKey)
                                VStack(alignment: .leading, spacing: 0) {
                                    Text("My profile").font(roboto(19, .semibold)).foregroundStyle(Palette.textWhite)
                                    // Which account this is, once a second one exists (Android
                                    // AccountManager.getLabel), never a display name.
                                    if Accounts.shared.hasMultiple {
                                        Text(Accounts.shared.label(Accounts.shared.shown.id)).font(roboto(13)).foregroundStyle(Palette.textMuted)
                                    }
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 16).padding(.vertical, 14).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("settings-profile")
                    }
                    ForEach(groups.indices, id: \.self) { i in
                        InfoCard {
                            ForEach(groups[i]) { s in
                                Button { open(s.id) } label: {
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
                    .padding(.top, 8).padding(.bottom, 22)
                }
                .padding(.top, 16)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .overlay {
            if showDestroy { DestroyAccountDialog(onDismiss: { showDestroy = false }) }
            if showRegenerate { RegenerateIdDialog(onDismiss: { showRegenerate = false }) }
        }
        .fullScreenCover(isPresented: $askPin) {
            PinEntryView(onUnlocked: { askPin = false; let a = pendingAction; pendingAction = nil; a?() },
                         onCancel: { askPin = false; pendingAction = nil })
        }
    }

    // Recovery and the two irreversible actions need an authentication first (Android requireAuth).
    private func open(_ id: String) {
        switch id {
        case "recovery": requireAuth("Authenticate to open backup and recovery") { onOpen("recovery") }
        case "regenerate": requireAuth("Authenticate to generate a new ID") { showRegenerate = true }
        case "destroy": requireAuth("Authenticate to destroy the account") { showDestroy = true }
        default: onOpen(id)
        }
    }

    // The phone own method first, the COURA code otherwise; with neither, never a code created on
    // the spot (anyone holding the unlocked phone could authorize themselves): to Privacy instead.
    private func requireAuth(_ reason: String, _ action: @escaping () -> Void) {
        if AppLock.hasDeviceSecurity {
            Task { if await AppLock.authenticate(reason: String(localized: String.LocalizationValue(reason), bundle: AppLanguage.bundle)) { action() } }
        } else if lock.hasPin {
            pendingAction = action
            askPin = true
        } else {
            Toast.shared.show("⚠ First set a code in Privacy → App lock")
            onOpen("privacy")
        }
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
