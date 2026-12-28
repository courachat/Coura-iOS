import Foundation

// The contact's identity key pinned on this phone (Android SignalSessionManager.pinPeerIdentity),
// taken from the session itself after each new setup, never from a bundle off the network. A
// pinned key replaced by a different one means the security code changed (reinstall, recovered
// account, or someone else answering under the ID): a lasting line in the conversation says so,
// nothing to accept, never a notification.
enum SafetyPin {
    private static func key(_ peer: String) -> String { "coura.signalIdentity." + peer }
    private static let lock = NSLock()
    // By account: each one adds its own lines.
    nonisolated(unsafe) private static var changed: [String: [String]] = [:]

    // After a session setup (a prekey message out or in).
    static func check(_ peer: String, store: FileKeyValueStore) {
        guard let now = (try? couraLsPeerIdentity(store: store, ns: Publisher.ns, peer: peer)) ?? nil else { return }
        let b64 = now.base64EncodedString()
        let before = AccountSpace.current.defaults.string(forKey: key(peer))
        guard before != b64 else { return }
        AccountSpace.current.defaults.set(b64, forKey: key(peer))
        if before != nil {
            let sid = AccountSpace.current.id
            lock.lock(); changed[sid, default: []].append(peer); lock.unlock()
            clog("SIGNAL", "identity key of a contact changed")
        }
    }

    // The contacts whose security code changed since the last call (ContentView adds the line).
    static func takeChanged() -> [String] {
        lock.lock(); defer { lock.unlock() }
        let sid = AccountSpace.current.id
        let out = changed[sid] ?? []; changed[sid] = nil
        return out
    }
}
