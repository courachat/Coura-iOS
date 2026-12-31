import SwiftUI

// First launch, as Android's onboarding: the welcome screen (FirstLaunchScreen), "Your identity"
// (IdentityScreen) with the ID and the recovery code, the recovery code input (RecoveryInputModal)
// and the optional name (DisplayNamePrompt).

// This phone's own id, kept across a destruction: a recovery spares the phone it is done on
// (Android getOrCreateDeviceId).
enum DeviceId {
    static var current: String {
        if let id = UserDefaults.standard.string(forKey: "coura.deviceId") { return id }
        let id = UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: "coura.deviceId")
        return id
    }
}

struct WelcomeView: View {
    @EnvironmentObject var account: Account
    let onNewUser: (String) -> Void
    @State private var showRecovery = false

    var body: some View {
        VStack(spacing: 0) {
            if let logo = UIImage(named: "coura_logo.webp") {
                Image(uiImage: logo).resizable().scaledToFit().frame(width: 140, height: 140).padding(.bottom, 4).offset(y: 20)
            }
            Text("Welcome to COURA").font(roboto(26, .bold)).foregroundStyle(Palette.textWhite)
                .multilineTextAlignment(.center).padding(.bottom, 8)
            Text("End-to-end encrypted messaging.\nNo personal data required.").font(roboto(14)).foregroundStyle(Palette.textMuted)
                .multilineTextAlignment(.center).lineSpacing(5).padding(.bottom, 24)
            GeometryReader { geo in
                VStack(spacing: 16) {
                    Button { onNewUser(Account.newRecoveryCode()) } label: {
                        Text("New user").font(roboto(15, .bold)).foregroundStyle(.white)
                            .frame(width: geo.size.width * 0.9, height: 52)
                            .background(RoundedRectangle(cornerRadius: 14).fill(Palette.appAccent))
                    }
                    .accessibilityIdentifier("newUser")
                    Button { showRecovery = true } label: {
                        Text("I already have an account").font(roboto(15, .bold)).foregroundStyle(Palette.textWhite)
                            .frame(width: geo.size.width * 0.9, height: 52)
                            .background(RoundedRectangle(cornerRadius: 14).fill(Palette.surfaceBg2))
                    }
                    .accessibilityIdentifier("haveAccount")
                }
                .frame(maxWidth: .infinity)
            }
            .frame(height: 120)
        }
        .padding(.horizontal, 24).padding(.vertical, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.bgDark.ignoresSafeArea())
        .overlay {
            if showRecovery { RecoveryInputView(onCancel: { showRecovery = false }) }
        }
        .animation(.easeOut(duration: 0.1), value: showRecovery)
    }
}

// "Your identity": the ID (copy, share), the recovery code (copy) and "I've copied my code". The
// ID shows a spinner while it is derived.
struct IdentityView: View {
    let id: String?
    let code: String?
    var isRegeneration = false
    let onConfirm: () -> Void
    @State private var shareId = false

    var body: some View {
        ZStack {
            Color.black.opacity(0.8).ignoresSafeArea()
            GeometryReader { geo in
                ScrollView {
                    VStack(spacing: 0) {
                        (isRegeneration ? Text("✅ New ID") : Text("Your identity")).font(roboto(18, .bold)).foregroundStyle(Palette.textWhite)
                        caption("YOUR ID").padding(.top, 20)
                        ZStack {
                            if let id {
                                Text(id).font(mono(20, .semibold)).kerning(3).foregroundStyle(Palette.teal)
                                    .accessibilityIdentifier("couraId")
                            } else {
                                ProgressView().tint(Palette.accentBlue)
                            }
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 15).padding(.horizontal, 14)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Palette.surfaceBg))
                        .padding(.top, 8)
                        Text("Share it to receive messages").font(roboto(12)).foregroundStyle(Palette.textMuted).padding(.top, 6)
                        HStack(spacing: 10) {
                            secondary("Copy") { UIPasteboard.general.string = id }
                            secondary("Share") { shareId = true }
                        }
                        .disabled(id == nil)
                        .padding(.top, 8)
                        caption("Your recovery code").padding(.top, 22)
                        ZStack {
                            if let code {
                                Text(code).font(mono(13)).kerning(1).lineSpacing(9).foregroundStyle(Palette.textWhite)
                                    .multilineTextAlignment(.center).frame(maxWidth: .infinity)
                                    .accessibilityIdentifier("recoveryCode")
                            } else {
                                ProgressView().tint(Palette.accentBlue)
                            }
                        }
                        .padding(16).frame(maxWidth: .infinity)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Palette.surfaceBg))
                        .padding(.top, 8)
                        Text(isRegeneration ? "Copy this code and keep it somewhere safe. Without it, you won't be able to recover this account."
                                            : "Copy this code and keep it somewhere safe. Without it, you won't be able to recover your account.")
                            .font(roboto(13)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center).lineSpacing(4).padding(.top, 6)
                        secondary("📋 Copy code") {
                            UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: code ?? ""]],
                                                          options: [.expirationDate: Date().addingTimeInterval(120), .localOnly: true])
                        }
                        .disabled(code == nil)
                        .padding(.top, 8)
                        Button(action: onConfirm) {
                            Text("I've copied my code").font(roboto(14, .bold)).foregroundStyle(.white)
                                .frame(maxWidth: .infinity).frame(height: 48)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Palette.appAccent.opacity(id != nil && code != nil ? 1 : 0.4)))
                        }
                        .disabled(id == nil || code == nil)
                        .accessibilityIdentifier("savedCode")
                        .padding(.top, 18)
                    }
                    .padding(.horizontal, 20).padding(.vertical, 24)
                    .background(RoundedRectangle(cornerRadius: 20).fill(Palette.bgDark2))
                    .frame(width: geo.size.width * 0.9)
                    .frame(maxWidth: .infinity, minHeight: geo.size.height)
                }
            }
        }
        .sheet(isPresented: $shareId) {
            ActivityView(items: [String(localized: "My COURA ID: \(id ?? "")", bundle: AppLanguage.bundle)]).presentationDetents([.medium])
        }
    }

    private func caption(_ text: String) -> some View {
        Text(LocalizedStringKey(text)).font(roboto(11)).kerning(1.5).foregroundStyle(Palette.textMuted)
    }

    private func secondary(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(LocalizedStringKey(title)).font(roboto(13, .semibold)).foregroundStyle(Palette.textWhite)
                .frame(maxWidth: .infinity).frame(height: 40)
                .background(RoundedRectangle(cornerRadius: 10).fill(Palette.surfaceBg2))
        }
    }
}

// "Recover your account": the 48-character code, formatted as it is typed.
struct RecoveryInputView: View {
    let onCancel: () -> Void
    @EnvironmentObject var account: Account
    @State private var code = ""
    @State private var error: String?
    @State private var submitting = false
    @FocusState private var focused: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            Color.black.opacity(0.8).ignoresSafeArea().onTapGesture { if !submitting { onCancel() } }
            GeometryReader { geo in
                VStack(spacing: 0) {
                    Text("Recover your account").font(roboto(18, .bold)).foregroundStyle(Palette.textWhite)
                    Text("Enter your 48-character recovery code, exactly as you wrote it down when you created your account.")
                        .font(roboto(13)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center).lineSpacing(4).padding(.top, 14)
                    ZStack(alignment: .topLeading) {
                        if code.isEmpty {
                            Text("A3K9-MX2P-7BNQ-…").font(mono(15)).kerning(1).foregroundStyle(Palette.textMuted)
                        }
                        TextField("", text: $code, axis: .vertical)
                            .font(mono(15)).kerning(1).foregroundStyle(Palette.textWhite).tint(Palette.appAccent)
                            .lineLimit(1...3)
                            .textInputAutocapitalization(.characters).autocorrectionDisabled()
                            .focused($focused).disabled(submitting)
                            .onChange(of: code) { _, v in
                                let clean = String(v.uppercased().filter { $0.isLetter || $0.isNumber }.prefix(48))
                                let formatted = Account.format(clean)
                                if formatted != v { code = formatted }
                                error = nil
                            }
                            .accessibilityIdentifier("codeField")
                    }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 12).fill(scheme == .dark ? Palette.surfaceBg : .white))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(error != nil ? Palette.danger : focused ? Palette.appAccent : Palette.border,
                                                                        lineWidth: error != nil || focused ? 1.5 : 1))
                    .padding(.top, 18)
                    if let error {
                        Text(LocalizedStringKey(error)).font(roboto(12)).foregroundStyle(Palette.danger).multilineTextAlignment(.center).padding(.top, 8)
                    }
                    if submitting {
                        HStack(spacing: 12) {
                            ProgressView().tint(Palette.accentBlue)
                            Text("Recovering…").font(roboto(14)).foregroundStyle(Palette.textMuted)
                        }
                        .frame(height: 48).padding(.top, 18)
                    } else {
                        Button(action: recover) {
                            Text("Recover").font(roboto(14, .bold)).foregroundStyle(.white)
                                .frame(maxWidth: .infinity).frame(height: 48)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Palette.accentBlue))
                        }
                        .accessibilityIdentifier("restore")
                        .padding(.top, 18)
                    }
                    Button(action: onCancel) { Text("Cancel").font(roboto(13)).foregroundStyle(Palette.textMuted).padding(8) }
                        .disabled(submitting).padding(.top, 8)
                }
                .padding(.horizontal, 20).padding(.vertical, 24)
                .background(RoundedRectangle(cornerRadius: 20).fill(Palette.bgDark2))
                .frame(width: geo.size.width * 0.9)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { focused = true }
    }

    // The same keys as when the account was made (deterministic). Recovering takes the account
    // back: the phone that had it is destroyed, this one spared (Android: one device per account).
    private func recover() {
        guard Account.isComplete(code) else { error = "Invalid code — 48 characters required"; return }
        submitting = true
        let typed = code
        Task {
            do {
                // The next screen offers the conversation backup of this account.
                AccountSpace.current.defaults.set(true, forKey: "coura.backup.offer")
                // This device becomes the account's only one (the marker goes out at the next check).
                ActiveDevice.claim(AccountSpace.current.defaults)
                // Its channels come back from the relays (§9).
                ChannelBackup.markRestore(AccountSpace.current.defaults)
                GroupRecovery.markRestored()
                try await account.open(withCode: typed)
                // Once the main screen is in place (Android account_recovered).
                let rid = account.couraId ?? ""
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    Toast.shared.show(String(format: String(localized: "✅ Account recovered: %@", bundle: AppLanguage.bundle), rid))
                }
                Task.detached { _ = await RemoteWipeView.sendCommand(code: typed, excludeDevice: DeviceId.current) { _ in } }
            } catch {
                submitting = false
                self.error = "Invalid code — 48 characters required"
            }
        }
    }
}

// "How do you want to appear?": the name people added by invitation link see (optional).
struct DisplayNamePromptView: View {
    let onDone: () -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool
    private static let maxLength = 32

    var body: some View {
        let clean = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        ZStack {
            Palette.bgDark.ignoresSafeArea()
            Color.black.opacity(0.8).ignoresSafeArea()
            GeometryReader { geo in
                VStack(spacing: 0) {
                    Text("How do you want to appear?").font(roboto(18, .bold)).foregroundStyle(Palette.textWhite).multilineTextAlignment(.center)
                    Text("This name will be shown to people you add with an invitation link. You can change it anytime in My profile.")
                        .font(roboto(13)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center).lineSpacing(4).padding(.top, 10)
                    TextField("", text: $draft, prompt: Text("Your name or nickname").foregroundColor(Palette.textMuted.opacity(0.5)))
                        .font(roboto(15)).foregroundStyle(Palette.textWhite).multilineTextAlignment(.center).tint(Palette.textWhite)
                        .textInputAutocapitalization(.words).submitLabel(.done).focused($focused)
                        .onChange(of: draft) { _, v in if v.count > Self.maxLength { draft = String(v.prefix(Self.maxLength)) } }
                        .onSubmit { if !clean.isEmpty { save(clean) } }
                        .padding(.horizontal, 16).frame(height: 56)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Palette.surfaceBg))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(focused ? Palette.accentBlue : Palette.surfaceBg2, lineWidth: 1))
                        .padding(.top, 16)
                        .accessibilityIdentifier("displayNameField")
                    Text("\(draft.count)/\(Self.maxLength)").font(roboto(11)).foregroundStyle(Palette.textMuted.opacity(0.6))
                        .frame(maxWidth: .infinity, alignment: .trailing).padding(.top, 4)
                    Button { save(clean) } label: {
                        Text("Continue").font(roboto(14, .bold)).foregroundStyle(.white)
                            .frame(maxWidth: .infinity).frame(height: 48)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Palette.accentBlue.opacity(clean.isEmpty ? 0.4 : 1)))
                    }
                    .disabled(clean.isEmpty)
                    .padding(.top, 12)
                    Button(action: onDone) {
                        Text("Skip").font(roboto(13)).foregroundStyle(Palette.textMuted).frame(maxWidth: .infinity).frame(height: 40)
                    }
                    .accessibilityIdentifier("skipName")
                    .padding(.top, 6)
                }
                .padding(.horizontal, 20).padding(.vertical, 24)
                .background(RoundedRectangle(cornerRadius: 20).fill(Palette.bgDark2))
                .frame(width: geo.size.width * 0.9)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { try? await Task.sleep(nanoseconds: 150_000_000); focused = true }
    }

    // The one-time link identity's name, not "My ID" (Android MyLinkDisplayName).
    private func save(_ name: String) {
        AccountSpace.current.defaults.set(name, forKey: "coura.linkDisplayName")
        onDone()
    }
}
