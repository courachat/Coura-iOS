import Foundation

// Connections to the Nostr relays (NIP-01 over WebSocket). The same default relays as the Android
// app, so both reach each other.
final class RelayPool {
    static let defaultRelays = [
        "wss://relay.courachat.org",
        "wss://relay.primal.net",
        "wss://nos.lol",
        "wss://nostr.sathoarder.com",
        "wss://relay.angor.io",
        "wss://relay.nos.social",
        "wss://nostr-01.yakihonne.com",
    ]

    private let session = URLSession(configuration: .default)

    // Sends an event to every relay and counts those answering OK true, waiting at most `timeout`
    // seconds per relay. One short-lived connection per relay for now.
    func publish(_ eventJson: [String: Any], timeout: TimeInterval = 10) async -> Int {
        guard let eventId = eventJson["id"] as? String,
              let message = try? JSONSerialization.data(withJSONObject: ["EVENT", eventJson]),
              let text = String(data: message, encoding: .utf8) else { return 0 }
        return await withTaskGroup(of: Bool.self) { group in
            for relay in RelayPool.defaultRelays {
                group.addTask { await self.publishOne(relay: relay, text: text, eventId: eventId, timeout: timeout) }
            }
            var ok = 0
            for await accepted in group where accepted { ok += 1 }
            return ok
        }
    }

    private func publishOne(relay: String, text: String, eventId: String, timeout: TimeInterval) async -> Bool {
        guard let url = URL(string: relay) else { return false }
        let task = session.webSocketTask(with: url)
        task.resume()
        defer { task.cancel(with: .goingAway, reason: nil) }
        do {
            try await task.send(.string(text))
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                let reply = try await withTimeout(deadline.timeIntervalSinceNow) { try await task.receive() }
                guard case .string(let s) = reply,
                      let arr = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [Any],
                      arr.count >= 3, arr[0] as? String == "OK", arr[1] as? String == eventId else { continue }
                return arr[2] as? Bool ?? false
            }
        } catch { }
        return false
    }
}

// Runs an operation, giving up after `seconds`.
func withTimeout<T>(_ seconds: TimeInterval, _ op: @escaping () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await op() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            throw CancellationError()
        }
        let first = try await group.next()!
        group.cancelAll()
        return first
    }
}
