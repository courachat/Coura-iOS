import SwiftUI

// Settings → Backup and recovery (Android RecoveryHubScreen): the recovery code, and the
// conversation backup.
struct RecoveryHubView: View {
    let onOpenCode: () -> Void
    let onOpenBackup: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Backup and recovery")
            ScrollView {
                VStack(spacing: 10) {
                    InfoCard { row("mo_key", "Recovery code", "To get your account back on a new phone", onOpenCode).accessibilityIdentifier("recovery-code") }
                    InfoCard { row("mo_inventory_2", "Conversation backup", "To get your conversations back on a new phone", onOpenBackup) }
                }
                .padding(.top, 18).padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }

    private func row(_ icon: String, _ title: String, _ subtitle: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(icon).renderingMode(.template).resizable().frame(width: 21, height: 21).foregroundStyle(Palette.appAccent)
                    .frame(width: 40, height: 40).background(Circle().fill(Palette.appAccent.opacity(0.14)))
                VStack(alignment: .leading, spacing: 2) {
                    Text(LocalizedStringKey(title)).font(roboto(17)).foregroundStyle(Palette.textWhite)
                    Text(LocalizedStringKey(subtitle)).font(roboto(13)).foregroundStyle(Palette.textMuted)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.textMuted)
            }
            .padding(.horizontal, 16).padding(.vertical, 15).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// The recovery code (Android RecoveryScreen): hidden until asked for, in numbered groups, copy,
// and the two rules that matter.
struct RecoveryCodeView: View {
    @EnvironmentObject var account: Account
    @State private var revealed = false
    @State private var copied = false

    var body: some View {
        let groups = (account.recoveryCode ?? "").split(separator: "-").map(String.init)
        VStack(spacing: 0) {
            PageHeader(title: "Recovery code")
            ScrollView {
                VStack(spacing: 0) {
                    VStack(spacing: 14) {
                        Image("mo_key").renderingMode(.template).resizable().frame(width: 28, height: 28).foregroundStyle(Palette.appAccent)
                            .frame(width: 56, height: 56).background(Circle().fill(Palette.appAccent.opacity(0.14)))
                        Text("Your recovery code lets you get your account and ID back if you change phones.")
                            .font(roboto(15)).foregroundStyle(Palette.textWhite).multilineTextAlignment(.center).lineSpacing(4)
                    }
                    .padding(.horizontal, 32).padding(.top, 26)
                    InfoSectionTitle(text: "Your code")
                    InfoCard {
                        ZStack {
                            VStack(spacing: 8) {
                                ForEach(Array(stride(from: 0, to: groups.count, by: 3)), id: \.self) { start in
                                    HStack(spacing: 8) {
                                        ForEach(start..<min(start + 3, groups.count), id: \.self) { i in
                                            HStack(spacing: 0) {
                                                Text("\(i + 1)").font(roboto(11)).foregroundStyle(Palette.textMuted).frame(width: 16, alignment: .leading)
                                                Text(groups[i]).font(mono(15, .semibold)).kerning(1).foregroundStyle(Palette.textWhite)
                                                Spacer(minLength: 0)
                                            }
                                            .padding(10)
                                            .frame(maxWidth: .infinity)
                                            .background(RoundedRectangle(cornerRadius: 10).fill(Palette.surfaceBg))
                                        }
                                    }
                                }
                            }
                            // Hidden until asked for: someone looking over the shoulder sees nothing.
                            .blur(radius: revealed ? 0 : 10)
                            .animation(.easeInOut(duration: 0.35), value: revealed)
                            .accessibilityIdentifier("recoveryGroups")
                            if !revealed {
                                Button { revealed = true } label: {
                                    HStack(spacing: 8) {
                                        Image("mo_visibility").renderingMode(.template).resizable().frame(width: 18, height: 18)
                                        Text("Tap to show the code").font(roboto(14, .semibold))
                                    }
                                    .foregroundStyle(Palette.textWhite)
                                    .padding(.horizontal, 16).padding(.vertical, 10)
                                    .background(Capsule().fill(Palette.bgDark2.opacity(0.92)))
                                }
                                .accessibilityIdentifier("recoveryReveal")
                            }
                        }
                        .padding(16)
                        if revealed {
                            Button { revealed = false } label: {
                                HStack(spacing: 10) {
                                    Image("mo_visibility_off").renderingMode(.template).resizable().frame(width: 18, height: 18).foregroundStyle(Palette.textMuted)
                                    Text("Hide the code").font(roboto(15)).foregroundStyle(Palette.settingsSubText)
                                    Spacer()
                                }
                                .padding(.horizontal, 16).padding(.vertical, 12).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    Button {
                        UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: account.recoveryCode ?? ""]],
                                                      options: [.expirationDate: Date().addingTimeInterval(120), .localOnly: true])
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { copied = false }
                    } label: {
                        HStack(spacing: 8) {
                            if copied { Image(systemName: "checkmark").font(.system(size: 15, weight: .bold)) }
                            else { Image("coura_copy").renderingMode(.template).resizable().frame(width: 18, height: 18) }
                            (copied ? Text("Code copied!") : Text("Copy the code")).font(roboto(15, .semibold))
                        }
                        .foregroundStyle(.white).frame(maxWidth: .infinity).padding(.vertical, 14)
                        .background(RoundedRectangle(cornerRadius: 14).fill(Palette.appAccent))
                    }
                    .padding(.horizontal, 16).padding(.top, 16)
                    InfoSectionTitle(text: "Good to know")
                    InfoCard {
                        tip("coura_lock", "Never share your recovery code. Anyone with your code can take over your ID.")
                        Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 58)
                        tip("mo_key", "Copy this code and keep it somewhere safe. Without it, you won't be able to recover your account.")
                    }
                }
                .padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }

    private func tip(_ icon: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 20) {
            Image(icon).renderingMode(.template).resizable().frame(width: 22, height: 22).foregroundStyle(Palette.textMuted)
            Text(LocalizedStringKey(text)).font(roboto(14)).foregroundStyle(Palette.textWhite).lineSpacing(3)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
    }
}

// The 290 pt red-titled card of the two irreversible actions (Android DestroyDataModal,
// RegenerateIdConfirmDialog).
private struct DangerCard<Buttons: View>: View {
    let icon: String
    let title: LocalizedStringKey
    let texts: [LocalizedStringKey]
    let onDismiss: () -> Void
    @ViewBuilder let buttons: Buttons
    var body: some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea().onTapGesture(perform: onDismiss)
            VStack(spacing: 0) {
                Image(icon).renderingMode(.template).resizable().frame(width: 32, height: 32).foregroundStyle(Palette.danger)
                Text(title).font(roboto(15, .bold)).foregroundStyle(Palette.danger).multilineTextAlignment(.center).padding(.top, 10)
                ForEach(texts.indices, id: \.self) { i in
                    Text(texts[i]).font(roboto(13)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center).lineSpacing(5).padding(.top, 8)
                }
                buttons.padding(.top, 20)
            }
            .padding(.horizontal, 28).padding(.vertical, 24)
            .frame(width: 290)
            .background(RoundedRectangle(cornerRadius: 18).fill(Palette.bgDark2))
        }
    }
}

struct DestroyAccountDialog: View {
    let onDismiss: () -> Void
    @EnvironmentObject var account: Account
    @EnvironmentObject var chats: ChatStore
    @EnvironmentObject var groups: GroupStore
    @State private var destroying = false
    var body: some View {
        // With other accounts on this phone (Android DestroyDataModal): this one, or all of them.
        let multiple = Accounts.shared.hasMultiple
        DangerCard(icon: "coura_trash", title: multiple ? "Destroy an account?" : "Destroy the account?",
                   texts: ["The account and its conversations, contacts, keys and settings will be permanently erased from this phone. This cannot be undone.",
                           "An exported backup file is not erased: delete it yourself if needed."], onDismiss: onDismiss) {
            if destroying {
                HStack(spacing: 10) {
                    ProgressView().tint(Palette.danger)
                    Text("Destroying…").font(roboto(15)).foregroundStyle(Palette.settingsSubText)
                }
                .frame(height: 44)
            } else {
                VStack(spacing: 8) {
                    Button { destroy(all: false) } label: {
                        (multiple ? Text("Destroy this account") : Text("Destroy everything")).font(roboto(14, .bold)).foregroundStyle(.white)
                            .frame(maxWidth: .infinity).frame(height: 44).background(RoundedRectangle(cornerRadius: 12).fill(Palette.danger))
                    }
                    .accessibilityIdentifier("destroyConfirm")
                    if multiple {
                        Button { destroy(all: true) } label: {
                            Text("Destroy all accounts").font(roboto(14, .bold)).foregroundStyle(Palette.danger)
                                .frame(maxWidth: .infinity).frame(height: 44)
                                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Palette.border, lineWidth: 1))
                        }
                        .accessibilityIdentifier("destroyAll")
                    }
                    Button(action: onDismiss) {
                        Text("Cancel").font(roboto(15)).foregroundStyle(Palette.settingsSubText).frame(maxWidth: .infinity).frame(height: 40)
                    }
                    .accessibilityIdentifier("destroyCancel")
                }
            }
        }
    }
}

extension DestroyAccountDialog {
    fileprivate func destroy(all: Bool) {
        destroying = true
        Toast.shared.show(all ? "✓ All accounts destroyed" : "✓ Account destroyed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            if all { wipeAllAccounts() } else { wipeEverything(account: account, chats: chats, groups: groups) }
        }
    }
}

struct RegenerateIdDialog: View {
    let onDismiss: () -> Void
    @EnvironmentObject var account: Account
    @EnvironmentObject var chats: ChatStore
    @EnvironmentObject var groups: GroupStore
    @State private var working = false
    var body: some View {
        DangerCard(icon: "mo_autorenew", title: "Generate a new ID?",
                   texts: ["This creates a brand new identity. Your contacts won't be able to find you with your old ID anymore. You will also leave all your groups; if you are their administrator, the role will pass to another member. This cannot be undone."],
                   onDismiss: { if !working { onDismiss() } }) {
            if working {
                HStack(spacing: 10) {
                    ProgressView().tint(Palette.danger)
                    VStack(alignment: .leading, spacing: 0) {
                        Text("COURA will restart").font(roboto(13, .bold)).foregroundStyle(Palette.textMuted)
                        Text("Creating…").font(roboto(11)).foregroundStyle(Palette.textMuted)
                    }
                }
                .frame(height: 44)
            } else {
                VStack(spacing: 8) {
                    Button(action: regenerate) {
                        Text("Generate a new ID").font(roboto(14, .bold)).foregroundStyle(.white)
                            .frame(maxWidth: .infinity).frame(height: 44).background(RoundedRectangle(cornerRadius: 12).fill(Palette.danger))
                    }
                    Button(action: onDismiss) {
                        Text("Cancel").font(roboto(13)).foregroundStyle(Palette.textMuted).frame(maxWidth: .infinity).frame(height: 40)
                    }
                }
            }
        }
    }

    // Android regenerateIdentity: the groups are told I leave (with the old keys, while they
    // exist), a new code gives a new identity, the Signal keys of the old one go; conversations
    // and contacts stay. The new code is shown next.
    private func regenerate() {
        guard let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        working = true
        Task {
            // Groups to leave and no relay: the departures could not go out, and never could later
            // (the old keys are gone with the new ID) — Android newIdNeedsConnection.
            if !groups.groups.isEmpty, await RelayPool().queryCounted(["kinds": [0], "limit": 1], timeout: 6).answered == 0 {
                working = false
                Toast.shared.show(String(localized: "Connection needed to tell your groups you are leaving.", bundle: AppLanguage.bundle))
                return
            }
            let me = GroupMessenger.Identity(id: id, pubkeyHex: pub, privkey: sk, store: account.store)
            for g in groups.groups {
                await GroupMessenger.notifyLeft(groupId: g.id, members: g.members, me: me, relays: RelayPool())
            }
            groups.eraseAll()
            account.store.eraseAll()
            do {
                try await account.open(withCode: Account.newRecoveryCode())
                // The channels' backup moves to the new key; the old code no longer reveals them (§9).
                if let newSk = account.privateKey() { await ChannelBackup.move(oldSk: sk, newSk: newSk) }
                account.showRegeneratedCode = true
            } catch {
                working = false
            }
        }
    }
}
