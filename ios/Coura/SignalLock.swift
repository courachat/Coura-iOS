import Foundation

// One libsignal operation at a time on this phone (encrypt, decrypt, group keys, session reset):
// each reads a session from the store, advances it and writes it back. Two at once on the same
// contact (a text and a photo notice sent together) both used the same message number, and the
// contact dropped the second one as a duplicate — a first message never read.
enum SignalLock {
    private static let lock = NSRecursiveLock()
    static func run<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }
}
