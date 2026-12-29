import SwiftUI
import LocalAuthentication
import CryptoKit

// App lock, as Android's CouraPinLock + LockScreen: either the phone's own method (Face ID, Touch ID
// or the iPhone code) or COURA's passcode (4 to 12 digits, salted SHA-256, never in clear), the
// delay before locking again, an anti brute-force delay, and the self-destruct code that destroys
// every COURA account on this phone when typed at the lock screen.
@MainActor
final class AppLock: ObservableObject {
    static let shared = AppLock()
    static let minLength = 4, maxLength = 12
    private enum K {
        static let enabled = "coura.lock.enabled", delay = "coura.lock.delay"
        static let pin = "coura.lock.pin", destruct = "coura.lock.destruct"       // Keychain: "salt hex:hash hex"
        static let attempts = "coura.lock.attempts", lastFail = "coura.lock.lastFail"
    }
    nonisolated static var allDefaultsKeys: [String] { [K.enabled, K.delay, K.attempts, K.lastFail] }
    nonisolated static func eraseSecrets() { Keychain.delete(K.pin); Keychain.delete(K.destruct) }

    @Published var locked = false
    @Published private(set) var enabled = UserDefaults.standard.bool(forKey: K.enabled)
    @Published private(set) var hasPin = Keychain.string(K.pin)?.isEmpty == false
    @Published private(set) var hasDestruct = Keychain.string(K.destruct)?.isEmpty == false
    private var backgroundedAt: Date?

    private init() { locked = enabled }

    var delay: Int {
        get { UserDefaults.standard.integer(forKey: K.delay) }
        set { UserDefaults.standard.set(newValue, forKey: K.delay); objectWillChange.send() }
    }

    func setEnabled(_ on: Bool) { enabled = on; UserDefaults.standard.set(on, forKey: K.enabled) }

    // Going to the background, then back: locked again once the chosen delay has passed.
    func didEnterBackground() { backgroundedAt = Date() }
    func willEnterForeground() {
        guard let at = backgroundedAt else { return }
        backgroundedAt = nil
        if enabled && Date().timeIntervalSince(at) >= Double(delay) { locked = true }
    }

    // Face ID, Touch ID or the iPhone code are set up.
    // The UI tests cannot type the simulator's passcode: they take the COURA code path.
    nonisolated static var hasDeviceSecurity: Bool {
        !ProcessInfo.processInfo.arguments.contains("-uitestReset") && LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    static func authenticate(reason: String) async -> Bool {
        (try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }

    // Codes.
    private static func hash(_ pin: String, salt: Data) -> String {
        var h = SHA256()
        h.update(data: salt)
        h.update(data: Data(pin.utf8))
        return Data(h.finalize()).hex
    }
    private static func store(_ pin: String, key: String) {
        var salt = Data(count: 16)
        _ = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        Keychain.setString(salt.hex + ":" + hash(pin, salt: salt), for: key)
    }
    private static func matches(_ pin: String, key: String) -> Bool {
        guard let stored = Keychain.string(key) else { return false }
        let parts = stored.split(separator: ":")
        guard parts.count == 2, let salt = Data(hex: String(parts[0])) else { return false }
        return hash(pin, salt: salt) == parts[1]
    }

    func savePin(_ pin: String) { Self.store(pin, key: K.pin); hasPin = true }
    func clearPin() { Keychain.delete(K.pin); hasPin = false }
    func checkPin(_ pin: String) -> Bool { Self.matches(pin, key: K.pin) }
    func saveDestruct(_ pin: String) { Self.store(pin, key: K.destruct); hasDestruct = true }
    func clearDestruct() { Keychain.delete(K.destruct); hasDestruct = false }
    func checkDestruct(_ pin: String) -> Bool { hasDestruct && Self.matches(pin, key: K.destruct) }

    // Progressive delay between attempts (a 4-digit code has only 10,000 combinations); data is
    // never wiped automatically.
    func recordFailure() {
        let d = UserDefaults.standard
        d.set(d.integer(forKey: K.attempts) + 1, forKey: K.attempts)
        d.set(TrustedClock.now, forKey: K.lastFail)
    }
    func resetAttempts() { UserDefaults.standard.set(0, forKey: K.attempts) }
    var lockoutRemaining: Int {
        let d = UserDefaults.standard
        let n = d.integer(forKey: K.attempts)
        let seconds = n >= 10 ? 900 : n >= 7 ? 300 : n >= 5 ? 120 : n >= 3 ? 60 : 0
        guard seconds > 0 else { return 0 }
        let elapsed = Int(TrustedClock.now - d.double(forKey: K.lastFail))
        return max(0, seconds - elapsed)
    }
}

// Everything COURA keeps on this phone, gone (self-destruct code; Android executeSelfDestruct).
@MainActor
func wipeEverything(account: Account, chats: ChatStore, groups: GroupStore) {
    // That account only, in its own space; the other account on this phone stays as it is.
    let space = account.space
    space.run { wipeAccount(account: account, chats: chats, groups: groups) }
    let others = Accounts.shared.ids.filter { $0 != space.id }
    // The app lock is the phone's: it goes with the last account.
    if others.isEmpty {
        AppLock.eraseSecrets()
        for key in AppLock.allDefaultsKeys { UserDefaults.standard.removeObject(forKey: key) }
        AppLock.shared.setEnabled(false)
        AppLock.shared.locked = false
    }
    Accounts.shared.removed(space.id)
}

// Every account of this phone (the destruction code, "Destroy all accounts").
@MainActor
func wipeAllAccounts() {
    for id in Accounts.shared.ids {
        let s = Accounts.shared.session(id)
        wipeEverything(account: s.account, chats: s.chats, groups: s.groups)
    }
}

@MainActor
private func wipeAccount(account: Account, chats: ChatStore, groups: GroupStore) {
    Notifier.shared.removeAccount(account.space.id)
    account.store.eraseAll()
    FileTransfer.clearOpened()
    try? FileManager.default.removeItem(at: account.space.dir.appendingPathComponent("media"))
    Sealed.forget(account.space)
    account.erase()
    chats.eraseAll()
    groups.eraseAll()
    ChatLock.shared.eraseAll()
    BlockList.shared.eraseAll()
    CallLog.shared.reset()
    CallLinks.shared.reset()
    LinkEngine.shared.reset()
    PollStore.shared.reset()
    Drafts.shared.reset()
    ChannelStore.shared.reset()
    ChannelSocialStore.shared.reset()
    ProfilePhotos.shared.reset()
    LinkProfile.reset()
    let d = account.space.defaults
    for key in PrivacyPrefs.allKeys + RelaySettings.allKeys + ServerList.files.keys + ServerList.calls.keys { d.removeObject(forKey: key) }
    // Whatever else this account kept in its settings, never the phone's own ones.
    let phone = ["coura.lock.", "coura.deviceId", "coura.vault.", "coura.airplane", "coura.tor."]
    for k in d.dictionaryRepresentation().keys where k.hasPrefix("coura.") && !phone.contains(where: { k.hasPrefix($0) }) { d.removeObject(forKey: k) }
}

// The dot row grows with what is typed (no fixed length to show).
private struct PinDots: View {
    let count: Int
    let error: Bool
    var body: some View {
        HStack(spacing: 10) {
            ForEach(0..<count, id: \.self) { _ in Circle().fill(error ? Palette.danger : Palette.accentBlue).frame(width: 12, height: 12) }
        }
        .frame(height: 12)
    }
}

// The keypad, shared by setting and entering the code; ✓ bottom left once long enough.
private struct PinKeypad: View {
    let onDigit: (Character) -> Void
    let onBackspace: () -> Void
    let onConfirm: () -> Void
    let confirmEnabled: Bool
    var body: some View {
        VStack(spacing: 16) {
            ForEach([["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"]], id: \.self) { row in
                HStack(spacing: 28) { ForEach(row, id: \.self) { key($0) } }
            }
            HStack(spacing: 28) {
                Button(action: onConfirm) {
                    ZStack {
                        if confirmEnabled {
                            Circle().fill(Palette.accentBlue).frame(width: 44, height: 44)
                            Image(systemName: "checkmark").font(.system(size: 20, weight: .bold)).foregroundStyle(.white)
                        } else {
                            Image(systemName: "checkmark").font(.system(size: 22, weight: .bold)).foregroundStyle(Palette.textWhite.opacity(0.15))
                        }
                    }
                    .frame(width: 64, height: 64)
                }
                .disabled(!confirmEnabled)
                .accessibilityIdentifier("pinConfirm")
                key("0")
                Button(action: onBackspace) {
                    Text("⌫").font(.system(size: 22)).foregroundStyle(Palette.textWhite.opacity(0.7)).frame(width: 64, height: 64)
                }
            }
        }
    }
    private func key(_ d: String) -> some View {
        Button { onDigit(Character(d)) } label: {
            Text(d).font(roboto(24, .medium)).foregroundStyle(Palette.textWhite)
                .frame(width: 64, height: 64).background(Circle().fill(Color.white.opacity(0.06)))
        }
        .accessibilityIdentifier("pin-" + d)
    }
}

// Sets a code in two steps (enter, confirm), starting over if they differ; refused if it is the
// other code (the lock screen must tell them apart).
struct PinSetupView: View {
    var isDestruct = false
    // Why the code is asked here (Android contextSubtitle), e.g. before the disguise.
    var subtitle: LocalizedStringKey? = nil
    let onDone: () -> Void
    let onCancel: () -> Void
    @ObservedObject private var lock = AppLock.shared
    @State private var first: String?
    @State private var input = ""
    @State private var mismatch = false
    @State private var collision = false

    var body: some View {
        VStack(spacing: 0) {
            Image("coura_lock").renderingMode(.template).resizable().frame(width: 48, height: 48).foregroundStyle(Palette.accentBlue)
            (first == nil ? Text("Choose a code") : Text("Confirm your code")).font(roboto(18, .bold)).foregroundStyle(Palette.textWhite).padding(.top, 16)
            if first == nil, let subtitle {
                Text(subtitle).font(roboto(13)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center).padding(.horizontal, 32).padding(.top, 6)
            }
            if first == nil { Text("4 to 12 digits").font(roboto(13)).foregroundStyle(Palette.textMuted).padding(.top, 6) }
            if mismatch { Text("The two codes don't match — start again").font(roboto(13)).foregroundStyle(Palette.danger).padding(.top, 6) }
            if collision { Text("This code must be different from your other code").font(roboto(13)).foregroundStyle(Palette.danger).padding(.top, 6) }
            PinDots(count: input.count, error: mismatch || collision).padding(.top, 24)
            PinKeypad(onDigit: { d in
                guard input.count < AppLock.maxLength else { return }
                mismatch = false; collision = false; input.append(d)
            }, onBackspace: { if !input.isEmpty { input.removeLast() } }, onConfirm: confirm,
               confirmEnabled: input.count >= AppLock.minLength)
            .padding(.top, 36)
            Button(action: onCancel) { Text("Cancel").font(roboto(14)).foregroundStyle(Palette.textMuted).padding(8) }
                .padding(.top, 16)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.bgDark.ignoresSafeArea())
    }

    private func confirm() {
        guard input.count >= AppLock.minLength else { return }
        if first == nil {
            if isDestruct ? lock.checkPin(input) : lock.checkDestruct(input) { collision = true; input = ""; return }
            first = input; input = ""
        } else if input == first {
            if isDestruct { lock.saveDestruct(input) } else { lock.savePin(input) }
            onDone()
        } else {
            mismatch = true; first = nil; input = ""
        }
    }
}

// Enters the COURA code: to unlock (checkDestruct only there), or to confirm a settings change.
struct PinEntryView: View {
    let onUnlocked: () -> Void
    var onCancel: (() -> Void)? = nil
    var checkDestruct = false
    var onDestruct: () -> Void = {}
    @ObservedObject private var lock = AppLock.shared
    @State private var input = ""
    @State private var wrong = false
    @State private var lockout = 0
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            Image("coura_lock").renderingMode(.template).resizable().frame(width: 48, height: 48).foregroundStyle(Palette.accentBlue)
            Text("COURA locked").font(roboto(18, .bold)).foregroundStyle(Palette.textWhite).padding(.top, 16)
            if lockout > 0 {
                let time = lockout >= 60 ? String(localized: "\(lockout / 60) min \(lockout % 60)s", bundle: AppLanguage.bundle)
                                         : String(localized: "\(lockout)s", bundle: AppLanguage.bundle)
                Text("Too many wrong attempts — try again in \(time)").font(roboto(14)).foregroundStyle(Palette.danger)
                    .multilineTextAlignment(.center).padding(.top, 4)
            } else {
                Text("Enter your code").font(roboto(14)).foregroundStyle(Palette.textMuted).padding(.top, 4)
                if wrong { Text("Wrong code").font(roboto(13)).foregroundStyle(Palette.danger).padding(.top, 6) }
            }
            PinDots(count: input.count, error: wrong).padding(.top, 24)
            if lockout == 0 {
                PinKeypad(onDigit: { d in
                    guard lockout == 0, input.count < AppLock.maxLength else { return }
                    wrong = false; input.append(d)
                }, onBackspace: { if !input.isEmpty { input.removeLast() } }, onConfirm: submit,
                   confirmEnabled: input.count >= AppLock.minLength)
                .padding(.top, 36)
            }
            if let onCancel {
                Button(action: onCancel) { Text("Cancel").font(roboto(14)).foregroundStyle(Palette.textMuted).padding(8) }
                    .padding(.top, 16)
            }
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.bgDark.ignoresSafeArea())
        .onAppear { lockout = lock.lockoutRemaining }
        .onReceive(timer) { _ in if lockout > 0 { lockout = lock.lockoutRemaining } }
    }

    private func submit() {
        guard lockout == 0, input.count >= AppLock.minLength else { return }
        if lock.checkPin(input) {
            lock.resetAttempts(); onUnlocked()
        } else if checkDestruct && lock.checkDestruct(input) {
            // Recognized: destroyed at once, nothing on screen tells it happened.
            onDestruct()
        } else {
            lock.recordFailure(); lockout = lock.lockoutRemaining; wrong = true; input = ""
        }
    }
}

// The lock screen shown over everything while COURA is locked.
struct LockScreenView: View {
    @EnvironmentObject var account: Account
    @EnvironmentObject var chats: ChatStore
    @EnvironmentObject var groups: GroupStore
    @ObservedObject private var lock = AppLock.shared
    @State private var error: String?

    var body: some View {
        if lock.hasPin {
            PinEntryView(onUnlocked: { lock.locked = false }, checkDestruct: true,
                         onDestruct: { wipeAllAccounts() })
        } else {
            VStack(spacing: 0) {
                Image("coura_lock").renderingMode(.template).resizable().frame(width: 56, height: 56).foregroundStyle(Palette.accentBlue)
                Text("COURA locked").font(roboto(20, .bold)).foregroundStyle(Palette.textWhite).padding(.top, 20)
                Text("Use your device's unlock method to continue.").font(roboto(14)).foregroundStyle(Palette.textMuted)
                    .multilineTextAlignment(.center).lineSpacing(4).padding(.top, 8)
                if let error { Text(LocalizedStringKey(error)).font(roboto(13)).foregroundStyle(Palette.danger).padding(.top, 12) }
                Button(action: unlock) {
                    Text("Unlock").font(roboto(15, .bold)).foregroundStyle(.white)
                        .frame(maxWidth: .infinity).frame(height: 48)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Palette.accentBlue))
                }
                .padding(.horizontal, 36).padding(.top, 28)
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.bgDark.ignoresSafeArea())
            .task { unlock() }
        }
    }

    private func unlock() {
        error = nil
        Task {
            if await AppLock.authenticate(reason: String(localized: "Authenticate to continue", bundle: AppLanguage.bundle)) {
                lock.locked = false
            } else {
                error = "Authentication failed, try again."
            }
        }
    }
}

// Settings → Privacy → App lock (Android LockSettingsScreen).
struct AppLockSettingsView: View {
    @ObservedObject private var lock = AppLock.shared
    @Environment(\.colorScheme) private var scheme
    private enum Flow: Identifiable { case setup, verifyEnable, verifyDisable, toSystem, changeVerify, changeSetup, destructSetup, destructVerify, destructChange
        var id: Self { self } }
    @State private var flow: Flow?
    @State private var showDestructInfo = false
    @State private var modeMenu = false
    @State private var delayMenu = false
    private let delays: [(Int, String)] = [(0, "Immediately"), (30, "30 seconds"), (60, "1 minute"), (300, "5 minutes"), (1800, "30 minutes")]

    var body: some View {
        let hasSecurity = AppLock.hasDeviceSecurity
        VStack(spacing: 0) {
            SubPageHeader(title: "App lock")
            ScrollView {
                VStack(spacing: 0) {
                    VStack(spacing: 20) {
                        Image("coura_lock").renderingMode(.template).resizable().frame(width: 40, height: 40).foregroundStyle(Palette.accentBlue)
                            .frame(width: 80, height: 80).background(Circle().fill(Palette.accentBlue.opacity(0.15)))
                        Text(lock.hasPin ? "You'll need the COURA passcode you set to unlock the app when you leave it or switch between apps."
                                         : "You'll need your iPhone's unlock method to unlock COURA when you leave the app or switch between apps.")
                            .font(roboto(15)).foregroundStyle(Palette.textWhite.opacity(0.65)).multilineTextAlignment(.center).lineSpacing(5)
                    }
                    .padding(.horizontal, 24).padding(.vertical, 32)
                    VStack(spacing: 0) {
                        HStack {
                            (lock.enabled ? Text("Screen lock on") : Text("Turn on screen lock")).font(roboto(20)).foregroundStyle(Palette.textWhite)
                            Spacer()
                            CouraSwitch(isOn: Binding(get: { lock.enabled }, set: toggle))
                                .accessibilityIdentifier("lockSwitch")
                        }
                        .padding(16)
                        if lock.enabled && hasSecurity {
                            divider
                            menuRow(title: "Lock mode", value: lock.hasPin ? "Passcode" : "System", open: $modeMenu)
                        }
                        if lock.enabled {
                            divider
                            menuRow(title: "Lock after", value: delays.first { $0.0 == lock.delay }?.1 ?? "Immediately", open: $delayMenu)
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 14).fill(Palette.surfaceBg))
                    .padding(.horizontal, 8)
                    if lock.hasPin {
                        Button { flow = .changeVerify } label: {
                            Text("Change passcode").font(roboto(17)).foregroundStyle(Palette.accentBlue)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 24).padding(.vertical, 16)
                        }
                    }
                    if lock.enabled && lock.hasPin {
                        Text("SELF-DESTRUCT CODE").font(roboto(14, .semibold)).kerning(0.5).foregroundStyle(Palette.textMuted)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.vertical, 8).padding(.top, 24)
                        VStack(spacing: 0) {
                            HStack(spacing: 6) {
                                Text("Enable self-destruct").font(roboto(17)).foregroundStyle(Palette.textWhite)
                                Button { showDestructInfo = true } label: {
                                    Image("mo_info").renderingMode(.template).resizable().frame(width: 18, height: 18).foregroundStyle(Palette.accentBlue)
                                }
                                Spacer()
                                CouraSwitch(isOn: Binding(get: { lock.hasDestruct }, set: { on in
                                    // Turning it off never weakens the real lock: no code asked.
                                    if on { flow = .destructSetup } else { lock.clearDestruct() }
                                }))
                            }
                            .padding(16)
                            if lock.hasDestruct {
                                divider
                                Button { flow = .destructVerify } label: {
                                    Text("Change self-destruct code").font(roboto(17)).foregroundStyle(Palette.accentBlue)
                                        .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                                }
                            }
                        }
                        .background(RoundedRectangle(cornerRadius: 14).fill(Palette.surfaceBg))
                        .padding(.horizontal, 8)
                    }
                }
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .overlay {
            if modeMenu {
                DropdownMenuView(items: [("system", "System"), ("passcode", "Passcode")], top: 300, onClose: { modeMenu = false }) { id in
                    modeMenu = false
                    // Leaving the passcode needs it, and deletes it; choosing it sets one.
                    if id == "system", lock.hasPin { flow = .toSystem }
                    if id == "passcode", !lock.hasPin { flow = .setup }
                }
            }
            if delayMenu {
                DropdownMenuView(items: delays.map { ("\($0.0)", $0.1) }, top: 360, onClose: { delayMenu = false }) { id in
                    delayMenu = false
                    lock.delay = Int(id) ?? 0
                }
            }
            if showDestructInfo {
                MaterialAlert(title: "Enable self-destruct", confirm: "OK", confirmColor: Palette.accentBlue, dismiss: nil,
                              background: Palette.dialogBg, onDismiss: { showDestructInfo = false }, onConfirm: { showDestructInfo = false }) {
                    Text("Set a second code, different from your unlock code. Typing it at the lock screen instead destroys every COURA account on this device immediately — no confirmation, nothing different on screen. Only available in Passcode mode.")
                        .font(roboto(14)).foregroundStyle(Palette.textWhite.opacity(0.85)).lineSpacing(4)
                }
            }
        }
        .fullScreenCover(item: $flow) { f in
            switch f {
            case .setup: PinSetupView(onDone: { lock.setEnabled(true); flow = nil }, onCancel: { flow = nil })
            case .verifyEnable: PinEntryView(onUnlocked: { lock.setEnabled(true); flow = nil }, onCancel: { flow = nil })
            // Off never deletes the code: it still guards Backup and recovery.
            case .verifyDisable: PinEntryView(onUnlocked: { lock.setEnabled(false); flow = nil }, onCancel: { flow = nil })
            case .toSystem: PinEntryView(onUnlocked: { lock.clearPin(); lock.clearDestruct(); flow = nil }, onCancel: { flow = nil })
            case .changeVerify: PinEntryView(onUnlocked: { flow = .changeSetup }, onCancel: { flow = nil })
            case .changeSetup: PinSetupView(onDone: { flow = nil }, onCancel: { flow = nil })
            case .destructSetup: PinSetupView(isDestruct: true, onDone: { flow = nil }, onCancel: { flow = nil })
            case .destructVerify: PinEntryView(onUnlocked: { flow = .destructChange }, onCancel: { flow = nil })
            case .destructChange: PinSetupView(isDestruct: true, onDone: { flow = nil }, onCancel: { flow = nil })
            }
        }
    }

    private var divider: some View { Rectangle().fill(Palette.border.opacity(0.15)).frame(height: 1).padding(.horizontal, 16) }

    private func menuRow(title: String, value: String, open: Binding<Bool>) -> some View {
        HStack {
            Text(LocalizedStringKey(title)).font(roboto(17)).foregroundStyle(Palette.textWhite)
            Spacer()
            Text(LocalizedStringKey(value)).font(roboto(15)).foregroundStyle(Palette.textMuted)
            Image(systemName: "chevron.down").font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.textMuted)
        }
        .padding(16).contentShape(Rectangle())
        .onTapGesture { open.wrappedValue = true }
    }

    // The code gates on and off when there is one; otherwise the phone's own method; with neither,
    // turning it on first sets a code.
    private func toggle(_ on: Bool) {
        if lock.hasPin { flow = on ? .verifyEnable : .verifyDisable; return }
        if AppLock.hasDeviceSecurity {
            Task {
                let reason = on ? String(localized: "Authenticate to turn on the lock", bundle: AppLanguage.bundle)
                                : String(localized: "Authenticate to turn off the lock", bundle: AppLanguage.bundle)
                if await AppLock.authenticate(reason: reason) { lock.setEnabled(on) }
            }
        } else if on {
            flow = .setup
        }
    }
}
