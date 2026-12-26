import SwiftUI

@main
struct CouraApp: App {
    @StateObject private var account = Account()

    init() {
        // UI tests start from a phone with no account.
        if ProcessInfo.processInfo.arguments.contains("-uitestReset") {
            for key in ["coura.privkey", "coura.pubkey", "coura.id", "coura.recovery"] { Keychain.delete(key) }
            FileKeyValueStore().eraseAll()
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(account)
        }
    }
}
