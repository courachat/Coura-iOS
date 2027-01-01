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
    // A channel lives on its own relays (CHANNELS §3.5); nil: the user's.
    private let only: [String]?
    init(relays: [String]? = nil) { only = relays }
    // NIP-42: a relay asking who reads (some do before handing private messages) gets a signed
    // kind 22242 answer from this account, then the query again (Android onAuthChallenge). Set only
    // where the account's own messages are read.
    var authSigner: (@Sendable (_ relay: String, _ challenge: String) -> [String: Any]?)?
    static func authSigner(pub: String, sk: Data) -> @Sendable (String, String) -> [String: Any]? {
        { relay, challenge in
            (try? couraSignEvent(pubkeyHex: pub, createdAt: UInt64(TrustedClock.now), kind: 22242,
                                 tags: [["relay", relay], ["challenge", challenge]], content: "", privkey: sk)).map(Publisher.eventJson)
        }
    }
    private var targets: [String] { only.map(Self.usable) ?? RelaySettings.active }

    // Relays measured to refuse COURA messages (web of trust, NIP-05 or payment for writes), or down
    // (Android UNUSABLE_RELAYS): never used when they come from someone else (a channel's or a
    // group's list). Nor an unencrypted ws:// outside an onion address: anyone on the way would see
    // and could alter the traffic. Nothing left: the COURA relays.
    static let unusable: Set<String> = [
        "wss://nostr.bitcoiner.social", "wss://offchain.pub", "wss://nostr.wine", "wss://nostr.land",
        "wss://nostr.einundzwanzig.space", "wss://nostr-pub.wellorder.net", "wss://relay.damus.io", "wss://nostr.oxtr.dev",
    ]
    // COURA's relay as an onion service (Android NostrRelayManager.onionFor), while Tor is connected.
    static let couraOnion = "ws://6kjpws7g7ydlypyrsp5yegf6vguduknxiugppwqskfbdvqvnkbjforyd.onion"
    static func onion(_ relay: String) -> String? {
        let u = relay.trimmingCharacters(in: .whitespaces).lowercased()
        guard TorService.enabled, !Net.blocked, u == "wss://relay.courachat.org" || u == "wss://relay.courachat.org/" else { return nil }
        return couraOnion
    }

    static func usable(_ list: [String]) -> [String] {
        let kept = list.filter { r in
            let u = r.trimmingCharacters(in: .whitespaces).lowercased()
            let bare = u.hasSuffix("/") ? String(u.dropLast()) : u
            if unusable.contains(bare) { return false }
            if u.hasPrefix("ws://") { return URL(string: u)?.host?.hasSuffix(".onion") == true }
            return u.hasPrefix("wss://")
        }
        return kept.isEmpty ? defaultRelays : kept
    }

    // Sends an event to every relay and counts those answering OK true, waiting at most `timeout`
    // seconds per relay. One short-lived connection per relay for now.
    // remake: makes the event again with NIP-13 work when a flooded relay asks for it ("pow: N",
    // CHANNELS §7.5); it then goes to that relay only, with nothing for the user to do.
    func publish(_ eventJson: [String: Any], timeout: TimeInterval = 10, remake: (@Sendable (UInt8) -> [String: Any]?)? = nil,
                 caller: String = #fileID, line: Int = #line) async -> Int {
        guard let eventId = eventJson["id"] as? String,
              let message = try? JSONSerialization.data(withJSONObject: ["EVENT", eventJson]),
              let text = String(data: message, encoding: .utf8) else { return 0 }
        return await withTaskGroup(of: Bool.self) { group in
            for relay in self.targets {
                group.addTask {
                    var pow: Int?
                    // Tor on: COURA's relay through its onion address first, the usual one after.
                    if let onion = Self.onion(relay), await self.publishOne(relay: onion, text: text, eventId: eventId, timeout: timeout, powAsked: &pow) { return true }
                    if await self.publishOne(relay: relay, text: text, eventId: eventId, timeout: timeout, powAsked: &pow) { return true }
                    guard let bits = pow, bits > 0, bits <= 24, let remake, let again = remake(UInt8(bits)),
                          let againId = again["id"] as? String,
                          let m2 = try? JSONSerialization.data(withJSONObject: ["EVENT", again]), let t2 = String(data: m2, encoding: .utf8) else { return false }
                    var unused: Int?
                    let ok = await self.publishOne(relay: relay, text: t2, eventId: againId, timeout: timeout * 3, powAsked: &unused)
                    clog("RELAY", "sent again with proof of work (\(bits) bits): \(ok)")
                    return ok
                }
            }
            var ok = 0
            for await accepted in group where accepted { ok += 1 }
            // What went out, to find what floods when relays time out: its kind and tag names.
            let tagNames = ((eventJson["tags"] as? [[String]]) ?? []).compactMap(\.first).joined(separator: ",")
            clog("RELAY", "published on \(ok)/\(self.targets.count) relays (kind \(eventJson["kind"] ?? "?"), \(tagNames)) from \(caller):\(line)")
            return ok
        }
    }

    private func publishOne(relay: String, text: String, eventId: String, timeout: TimeInterval, powAsked: inout Int?) async -> Bool {
        // Airplane mode: nothing goes out.
        if Net.blocked { return false }
        guard let url = URL(string: relay) else { return false }
        let task = Net.session.webSocketTask(with: url)
        task.resume()
        // Closing the socket is what really stops a pending send or receive: a silent relay
        // would otherwise hold the whole operation, since those calls ignore task cancellation.
        let watchdog = Task { try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)); task.cancel() }
        defer { watchdog.cancel(); task.cancel(with: .goingAway, reason: nil) }
        do {
            try await task.send(.string(text))
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                let reply = try await task.receive()
                TrustedClock.observe(task.response)
                guard case .string(let s) = reply,
                      let arr = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [Any],
                      arr.count >= 3, arr[0] as? String == "OK", arr[1] as? String == eventId else { continue }
                let accepted = arr[2] as? Bool ?? false
                if !accepted { clog("RELAY", "\(url.host ?? "?") refused: \(arr.count > 3 ? (arr[3] as? String ?? "") : "")") }
                return accepted
            }
        } catch {
            clog("RELAY", "\(url.host ?? "?") unreachable: \(error.localizedDescription)")
        }
        return false
    }
}

extension RelayPool {
    // One-off query on every relay (REQ … until EOSE or `timeout`), events merged by id.
    func query(_ filter: [String: Any], timeout: TimeInterval = 8) async -> [[String: Any]] {
        await queryAnswered(filter, timeout: timeout).events
    }

    // answered: at least one relay finished its answer (EOSE), so an empty result means "none",
    // not "nobody answered" (Android LookupOutcome NOT_FOUND vs NO_ANSWER).
    func queryAnswered(_ filter: [String: Any], timeout: TimeInterval = 8) async -> (events: [[String: Any]], answered: Bool) {
        let r = await queryCounted(filter, timeout: timeout)
        return (r.events, r.answered > 0)
    }

    // answered: how many relays finished their answer (EOSE), out of total; a relay that refused
    // (CLOSED, e.g. rate-limited right after the app opens) or stayed silent does not count.
    func queryCounted(_ filter: [String: Any], timeout: TimeInterval = 8) async -> (events: [[String: Any]], answered: Int, total: Int) {
        let subId = "q" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(20)
        guard let req = try? JSONSerialization.data(withJSONObject: ["REQ", String(subId), filter]),
              let text = String(data: req, encoding: .utf8) else { return ([], 0, 0) }
        let targets = self.targets
        let (lists, answered) = await withTaskGroup(of: ([[String: Any]], Bool).self) { group in
            for relay in targets {
                group.addTask {
                    if let onion = Self.onion(relay) {
                        let r = await self.queryOne(relay: onion, text: text, subId: String(subId), timeout: timeout)
                        if r.1 { return r }
                    }
                    return await self.queryOne(relay: relay, text: text, subId: String(subId), timeout: timeout)
                }
            }
            var all: [[String: Any]] = []
            var count = 0
            for await (list, eose) in group { all.append(contentsOf: list); if eose { count += 1 } }
            return (all, count)
        }
        var seen = Set<String>()
        let unique = lists.filter { e in
            guard let id = e["id"] as? String else { return false }
            return seen.insert(id).inserted
        }
        return (unique, answered, targets.count)
    }

    private func queryOne(relay: String, text: String, subId: String, timeout: TimeInterval) async -> ([[String: Any]], Bool) {
        if Net.blocked { return ([], false) }
        guard let url = URL(string: relay) else { return ([], false) }
        let task = Net.session.webSocketTask(with: url)
        task.resume()
        // Closing the socket is what really stops a pending send or receive: a silent relay
        // would otherwise hold the whole operation, since those calls ignore task cancellation.
        let watchdog = Task { try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)); task.cancel() }
        defer { watchdog.cancel(); task.cancel(with: .goingAway, reason: nil) }
        var events: [[String: Any]] = []
        var eose = false
        var authSent = false, authId: String? = nil, closedForAuth = false, resentAfterAuth = false
        do {
            try await task.send(.string(text))
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                let reply = try await task.receive()
                TrustedClock.observe(task.response)
                guard case .string(let s) = reply,
                      let arr = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [Any], arr.count >= 2 else { continue }
                // NIP-42 challenge: answered once, then the query again once the relay accepts.
                if arr[0] as? String == "AUTH", let challenge = arr[1] as? String, !authSent, let sign = authSigner,
                   let ev = sign(relay, challenge), let data = try? JSONSerialization.data(withJSONObject: ["AUTH", ev]),
                   let auth = String(data: data, encoding: .utf8) {
                    authSent = true
                    authId = ev["id"] as? String
                    try await task.send(.string(auth))
                    continue
                }
                if arr[0] as? String == "OK", let id = authId, arr[1] as? String == id {
                    authId = nil
                    if arr.count > 2, arr[2] as? Bool == true, closedForAuth, !resentAfterAuth {
                        closedForAuth = false; resentAfterAuth = true; try await task.send(.string(text))
                    }
                    continue
                }
                guard arr[1] as? String == subId else { continue }
                if arr[0] as? String == "EOSE" { eose = true; break }
                if arr[0] as? String == "CLOSED" {
                    let reason = arr.count > 2 ? String(describing: arr[2]) : ""
                    // Refused until this account says who it is: asked again after the answer.
                    if reason.hasPrefix("auth-required"), authSigner != nil, !resentAfterAuth {
                        // Accepted already: asked again now; otherwise once the relay accepts.
                        if authSent && authId == nil { resentAfterAuth = true; try await task.send(.string(text)) }
                        else { closedForAuth = true }
                        continue
                    }
                    clog("RELAY", relay + " closed a query: " + reason); break
                }
                if arr[0] as? String == "EVENT", arr.count >= 3, let e = arr[2] as? [String: Any] { events.append(e) }
            }
        } catch { }
        return (events, eose)
    }
}

