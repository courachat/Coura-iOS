import SwiftUI

@main
struct CouraApp: App {
    @StateObject private var accounts: Accounts

    init() {
        // Plain copies of sealed files left by the last run go first.
        FileTransfer.clearOpened()
        BackgroundCheck.register()
        // UI tests start from a phone with no account.
        if ProcessInfo.processInfo.arguments.contains("-uitestReset") {
            for key in ["coura.privkey", "coura.pubkey", "coura.id", "coura.recovery"] { Keychain.delete(key) }
            FileKeyValueStore().eraseAll()
            for key in ["coura.displayName", "coura.theme", "coura.airplane", "coura.fontSize", "coura.language"] + PrivacyPrefs.allKeys + AppLock.allDefaultsKeys + RelaySettings.allKeys + ServerList.files.keys + ServerList.calls.keys {
                UserDefaults.standard.removeObject(forKey: key)
            }
            // Everything else COURA kept (disguise mode, drafts, group states…): a test before must not
            // leave this one on its notepad cover.
            for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("coura.") {
                UserDefaults.standard.removeObject(forKey: key)
            }
            AppLock.eraseSecrets()
            let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            for file in ["chats.json", "groups.json", "chatlock.json", "blocked.json", "drafts.json"] {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(file))
            }
            // A second account left by a test before goes too.
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("vault"))
        }
        _accounts = StateObject(wrappedValue: Accounts.shared)
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                // Every account's session runs all the time (Android: each account stays connected);
                // only the one on screen has screens.
                ForEach(accounts.all) { s in
                    Color.clear.frame(width: 0, height: 0).modifier(SessionRunner())
                        .environmentObject(s.account).environmentObject(s.chats).environmentObject(s.groups).environmentObject(s.settings)
                }
                ShownAccount(session: accounts.shown).id(accounts.shown.id)
                // Screenshots, recordings and the app switcher never show COURA (Android FLAG_SECURE).
                SecureWindowAnchor().frame(width: 0, height: 0)
            }
        }
    }
}

// The account on screen: its stores for every screen, its settings for every @AppStorage.
private struct ShownAccount: View {
    @ObservedObject var session: AccountSession
    @ObservedObject private var settings: AppSettings
    init(session: AccountSession) {
        _session = ObservedObject(wrappedValue: session)
        _settings = ObservedObject(wrappedValue: session.settings)
    }
    var body: some View {
        ContentView().environmentObject(session.account).environmentObject(session.chats).environmentObject(settings).environmentObject(session.groups)
            .defaultAppStorage(session.space.defaults)
            .overlay { ToastHost() }
            .modifier(ScreenCovers())
            .preferredColorScheme(settings.colorScheme)
            .environment(\.locale, AppLanguage.locale(settings.language))
            .environment(\.layoutDirection, AppLanguage.isRightToLeft(settings.language) ? .rightToLeft : .leftToRight)
    }
}
