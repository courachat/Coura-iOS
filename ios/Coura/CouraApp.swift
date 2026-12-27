import SwiftUI

@main
struct CouraApp: App {
    @StateObject private var account = Account()
    @StateObject private var chats = ChatStore()
    @StateObject private var settings = AppSettings.shared
    @StateObject private var groups = GroupStore()

    init() {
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
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(account).environmentObject(chats).environmentObject(settings).environmentObject(groups)
                .overlay { ToastHost() }
                .preferredColorScheme(settings.colorScheme)
                .environment(\.locale, AppLanguage.locale(settings.language))
                .environment(\.layoutDirection, AppLanguage.isRightToLeft(settings.language) ? .rightToLeft : .leftToRight)
        }
    }
}
