import Foundation
import AVFoundation
import UIKit
import LiveKitWebRTC

// One-to-one calls, as Android's CallManager + WebRtcManager + CallSignalManager: WebRTC
// (unified plan), the signals in gift wraps at the envelope level ("call-offer", "call-answer",
// "ice-candidate", "call-end", "call-reject", "call-timeout"), the same timeouts, the same age
// checks, never a local address sent (host candidates withheld, raddr zeroed), and the TURN relay
// only with anyone not in the contacts.
@MainActor
final class CallEngine: NSObject, ObservableObject {
    static let shared = CallEngine()

    static let maxOfferAgeMs: Int64 = 55_000
    static let ringTimeout: TimeInterval = 30
    static let connectTimeout: TimeInterval = 30
    static let outgoingTimeout: TimeInterval = 60

    @Published private(set) var localView: UIView?
    @Published private(set) var remoteView: UIView?
    @Published private(set) var remoteVideo = false

    // Set by SessionRunner: who I am and how to reach the relays.
    var identity: (id: String, pub: String, sk: Data, store: FileKeyValueStore)?
    var isContact: (String) -> Bool = { _ in false }

    private var factory: LKRTCPeerConnectionFactory?
    private var pc: LKRTCPeerConnection?
    private var audioTrack: LKRTCAudioTrack?
    private var videoTrack: LKRTCVideoTrack?
    private var capturer: LKRTCCameraVideoCapturer?
    private var frontCamera = true
    private var peer: String?
    private var pendingOffer: String?
    private var currentOffer: String?
    private var recentlyEnded: (peer: String, sdp: String, at: Date)?
    // A locked chat's call (Android onSilentMissedCall): a line and a bare notification, once per offer.
    var onLockedCall: (String) -> Void = { _ in }
    private var lockedOffers = Set<String>()
    private var remoteSet = false
    private var pendingIce: [(String, LKRTCIceCandidate)] = []
    private var timer: Task<Void, Never>?
    // The post-quantum media layer (CallMediaKey): my key, the caller's sealed one, the cryptors.
    private var myMediaKey: Data?
    private var pendingOfferMk: String?
    private var media: MediaLayer?

    private var session: CallSession { CallSession.shared }

    // MARK: outgoing

    func call(peer: String, type: String) {
        guard identity != nil, !AppSettings.airplaneOn else { session.end(); return }
        self.peer = peer
        remoteSet = false
        pendingIce.removeAll()
        armTimer(Self.outgoingTimeout) { [weak self] in
            guard let self, self.session.status == .calling else { return }
            Toast.shared.show(String(localized: "No answer", bundle: AppLanguage.bundle))
            self.session.end()
        }
        Task {
            guard await self.requestMedia(video: type == "video") else { self.session.end(); return }
            await self.setUp(peer: peer, video: type == "video")
            guard let pc = self.pc else { self.session.end(); return }
            let key = CallMediaKey.newKey()
            self.myMediaKey = key
            let sealedKey = self.identity != nil ? await CallMediaKey.seal(key, to: peer, identity: self.identity!) : nil
            let c = LKRTCMediaConstraints(mandatoryConstraints: ["OfferToReceiveAudio": "true", "OfferToReceiveVideo": type == "video" ? "true" : "false"],
                                          optionalConstraints: nil)
            pc.offer(for: c) { sdp, _ in
                guard let sdp else { return }
                pc.setLocalDescription(sdp) { _ in }
                let clean = Self.sanitize(sdp.sdp)
                Task { @MainActor in
                    var body: [String: Any] = ["type": "call-offer", "offer": ["type": "offer", "sdp": clean], "callType": type]
                    if let sealedKey { body["mk"] = sealedKey }
                    _ = await self.signal(peer, body)
                }
            }
        }
    }

    // MARK: incoming

    func handle(from: String, payload p: [String: Any]) {
        let type = p["type"] as? String ?? ""
        let now = Int64(TrustedClock.now * 1000)
        let ts = (p["ts"] as? NSNumber)?.int64Value ?? 0
        switch type {
        case "call-offer":
            guard ts > 0, now - ts <= Self.maxOfferAgeMs, let offer = p["offer"] as? [String: Any], let sdp = offer["sdp"] as? String else { return }
            incomingOffer(from: from, sdp: sdp, callType: p["callType"] as? String ?? "audio", mk: p["mk"] as? String)
        case "call-answer":
            guard let answer = p["answer"] as? [String: Any], let sdp = answer["sdp"] as? String else { return }
            guard session.status == .calling || session.status == .connecting, peer == from, !remoteSet, let pc else { return }
            // The answerer turned the media layer on: the same here before its description; an
            // unreadable key would leave the call silent, so the call stops.
            if let mk = p["mk"] as? String {
                guard let identity, let mine = myMediaKey, let theirs = CallMediaKey.open(mk, from: from, identity: identity), let factory else {
                    Toast.shared.show(String(localized: "Couldn't connect the call", bundle: AppLanguage.bundle))
                    hangUp(); session.end(); return
                }
                let layer = MediaLayer(factory: factory, sendKey: mine, receiveKey: theirs)
                layer.attach(pc)
                media = layer
            }
            remoteSet = true
            pc.setRemoteDescription(LKRTCSessionDescription(type: .answer, sdp: sdp)) { _ in
                Task { @MainActor in self.flushIce() }
            }
            session.status = .connecting
        case "ice-candidate":
            guard let c = p["candidate"] as? [String: Any], let line = c["candidate"] as? String else { return }
            let cand = LKRTCIceCandidate(sdp: line, sdpMLineIndex: Int32((c["sdpMLineIndex"] as? NSNumber)?.intValue ?? 0),
                                         sdpMid: c["sdpMid"] as? String)
            if peer == from, remoteSet, let pc { pc.add(cand) { _ in } }
            else if peer == from || !session.active { pendingIce.append((from, cand)); if pendingIce.count > 50 { pendingIce.removeFirst() } }
        case "call-end", "call-timeout", "call-reject":
            guard ts > 0, now - ts <= 30_000, peer == from, session.active else { return }
            if type == "call-reject" {
                guard session.outgoing, session.status == .calling else { return }
                // Declined: nothing logged (Android handleRemoteCallRejected).
                close(); session.peerId = nil
                return
            }
            close()
            session.end(remote: true)
        default:
            break
        }
    }

    private func incomingOffer(from: String, sdp: String, callType: String, mk: String? = nil) {
        // Tor: incoming calls silently ignored, answering would reveal the real IP through WebRTC
        // (Android TorModeState.blocksCalls).
        if TorService.enabled { return }
        // Privacy → Who can call me (default "My contacts"): refused with a known reject.
        let allowed: Bool
        switch PrivacyPrefs.callPrivacy {
        case "everyone": allowed = true
        case "nobody": allowed = false
        default: allowed = isContact(from)
        }
        if !allowed || BlockList.shared.contacts[from] != nil { Task { _ = await signal(from, ["type": "call-reject"]) }; return }
        if let r = recentlyEnded, r.peer == from, r.sdp == sdp, Date().timeIntervalSince(r.at) < 120 { return }
        if session.active, peer == from, session.status == .ringing || session.status == .connecting {
            if sdp == currentOffer { return }
            close(); session.peerId = nil
        }
        // A locked chat's call rings nowhere (Android isSilenced); the caller sees no answer.
        if ChatLock.shared.isLocked(from) {
            // Once per call, not per repeated offer.
            if lockedOffers.insert(sdp).inserted { onLockedCall(from) }
            return
        }
        if session.active { Task { _ = await signal(from, ["type": "call-reject"]) }; return }
        peer = from
        remoteSet = false
        pendingIce.removeAll { $0.0 != from }
        pendingOffer = sdp
        currentOffer = sdp
        pendingOfferMk = mk
        session.incoming(peer: from, type: callType)
        armTimer(Self.ringTimeout) { [weak self] in
            guard let self, self.session.status == .ringing, self.peer == from else { return }
            Task { _ = await self.signal(from, ["type": "call-reject"]) }
            self.session.end(remote: true)
        }
    }

    func answer() {
        guard let peer, let offer = pendingOffer else { return }
        pendingOffer = nil
        let video = session.callType == "video"
        session.status = .connecting
        armTimer(Self.connectTimeout) { [weak self] in
            guard let self, self.session.status == .connecting else { return }
            Toast.shared.show(String(localized: "Couldn't connect the call", bundle: AppLanguage.bundle))
            self.session.end()
        }
        Task {
            guard await self.requestMedia(video: video) else { self.session.end(); return }
            await self.setUp(peer: peer, video: video)
            guard let pc = self.pc else { self.session.end(); return }
            pc.setRemoteDescription(LKRTCSessionDescription(type: .offer, sdp: offer)) { _ in
                Task { @MainActor in
                    self.remoteSet = true
                    self.flushIce()
                    // The caller's media key, then mine for it: the layer is on before media flows.
                    var answerKey: String?
                    if let mk = self.pendingOfferMk, let identity = self.identity, let factory = self.factory,
                       let callerKey = CallMediaKey.open(mk, from: peer, identity: identity) {
                        let mine = CallMediaKey.newKey()
                        answerKey = await CallMediaKey.seal(mine, to: peer, identity: identity)
                        if answerKey != nil {
                            let layer = MediaLayer(factory: factory, sendKey: mine, receiveKey: callerKey)
                            layer.attach(pc)
                            self.media = layer
                        }
                    }
                    self.pendingOfferMk = nil
                    let sentKey = answerKey
                    pc.answer(for: LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)) { sdp, _ in
                        guard let sdp else { return }
                        pc.setLocalDescription(sdp) { _ in }
                        let clean = Self.sanitize(sdp.sdp)
                        Task { @MainActor in
                            var body: [String: Any] = ["type": "call-answer", "answer": ["type": "answer", "sdp": clean]]
                            if let sentKey { body["mk"] = sentKey }
                            _ = await self.signal(peer, body)
                        }
                    }
                }
            }
        }
    }

    // MARK: end

    func hangUp() {
        guard let peer else { close(); return }
        let wasRinging = session.status == .ringing && !session.outgoing
        Task { _ = await signal(peer, ["type": wasRinging ? "call-reject" : "call-end"]) }
        close()
    }

    private func close() {
        timer?.cancel(); timer = nil
        if let peer, let offer = currentOffer { recentlyEnded = (peer, offer, Date()) }
        capturer?.stopCapture()
        capturer = nil
        pc?.close()
        pc = nil
        audioTrack = nil; videoTrack = nil
        localView = nil; remoteView = nil; remoteVideo = false
        peer = nil; pendingOffer = nil; currentOffer = nil; remoteSet = false
        media = nil; myMediaKey = nil; pendingOfferMk = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: controls

    func setMicrophone(_ on: Bool) { audioTrack?.isEnabled = on }

    func setSpeaker(_ on: Bool) {
        try? AVAudioSession.sharedInstance().overrideOutputAudioPort(on ? .speaker : .none)
    }

    func setCamera(_ on: Bool) { videoTrack?.isEnabled = on }

    func switchCamera() {
        frontCamera.toggle()
        startCapture()
    }

    // MARK: WebRTC

    private func requestMedia(video: Bool) async -> Bool {
        guard await VoiceRecorder.permission() else { return false }
        if video, AVCaptureDevice.authorizationStatus(for: .video) != .authorized {
            return await AVCaptureDevice.requestAccess(for: .video)
        }
        return true
    }

    private func setUp(peer: String, video: Bool) async {
        // Fail closed whatever path asked for a call: no peer connection under Tor or in airplane
        // mode (Android WebRtcManager.createPeerConnection).
        guard !TorService.enabled, !AppSettings.airplaneOn else { return }
        if factory == nil {
            LKRTCInitializeSSL()
            factory = LKRTCPeerConnectionFactory(encoderFactory: LKRTCDefaultVideoEncoderFactory(),
                                                 decoderFactory: LKRTCDefaultVideoDecoderFactory())
        }
        guard let factory else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: video ? .videoChat : .voiceChat, options: [.allowBluetooth, .allowBluetoothA2DP])
        try? session.setActive(true)
        let config = LKRTCConfiguration()
        config.iceServers = await IceServers.forCall(account: identity?.id ?? "")
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherContinually
        // Only through the TURN relay with anyone not in the contacts (Android relayRequired).
        if !isContact(peer) || LinkEngine.isLink(peer) || AccountSpace.current.defaults.bool(forKey: IceServers.hideIpKey) { config.iceTransportPolicy = .relay }
        let constraints = LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: ["DtlsSrtpKeyAgreement": "true"])
        guard let pc = factory.peerConnection(with: config, constraints: constraints, delegate: self) else { return }
        self.pc = pc
        let audio = factory.audioTrack(with: factory.audioSource(with: LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)),
                                       trackId: "audio0")
        pc.add(audio, streamIds: ["stream0"])
        audioTrack = audio
        if video {
            let source = factory.videoSource()
            capturer = LKRTCCameraVideoCapturer(delegate: source)
            let track = factory.videoTrack(with: source, trackId: "video0")
            pc.add(track, streamIds: ["stream0"])
            videoTrack = track
            let view = LKRTCMTLVideoView(frame: .zero)
            view.videoContentMode = .scaleAspectFill
            view.transform = CGAffineTransform(scaleX: -1, y: 1)
            track.add(view)
            localView = view
            startCapture()
        }
        setSpeaker(video)
    }

    private func startCapture() {
        guard let capturer else { return }
        let position: AVCaptureDevice.Position = frontCamera ? .front : .back
        guard let device = LKRTCCameraVideoCapturer.captureDevices().first(where: { $0.position == position })
                ?? LKRTCCameraVideoCapturer.captureDevices().first else { return }
        // 1280×720 at 30 fps, as Android's startCapture.
        let formats = LKRTCCameraVideoCapturer.supportedFormats(for: device)
        let format = formats.min(by: { a, b in
            let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription), db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
            return abs(Int(da.width) - 1280) + abs(Int(da.height) - 720) < abs(Int(db.width) - 1280) + abs(Int(db.height) - 720)
        }) ?? formats.first
        guard let format else { return }
        let fps = min(30, Int(format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 30))
        capturer.stopCapture()
        capturer.startCapture(with: device, format: format, fps: fps)
        localView?.transform = frontCamera ? CGAffineTransform(scaleX: -1, y: 1) : .identity
    }

    private func flushIce() {
        guard let pc, let peer else { return }
        for (from, c) in pendingIce where from == peer { pc.add(c) { _ in } }
        pendingIce.removeAll()
    }

    private func armTimer(_ seconds: TimeInterval, _ fire: @escaping @MainActor () -> Void) {
        timer?.cancel()
        timer = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if !Task.isCancelled { fire() }
        }
    }

    // Never a local address: host candidates withheld, the "raddr/rport" origin zeroed.
    nonisolated static func scrub(_ line: String) -> String? {
        if line.contains(" typ host") { return nil }
        return line.replacingOccurrences(of: #"raddr \S+ rport \d+"#, with: "raddr 0.0.0.0 rport 0", options: .regularExpression)
    }

    nonisolated static func sanitize(_ sdp: String) -> String {
        sdp.components(separatedBy: "\r\n").compactMap { $0.hasPrefix("a=candidate:") ? scrub($0) : $0 }.joined(separator: "\r\n")
    }

    // A signal to the other side, retried as Android does (3 tries, 2.5 s apart).
    private func signal(_ to: String, _ body: [String: Any]) async -> Bool {
        guard let me = identity else { return false }
        var payload = body
        payload["from"] = me.id
        payload["to"] = to
        payload["ts"] = Int64(TrustedClock.now * 1000)
        for attempt in 0..<3 {
            if (try? await Messenger.sendPayload(payload, to: to, myPubkeyHex: me.pub, privkey: me.sk, relays: RelayPool())) != nil { return true }
            if attempt < 2 { try? await Task.sleep(nanoseconds: 2_500_000_000) }
        }
        return false
    }
}

extension CallEngine: LKRTCPeerConnectionDelegate {
    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange stateChanged: LKRTCSignalingState) {}
    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didAdd stream: LKRTCMediaStream) {}
    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove stream: LKRTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ peerConnection: LKRTCPeerConnection) {}
    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceConnectionState) {}
    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceGatheringState) {}
    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove candidates: [LKRTCIceCandidate]) {}
    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didOpen dataChannel: LKRTCDataChannel) {}

    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didGenerate candidate: LKRTCIceCandidate) {
        guard let line = CallEngine.scrub(candidate.sdp) else { return }
        let c: [String: Any] = ["sdpMid": candidate.sdpMid ?? "0", "sdpMLineIndex": candidate.sdpMLineIndex, "candidate": line]
        Task { @MainActor in
            guard let peer = self.peer else { return }
            _ = await self.signal(peer, ["type": "ice-candidate", "candidate": c])
        }
    }

    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCPeerConnectionState) {
        clog("CALL", "connection state " + String(newState.rawValue) + ", media layer " + "checked on main")
        Task { @MainActor in
            clog("CALL", "post-quantum media layer " + (self.media != nil ? "on" : "off"))
            if newState == .connected {
                self.timer?.cancel()
                self.session.setConnected()
            } else if newState == .failed, self.session.active {
                self.session.end()
            }
        }
    }

    nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didAdd rtpReceiver: LKRTCRtpReceiver, streams mediaStreams: [LKRTCMediaStream]) {
        guard let track = rtpReceiver.track as? LKRTCVideoTrack else { return }
        Task { @MainActor in
            let view = LKRTCMTLVideoView(frame: .zero)
            view.videoContentMode = .scaleAspectFill
            track.add(view)
            self.remoteView = view
            self.remoteVideo = true
        }
    }
}

// Default call servers (Android IceServerConfig): COURA's two coturn machines for STUN, and TURN
// with short-lived credentials from coura-notif (pinned certificates), requested before a call.
enum IceServers {
    static let hideIpKey = "coura.pref.hideCallIp"
    static let couraServers = ["turn.courachat.org:3478", "turn2.courachat.org:3478"]
    static let credentialServers = ["https://notif.courachat.org:3000", "https://turn2.courachat.org:3000"]

    struct Credentials { let uris: [String]; let username: String; let credential: String; let expires: Date }
    @MainActor private static var cached: [String: Credentials] = [:]

    @MainActor
    static func forCall(account: String) async -> [LKRTCIceServer] {
        let disabled = ServerList.calls.disabled
        let defaults = ServerList.calls.useDefaults ? couraServers.filter { !disabled.contains($0) } : []
        var out = defaults.map { LKRTCIceServer(urlStrings: ["stun:" + $0]) }
        if cached[account].map({ $0.expires.timeIntervalSinceNow < 3600 }) ?? true, let fresh = await fetch() {
            cached[account] = fresh
        }
        if let c = cached[account], c.expires > Date(), !defaults.isEmpty {
            let uris = Array(Set(c.uris + couraServers.map { "turn:" + $0 })).filter { uri in
                let host = uri.split(separator: ":").dropFirst().first.map { String($0.split(separator: "?")[0]) } ?? ""
                return !disabled.contains { $0.hasPrefix(host + ":") }
            }
            out.append(LKRTCIceServer(urlStrings: uris, username: c.username, credential: c.credential))
        }
        // The user's own servers (Network → Calls).
        for s in ServerList.calls.custom where s.active {
            let bare = s.address.hasPrefix("stun:") || s.address.hasPrefix("turn:") ? String(s.address.dropFirst(5)) : s.address
            if s.name == "turn" {
                // A TURN server relays only with its login; STUN from the same address either way.
                out.append(LKRTCIceServer(urlStrings: ["turn:" + bare], username: s.username ?? "", credential: s.credential ?? ""))
            }
            out.append(LKRTCIceServer(urlStrings: ["stun:" + bare]))
        }
        return out
    }

    // The first server that answers.
    private static func fetch() async -> Credentials? {
        guard !AppSettings.airplaneOn else { return nil }
        return await withTaskGroup(of: Credentials?.self) { group in
            for base in credentialServers {
                group.addTask {
                    guard let url = URL(string: base + "/turn-credentials") else { return nil }
                    var req = URLRequest(url: url, timeoutInterval: 8)
                    req.httpMethod = "POST"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = Data("{}".utf8)
                    guard let (data, resp) = try? await PinnedSession.shared.session.data(for: req),
                          (resp as? HTTPURLResponse)?.statusCode == 200,
                          let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let uris = o["uris"] as? [String], let user = o["username"] as? String, let cred = o["credential"] as? String
                    else { return nil }
                    let ttl = (o["ttl"] as? NSNumber)?.doubleValue ?? 3600
                    return Credentials(uris: uris, username: user, credential: cred, expires: Date().addingTimeInterval(ttl))
                }
            }
            for await r in group { if let r { group.cancelAll(); return r } }
            return nil
        }
    }
}

// coura-notif and coura-server-2 use their own certificates: only those exact ones are trusted
// (Android pinnedNotifBaseClient), whatever name or IP the connection used.
final class PinnedSession: NSObject, URLSessionDelegate {
    static let shared = PinnedSession()
    lazy var session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)

    private lazy var pinned: [Data] = ["coura_notif_cert", "coura_server2_cert"].compactMap { name in
        guard let url = Bundle.main.url(forResource: name, withExtension: "pem"),
              let pem = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let b64 = pem.components(separatedBy: "\n").filter { !$0.hasPrefix("-----") }.joined()
        return Data(base64Encoded: b64)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else { completionHandler(.cancelAuthenticationChallenge, nil); return }
        let der = SecCertificateCopyData(leaf) as Data
        if pinned.contains(der) { completionHandler(.useCredential, URLCredential(trust: trust)) }
        else { completionHandler(.cancelAuthenticationChallenge, nil) }
    }
}
