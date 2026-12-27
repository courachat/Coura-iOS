import Foundation
import LiveKitWebRTC

// The post-quantum media layer of calls (Android CallManager.mediaKeySeal / WebRtcManager
// .enableMediaEncryption): on top of DTLS-SRTP, each side encrypts its frames (AES-GCM, frame
// cryptor) with a 32-byte key of its own, sent to the other inside the Signal session (PQXDH):
// "s:<SIG3…>" holding {"t":"mk","k":"<base64>"}; to a one-time link contact, whose channel is
// already end-to-end encrypted, "p:<base64>". The key travels as "mk" in the offer and the answer.
@MainActor
enum CallMediaKey {
    static func newKey() -> Data {
        var b = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
        return Data(b)
    }

    static func seal(_ key: Data, to peer: String, identity: (id: String, pub: String, sk: Data, store: FileKeyValueStore)) async -> String? {
        let b64 = key.base64EncodedString()
        if LinkEngine.isLink(peer) { return "p:" + b64 }
        guard let s = try? await Messenger.signalEncrypt(jsonString(["t": "mk", "k": b64]), to: peer, myId: identity.id,
                                                          store: identity.store, relays: RelayPool()) else { return nil }
        return "s:" + s
    }

    static func open(_ sealed: String, from peer: String, identity: (id: String, pub: String, sk: Data, store: FileKeyValueStore)) -> Data? {
        var b64: String?
        if sealed.hasPrefix("p:") && LinkEngine.isLink(peer) {
            b64 = String(sealed.dropFirst(2))
        } else if sealed.hasPrefix("s:") && !LinkEngine.isLink(peer),
                  let text = Inbox.signalDecrypt(["encrypted": String(sealed.dropFirst(2))], from: peer, myId: identity.id, store: identity.store),
                  let o = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], o["t"] as? String == "mk" {
            b64 = o["k"] as? String
        }
        guard let b64, let d = Data(base64Encoded: b64), d.count == 32 else { return nil }
        return d
    }
}

// The frame cryptors of one peer connection: my frames with my key ("me"), the peer's with theirs.
final class MediaLayer {
    private let factory: LKRTCPeerConnectionFactory
    private let provider: LKRTCFrameCryptorKeyProvider
    private var cryptors: [LKRTCFrameCryptor] = []
    private var attached = Set<ObjectIdentifier>()

    init(factory: LKRTCPeerConnectionFactory, sendKey: Data, receiveKey: Data) {
        self.factory = factory
        provider = LKRTCFrameCryptorKeyProvider(ratchetSalt: Data("COURA-MEDIA-V1".utf8), ratchetWindowSize: 0, sharedKeyMode: false,
                                                uncryptedMagicBytes: Data("COURA-PLAIN".utf8), failureTolerance: -1, keyRingSize: 16,
                                                discardFrameWhenCryptorNotReady: true)
        provider.setKey(sendKey, with: 0, forParticipant: "me")
        provider.setKey(receiveKey, with: 0, forParticipant: "peer")
    }

    func attach(_ pc: LKRTCPeerConnection) {
        for s in pc.senders where !attached.contains(ObjectIdentifier(s)) {
            attached.insert(ObjectIdentifier(s))
            if let c = LKRTCFrameCryptor(factory: factory, rtpSender: s, participantId: "me", algorithm: .aesGcm, keyProvider: provider) {
                c.enabled = true; cryptors.append(c)
            }
        }
        for r in pc.receivers where !attached.contains(ObjectIdentifier(r)) {
            attached.insert(ObjectIdentifier(r))
            if let c = LKRTCFrameCryptor(factory: factory, rtpReceiver: r, participantId: "peer", algorithm: .aesGcm, keyProvider: provider) {
                c.enabled = true; cryptors.append(c)
            }
        }
    }
}
