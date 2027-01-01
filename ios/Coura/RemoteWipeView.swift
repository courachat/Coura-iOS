import SwiftUI

// Settings → Privacy → Remote destruction (Android RemoteWipeScreen): the recovery code of the lost
// or stolen phone's account, a confirmation, then a "remote_wipe_command" that this account sends to
// itself; the phone destroys everything at its next connection.
struct RemoteWipeView: View {
    @State private var code = ""
    @State private var confirm = false
    @State private var sending = false
    @State private var result: String?
    @State private var resultIsError = false
    @State private var noActivity = false
    private let red = Color(hex: 0xef4444)

    var body: some View {
        VStack(spacing: 0) {
            SubPageHeader(title: "Remote destruction")
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Image("mi_warning_amber").renderingMode(.template).resizable().frame(width: 40, height: 40).foregroundStyle(red)
                        .frame(maxWidth: .infinity)
                    Text("Sends a destroy command to the account linked to a recovery code — useful if a device is lost or stolen. Destruction happens as soon as it next connects, with no way for it to refuse.")
                        .font(roboto(15)).foregroundStyle(Palette.textWhite.opacity(0.85)).lineSpacing(4).padding(.top, 16)
                    Text("⚠ If the target device has several COURA accounts, they will ALL be destroyed — not just the one linked to this code. The goal is to protect a whole lost or stolen device, not just one identity.")
                        .font(roboto(14)).foregroundStyle(red).lineSpacing(4).padding(.top, 10)
                    Text("This device, and any account already signed in on it, is never affected.")
                        .font(roboto(14)).foregroundStyle(Palette.textWhite.opacity(0.6)).lineSpacing(3).padding(.top, 10)
                    TextField("", text: $code, prompt: Text("A3K9-MX2P-7BNQ-…").foregroundColor(Palette.settingsSubText))
                        .font(roboto(15)).foregroundStyle(Palette.textWhite).tint(Palette.accentBlue)
                        .textInputAutocapitalization(.characters).autocorrectionDisabled()
                        .onChange(of: code) { _, v in
                            let clean = String(v.uppercased().filter { $0.isLetter || $0.isNumber }.prefix(48))
                            let formatted = Account.format(clean)
                            if formatted != v { code = formatted }
                            result = nil
                        }
                        .padding(.horizontal, 16).frame(height: 56)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Palette.border, lineWidth: 1))
                        .padding(.top, 24)
                        .accessibilityIdentifier("wipeCode")
                    Text("⚠ Make sure the code is correct — COURA can't confirm for certain that a code matches an existing account before sending.")
                        .font(roboto(13)).foregroundStyle(Palette.textMuted).lineSpacing(3).padding(.top, 8)
                    if let result {
                        Text(LocalizedStringKey(result)).font(roboto(13)).foregroundStyle(resultIsError ? red : Color(hex: 0x00a884)).padding(.top, 10)
                        if !resultIsError && noActivity {
                            Text("⚠ This key has never had any known activity on the relays — check that this code is the right one.")
                                .font(roboto(13)).foregroundStyle(Color(hex: 0xf59e0b)).lineSpacing(3).padding(.top, 6)
                        }
                    }
                    let ready = Account.isComplete(code) && !sending
                    Button { confirm = true } label: {
                        Group {
                            if sending { ProgressView().tint(.white) } else { Text("Send").font(roboto(15, .bold)) }
                        }
                        .foregroundStyle(ready || sending ? .white : Palette.textMuted)
                        .frame(maxWidth: .infinity).frame(height: 48)
                        .background(RoundedRectangle(cornerRadius: 12).fill(ready ? red : .clear))
                    }
                    .disabled(!ready)
                    .padding(.top, 24)
                }
                .padding(.horizontal, 20).padding(.vertical, 24)
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .overlay {
            if confirm {
                MaterialAlert(title: "Confirm destruction", confirm: "Confirm", confirmColor: red, background: Palette.dialogBg,
                              onDismiss: { confirm = false }, onConfirm: send) {
                    Text("This will permanently destroy all data of the account linked to this code as soon as it next connects — AND every other COURA account on that same device, if any.")
                        .font(roboto(14)).foregroundStyle(Palette.textWhite.opacity(0.85)).lineSpacing(4)
                }
            }
        }
    }

    private func send() {
        confirm = false
        sending = true
        result = nil
        noActivity = false
        let typed = code
        Task {
            let ok = await RemoteWipeView.sendCommand(code: typed) { noActivity = !$0 }
            sending = false
            resultIsError = !ok
            result = ok ? "✓ Command sent. Destruction will happen as soon as the target device next connects."
                        : "Sending failed — invalid code, or check your connection and try again."
            if ok { code = "" }
        }
    }

    // The account behind the code, sealed to itself (with its post-quantum layer), as Android
    // sendRemoteWipeCommand. Also tells whether that key was ever seen on the relays.
    // excludeDevice: the phone to spare (set only by an account recovery, never from this screen).
    static func sendCommand(code: String, excludeDevice: String? = nil, activity: @escaping (Bool) -> Void) async -> Bool {
        let formatted = await Account.format(code)
        guard let identity = try? await Task.detached(operation: { try couraDeriveIdentityFromRecoveryCode(code: formatted) }).value else {
            return false
        }
        // My relays plus every default one (Android wipeRelays): the lost phone may read others than
        // those chosen here now.
        let relays = RelayPool(relays: Array(NSOrderedSet(array: RelaySettings.active + RelayPool.defaultRelays)) as? [String] ?? RelayPool.defaultRelays)
        let seen = await relays.query(["authors": [identity.pubkeyHex], "limit": 1], timeout: 5)
        activity(!seen.isEmpty)
        var command: [String: Any] = ["type": "remote_wipe_command", "ts": Int64(TrustedClock.now * 1000)]
        if let excludeDevice { command["excludeDeviceId"] = excludeDevice }
        let content = jsonString(command)
        guard let kem = try? couraEnvelopeKemPublic(accountSk: identity.privkey),
              let wrap = try? Messenger.giftWrap(content, senderPrivkey: identity.privkey, senderPubkeyHex: identity.pubkeyHex,
                                                 recipientPubkeyHex: identity.pubkeyHex, recipientKem: kem) else { return false }
        return await relays.publish(Publisher.eventJson(wrap)) > 0
    }
}
