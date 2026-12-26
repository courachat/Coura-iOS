import SwiftUI

@main
struct CouraApp: App {
    @StateObject private var account = Account()
    @StateObject private var chats = ChatStore()

    init() {
        // UI tests start from a phone with no account.
        if ProcessInfo.processInfo.arguments.contains("-uitestReset") {
            for key in ["coura.privkey", "coura.pubkey", "coura.id", "coura.recovery"] { Keychain.delete(key) }
            FileKeyValueStore().eraseAll()
            try? FileManager.default.removeItem(at: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("chats.json"))
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(account).environmentObject(chats)
        }
    }
}
