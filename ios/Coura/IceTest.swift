import Foundation
import Network
import CryptoKit

// The "Test the server" of a call server (Android IceServerConfig.testIceServer): a STUN Binding
// for STUN; for TURN a full authenticated Allocate (RFC 5766) — an unauthenticated request first,
// for the server's REALM/NONCE, then one carrying MESSAGE-INTEGRITY (HMAC-SHA1, key =
// MD5("user:realm:pass"), RFC 5389 §15.4). Only an Allocate Success counts, so the username and
// password are checked too. STUN/TURN is UDP, which Tor cannot carry: not run under Tor (it would
// reveal the IP address), nor in COURA airplane mode.
enum IceTest {
    private static let cookie: [UInt8] = [0x21, 0x12, 0xA4, 0x42]

    static func run(address: String, type: String, username: String, password: String, timeout: TimeInterval = 5) async -> Bool {
        if TorService.enabled || AppSettings.airplaneOn { return false }
        let host = address.split(separator: ":").dropLast().joined(separator: ":")
        guard let port = UInt16(address.split(separator: ":").last ?? ""), !host.isEmpty else { return false }
        return type == "turn" ? await allocate(host, port, username, password, timeout) : await binding(host, port, timeout)
    }

    private static func txId() -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 12)
        _ = SecRandomCopyBytes(kSecRandomDefault, 12, &b)
        return b
    }
    private static func header(_ type: UInt16, _ length: Int, _ tx: [UInt8]) -> [UInt8] {
        [UInt8(type >> 8), UInt8(type & 0xFF), UInt8(length >> 8), UInt8(length & 0xFF)] + cookie + tx
    }
    private static func attr(_ type: UInt16, _ value: [UInt8]) -> [UInt8] {
        let pad = (4 - value.count % 4) % 4
        return [UInt8(type >> 8), UInt8(type & 0xFF), UInt8(value.count >> 8), UInt8(value.count & 0xFF)] + value + [UInt8](repeating: 0, count: pad)
    }
    private static func typeOf(_ d: [UInt8]) -> UInt16 { UInt16(d[0]) << 8 | UInt16(d[1]) }
    private static func attrs(_ d: [UInt8]) -> [UInt16: [UInt8]] {
        var out: [UInt16: [UInt8]] = [:]
        var o = 20
        while o + 4 <= d.count {
            let t = UInt16(d[o]) << 8 | UInt16(d[o + 1]), len = Int(d[o + 2]) << 8 | Int(d[o + 3])
            if o + 4 + len > d.count { break }
            out[t] = Array(d[(o + 4)..<(o + 4 + len)])
            o += 4 + len + (4 - len % 4) % 4
        }
        return out
    }

    // One datagram out, one back, within the time limit; nil on anything else.
    private static func roundTrip(_ host: String, _ port: UInt16, _ packet: [UInt8], _ timeout: TimeInterval) async -> [UInt8]? {
        await withCheckedContinuation { cont in
            let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .udp)
            let lock = NSLock()
            var done = false
            let finish: ([UInt8]?) -> Void = { v in
                lock.lock(); defer { lock.unlock() }
                guard !done else { return }
                done = true; conn.cancel(); cont.resume(returning: v)
            }
            conn.stateUpdateHandler = { state in
                if case .ready = state {
                    conn.send(content: Data(packet), completion: .contentProcessed { _ in })
                    conn.receiveMessage { data, _, _, _ in finish(data.map { Array($0) }) }
                } else if case .failed = state { finish(nil) }
            }
            conn.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    private static func binding(_ host: String, _ port: UInt16, _ timeout: TimeInterval) async -> Bool {
        guard let r = await roundTrip(host, port, header(0x0001, 0, txId()), timeout) else { return false }
        return r.count >= 20 && typeOf(r) == 0x0101
    }

    private static func allocate(_ host: String, _ port: UInt16, _ user: String, _ pass: String, _ timeout: TimeInterval) async -> Bool {
        let transport = attr(0x0019, [17, 0, 0, 0])   // UDP
        guard let r1 = await roundTrip(host, port, header(0x0003, transport.count, txId()) + transport, timeout),
              r1.count >= 20, typeOf(r1) == 0x0113 else { return false }
        let a = attrs(r1)
        guard let realm = a[0x0014], let nonce = a[0x0015], !user.isEmpty, !pass.isEmpty else { return false }
        let body = transport + attr(0x0006, Array(user.utf8)) + attr(0x0014, realm) + attr(0x0015, nonce)
        // MESSAGE-INTEGRITY over the message as if its length already counted that attribute.
        let forMi = header(0x0003, body.count + 24, txId()) + body
        let key = Insecure.MD5.hash(data: Data((user + ":" + String(decoding: realm, as: UTF8.self) + ":" + pass).utf8))
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data(forMi), using: SymmetricKey(data: Data(key)))
        guard let r2 = await roundTrip(host, port, forMi + attr(0x0008, Array(mac)), timeout) else { return false }
        return r2.count >= 20 && typeOf(r2) == 0x0103
    }
}
