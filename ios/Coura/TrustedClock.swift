import Foundation

// The time COURA uses for everything it sends and compares (Android TrustedClock): the median of the
// times given by the relays and file servers this phone talks to (their HTTP "Date" header, free with
// each answer), carried forward by the phone's monotonic clock; the phone's own clock only until one
// answered. A wrong phone clock then no longer dates messages wrongly, expires them too early or
// too late, nor rejects good ones as stale. Shared by every account (it is the phone's).
final class TrustedClock: @unchecked Sendable {
    private static let lock = NSLock()
    // Per source (a host name): its time minus the monotonic clock (ms), and when it was seen.
    private struct Sample: Codable { var offset: Double; var seenAt: Double }
    nonisolated(unsafe) private static var sources: [String: Sample] = [:]
    nonisolated(unsafe) private static var median: Double?
    nonisolated(unsafe) private static var persistedAt: Double = 0
    nonisolated(unsafe) private static var lastSyncAt: Double = 0
    nonisolated(unsafe) private static var loaded = false
    private static let sourcesKey = "coura.tor.clockSources"   // a device key (never per account)
    private static let bootKey = "coura.tor.clockBoot"
    private static let maxAgeMs: Double = 24 * 3_600_000
    private static let enough = 3, recentMs: Double = 3_600_000, syncEveryMs: Double = 20 * 60_000

    // The monotonic clock (ms since boot).
    private static var uptimeMs: Double { ProcessInfo.processInfo.systemUptime * 1000 }
    // When the phone booted, to the minute: offsets kept only within the same boot.
    private static var bootId: Int { Int((Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime) / 60) }

    // Now, in seconds since 1970.
    static var now: Double { nowMs / 1000 }
    static var nowMs: Double {
        load()
        lock.lock(); let m = median; lock.unlock()
        guard let m else { return Date().timeIntervalSince1970 * 1000 }
        return m + uptimeMs
    }

    // An answer from a relay or a file server, with its "Date".
    static func observe(_ response: URLResponse?) {
        guard let http = response as? HTTPURLResponse, let host = http.url?.host?.lowercased(),
              let raw = http.value(forHTTPHeaderField: "Date"), let date = parse(raw) else { return }
        observe(host, serverMs: date.timeIntervalSince1970 * 1000)
    }

    static func observe(_ source: String, serverMs: Double) {
        guard serverMs > 0, !source.isEmpty else { return }
        load()
        let t = uptimeMs
        lock.lock()
        let isNew = sources[source] == nil
        sources[source] = Sample(offset: serverMs - t, seenAt: t)
        recompute(t)
        let persist = isNew || t - persistedAt >= 60_000
        if persist { persistedAt = t }
        let copy = sources
        lock.unlock()
        if persist, let d = try? JSONEncoder().encode(copy) {
            UserDefaults.standard.set(d, forKey: sourcesKey)
            UserDefaults.standard.set(bootId, forKey: bootKey)
        }
    }

    // Fewer than three sources in the last hour: one request for the time is worth it (at most one
    // every 20 minutes once a time is known).
    static func needsSync() -> Bool {
        load()
        let t = uptimeMs
        lock.lock(); defer { lock.unlock() }
        if median != nil && lastSyncAt > 0 && t - lastSyncAt < syncEveryMs { return false }
        if sources.values.filter({ t - $0.seenAt <= recentMs }).count >= enough { return false }
        lastSyncAt = t
        return true
    }

    // One relay's page (NIP-11) read for its "Date" (Android syncTrustedClock).
    static func sync(relays: [String]) async {
        let pages = relays.filter { $0.hasPrefix("wss://") }.map { "https://" + $0.dropFirst(6) }.shuffled().prefix(3)
        for p in pages {
            guard !Net.blocked, let u = URL(string: p) else { continue }
            var req = URLRequest(url: u, timeoutInterval: 8)
            req.setValue("application/nostr+json", forHTTPHeaderField: "Accept")
            if let (_, resp) = try? await Net.session.data(for: req), (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Date") != nil {
                observe(resp); return
            }
        }
    }

    private static func load() {
        lock.lock(); defer { lock.unlock() }
        guard !loaded else { return }
        loaded = true
        guard UserDefaults.standard.integer(forKey: bootKey) == bootId,
              let d = UserDefaults.standard.data(forKey: sourcesKey),
              let s = try? JSONDecoder().decode([String: Sample].self, from: d) else { return }
        let t = uptimeMs
        sources = s.filter { $0.value.seenAt > 0 && $0.value.seenAt <= t }
        recompute(t)
    }

    // Holding the lock.
    private static func recompute(_ t: Double) {
        sources = sources.filter { t - $0.value.seenAt <= maxAgeMs }
        let o = sources.values.map(\.offset).sorted()
        median = o.isEmpty ? nil : (o.count % 2 == 1 ? o[o.count / 2] : (o[o.count / 2 - 1] + o[o.count / 2]) / 2)
    }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f
    }()
    private static func parse(_ s: String) -> Date? { lock.lock(); defer { lock.unlock() }; return formatter.date(from: s) }
}
