import Foundation
import AVFoundation
import UIKit
import AudioToolbox
import LiveKitWebRTC

// Group calls in a full mesh, as Android's GroupCallManager + GroupCallSignalManager: one
// connection per member, one microphone (and camera) source shared by all of them, "join" to
// announce, an offer to every member present, glare settled by comparing IDs, departures by
// "group-call-leave"; signals older than 30 s ignored. Members come from the group, or from my
// call link (its host and the people approved).
struct GroupCallParticipant: Identifiable, Equatable {
    let peerId: String
    var isMe = false
    var connected = false
    var hasVideo = false
    var id: String { peerId }
}

struct ActiveGroupCall: Equatable {
    var groupId: String
    var callType: String
    var startedBy: String
    var participants: [String]
    var invited: [String]?
}

@MainActor
final class GroupCallEngine: NSObject, ObservableObject {
    static let shared = GroupCallEngine()

    @Published private(set) var roomId: String? { didSet { Ringer.updateIdleTimer() } }
    @Published private(set) var callType = "audio"
    @Published private(set) var participants: [GroupCallParticipant] = []
    @Published private(set) var activeCalls: [String: ActiveGroupCall] = [:]
    @Published private(set) var dismissed: Set<String> = []
    @Published private(set) var localView: UIView?
    @Published private(set) var remoteViews: [String: UIView] = [:]
    @Published var minimized = false
    @Published var muted = false
    @Published var speaker = false
    @Published var cameraOn = true
    @Published private(set) var joinedAt: Date?
    var title = ""
    // The group whose call rings here (Android currentlyRingingGroupId), and the group on screen
    // (its own banner shows there, not the app-wide one).
    @Published private(set) var ringing: String?
    @Published var viewingGroup: String?
    private var ringTask: Task<Void, Never>?

    // Set by SessionRunner.
    var identity: (id: String, pub: String, sk: Data)?
    var members: (String) -> [String] = { _ in [] }
    var nameOf: (String) -> String = { $0 }
    var isContact: (String) -> Bool = { _ in false }
    // A group's name, nil for what is not a group (a call link does not ring).
    var groupName: (String) -> String? = { _ in nil }
    // A locked group's call: a line in the group, never a ring (Android chat_lock_group_call_missed).
    var onLockedCall: (String) -> Void = { _ in }

    private var factory: LKRTCPeerConnectionFactory?
    private var audioSource: LKRTCAudioSource?
    private var videoSource: LKRTCVideoSource?
    private var capturer: LKRTCCameraVideoCapturer?
    private var frontCamera = true
    private var pcs: [String: LKRTCPeerConnection] = [:]
    private var audioTracks: [String: LKRTCAudioTrack] = [:]
    private var videoTracks: [String: LKRTCVideoTrack] = [:]
    private var remoteDescSet: [String: Bool] = [:]
    private var pendingIce: [String: [LKRTCIceCandidate]] = [:]
    private var earlyIce: [String: [LKRTCIceCandidate]] = [:]
    private var pendingOffer: [String: (String, String, String)] = [:]
    // The post-quantum media layer (CallMediaKey): one key of mine per call, one layer per peer.
    var store: FileKeyValueStore?
    private var myMediaKey: Data?
    private var pendingOfferMk: [String: String] = [:]
    private var media: [String: MediaLayer] = [:]
    private var keyIdentity: (id: String, pub: String, sk: Data, store: FileKeyValueStore)? {
        guard let i = identity, let store else { return nil }
        return (i.id, i.pub, i.sk, store)
    }
    private func mediaKey() -> Data {
        if let k = myMediaKey { return k }
        let k = CallMediaKey.newKey(); myMediaKey = k; return k
    }
    private var lastArrival: [String: Int64] = [:]
    private var meshMembers: [String] = []
    private var meshInvited: [String]?
    private var iStarted = false
    private var everConnected = false

    var active: Bool { roomId != nil }

    // MARK: join / leave

    func join(_ groupId: String, type: String, title: String, targets: [String]? = nil) {
        if TorService.enabled { Toast.shared.show("🧅 Calls unavailable with Tor, to keep your IP hidden"); return }
        guard let me = identity, roomId == nil, !CallSession.shared.active, !AppSettings.airplaneOn else { return }
        Task {
            guard await self.requestMedia(video: type == "video") else { return }
            self.stopRinging(groupId)
            let all = self.members(groupId).filter { $0 != me.id }
            self.meshInvited = targets.map { Array(Set($0 + [me.id])) } ?? self.activeCalls[groupId]?.invited
            let list = self.meshInvited?.filter { all.contains($0) } ?? all
            self.roomId = groupId
            self.title = title
            for (key, cands) in self.earlyIce where key.hasPrefix(groupId + "|") {
                self.pendingIce[String(key.dropFirst(groupId.count + 1)), default: []] += cands
                self.earlyIce[key] = nil
            }
            self.callType = type
            self.meshMembers = list
            self.joinedAt = Date()
            self.everConnected = false
            self.iStarted = self.activeCalls[groupId] == nil
            self.muted = false; self.speaker = type == "video"; self.cameraOn = type == "video"; self.minimized = false
            self.participants = [GroupCallParticipant(peerId: me.id, isMe: true, connected: true)]
            self.setUpShared(video: type == "video")
            var joinBody: [String: Any] = ["type": "group-call-join", "groupId": groupId, "callType": type]
            if let invited = self.meshInvited { joinBody["invited"] = invited }
            for p in list { _ = await self.signal(p, joinBody) }
            for p in self.meshMembers {
                if let w = self.pendingOffer.removeValue(forKey: p) {
                    await self.handleOffer(from: p, groupId: w.0, sdp: w.1, callType: w.2, mk: self.pendingOfferMk.removeValue(forKey: p))
                    self.meshMembers.removeAll { $0 == p }
                }
            }
            for p in self.meshMembers { self.connect(p, initiator: true, groupId: groupId, type: type) }
        }
    }

    func leave() {
        guard let gid = roomId, let me = identity else { return }
        let told = (meshInvited?.filter { $0 != me.id } ?? members(gid).filter { $0 != me.id }) + meshMembers
        let othersStill = participants.contains { !$0.isMe } || (activeCalls[gid]?.participants.contains { $0 != me.id } ?? false)
        let secs = joinedAt.map { Int(Date().timeIntervalSince($0)) } ?? 0
        CallLog.shared.add(CallLogEntry(id: UUID().uuidString, peerId: gid, name: title.isEmpty ? gid : title, isGroup: true,
                                        callType: callType, outgoing: iStarted, missed: !everConnected, durationSeconds: secs,
                                        ts: Int64(TrustedClock.now * 1000)))
        for p in Set(told) { Task { _ = await signal(p, ["type": "group-call-leave", "groupId": gid]) } }
        if othersStill { dismissed.insert(gid) } else { activeCalls[gid] = nil; dismissed.remove(gid) }
        for pc in pcs.values { pc.close() }
        pcs.removeAll(); audioTracks.removeAll(); videoTracks.removeAll(); remoteDescSet.removeAll()
        pendingIce.removeAll(); pendingOffer.removeAll(); remoteViews.removeAll()
        media.removeAll(); pendingOfferMk.removeAll(); myMediaKey = nil
        capturer?.stopCapture(); capturer = nil; videoSource = nil; audioSource = nil; localView = nil
        roomId = nil; meshMembers.removeAll(); meshInvited = nil; joinedAt = nil; participants = []
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func dismissBanner(_ gid: String) { dismissed.insert(gid); stopRinging(gid) }

    // A new call in one of my groups that I am not in: vibration and a notification, as long as
    // nobody declines, joins or ends it; declined by itself after 30 s, as Android.
    private func ring(_ gid: String, type: String) {
        guard roomId != gid, !dismissed.contains(gid), let name = groupName(gid) else { return }
        if ChatLock.shared.isLocked(gid) { dismissed.insert(gid); onLockedCall(gid); return }
        // Tor: no ringing for a call that could not be joined without revealing the IP (Android).
        if TorService.enabled { return }
        // Disguised and in the background: nothing gives COURA away (Android DisguiseManager check).
        if Disguise.shared.kind != nil && !Notifier.shared.appActive { return }
        guard ringing != gid else { return }
        ringing = gid
        Notifier.shared.groupCall(gid, name: name, video: type == "video")
        // Rings as a one-to-one call does (ringtone and vibration from the settings), 30 s at most.
        if !CallSession.shared.active && !active { Ringer.shared.start() }
        ringTask?.cancel()
        ringTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard let self, !Task.isCancelled, self.ringing == gid else { return }
            self.dismissBanner(gid)
        }
    }

    private func stopRinging(_ gid: String) {
        guard ringing == gid else { return }
        ringing = nil
        ringTask?.cancel(); ringTask = nil
        if !(CallSession.shared.peerId != nil && CallSession.shared.status == .ringing) { Ringer.shared.stop() }
        Notifier.shared.cancelGroupCall(gid)
    }

    // MARK: signals

    func handle(from: String, payload p: [String: Any]) {
        let type = p["type"] as? String ?? ""
        guard let gid = p["groupId"] as? String, !gid.isEmpty else { return }
        let now = Int64(TrustedClock.now * 1000)
        let ts = (p["ts"] as? NSNumber)?.int64Value ?? now
        let key = gid + "|" + from
        switch type {
        case "group-call-join":
            guard now - ts <= 30_000 else { return }
            lastArrival[key] = max(ts, lastArrival[key] ?? 0)
            handleJoin(from: from, groupId: gid, callType: p["callType"] as? String ?? "audio", invited: p["invited"] as? [String])
        case "group-offer":
            guard now - ts <= 30_000, let sdp = (p["sdp"] as? [String: Any])?["sdp"] as? String else { return }
            lastArrival[key] = max(ts, lastArrival[key] ?? 0)
            Task { await handleOffer(from: from, groupId: gid, sdp: sdp, callType: p["callType"] as? String ?? "audio", mk: p["mk"] as? String) }
        case "group-answer":
            guard now - ts <= 30_000, let sdp = (p["sdp"] as? [String: Any])?["sdp"] as? String,
                  roomId == gid, let pc = pcs[from], remoteDescSet[from] != true else { return }
            // They turned the layer on with their key: the same here before the description;
            // unreadable, that participant is dropped rather than left silent.
            if let mk = p["mk"] as? String {
                guard let ident = keyIdentity, let factory, let theirs = CallMediaKey.open(mk, from: from, identity: ident) else { removePeer(from); return }
                let layer = MediaLayer(factory: factory, sendKey: mediaKey(), receiveKey: theirs)
                layer.attach(pc)
                media[from] = layer
            }
            remoteDescSet[from] = true
            pc.setRemoteDescription(LKRTCSessionDescription(type: .answer, sdp: sdp)) { _ in
                Task { @MainActor in self.flushIce(from) }
            }
        case "group-ice-candidate":
            guard now - ts <= 30_000, let c = p["candidate"] as? [String: Any], let line = c["candidate"] as? String else { return }
            let cand = LKRTCIceCandidate(sdp: line, sdpMLineIndex: Int32((c["sdpMLineIndex"] as? NSNumber)?.intValue ?? 0), sdpMid: c["sdpMid"] as? String)
            if roomId != gid {
                if (earlyIce[key]?.count ?? 0) < 50 { earlyIce[key, default: []].append(cand) }
            } else if let pc = pcs[from], remoteDescSet[from] == true {
                pc.add(cand) { _ in }
            } else {
                pendingIce[from, default: []].append(cand)
            }
        case "group-call-leave":
            guard ts >= (lastArrival[key] ?? 0) else { return }
            earlyIce[key] = nil
            if var c = activeCalls[gid] {
                c.participants.removeAll { $0 == from }
                if c.participants.isEmpty { activeCalls[gid] = nil; dismissed.remove(gid); stopRinging(gid) } else { activeCalls[gid] = c }
            }
            if roomId == gid { removePeer(from) }
        default: break
        }
    }

    private func handleJoin(from: String, groupId: String, callType: String, invited: [String]?) {
        guard members(groupId).contains(from), let me = identity else { return }
        let chosen = invited ?? activeCalls[groupId]?.invited
        if let chosen, !chosen.contains(me.id), roomId != groupId { return }
        if var c = activeCalls[groupId] {
            if !c.participants.contains(from) { c.participants.append(from) }
            if c.invited == nil { c.invited = invited }
            activeCalls[groupId] = c
        } else {
            activeCalls[groupId] = ActiveGroupCall(groupId: groupId, callType: callType, startedBy: from, participants: [from], invited: invited)
            ring(groupId, type: callType)
        }
        if roomId == groupId, !meshMembers.contains(from) { meshMembers.append(from) }
    }

    private func handleOffer(from: String, groupId: String, sdp: String, callType: String, mk: String? = nil) async {
        guard members(groupId).contains(from), let me = identity else { return }
        if roomId != groupId { pendingOffer[from] = (groupId, sdp, callType); if let mk { pendingOfferMk[from] = mk }; return }
        if pcs[from] != nil, remoteDescSet[from] != true {
            // Glare: the smaller ID keeps its own offer.
            if me.id < from { return }
            pcs[from]?.close(); pcs[from] = nil; remoteDescSet[from] = nil
        }
        if pcs[from] == nil { connect(from, initiator: false, groupId: groupId, type: callType) }
        guard let pc = pcs[from] else { return }
        // Their media key, then mine for them: the layer is on before media flows.
        var answerKey: String?
        if let mk, let ident = keyIdentity, let factory, let theirs = CallMediaKey.open(mk, from: from, identity: ident) {
            answerKey = await CallMediaKey.seal(mediaKey(), to: from, identity: ident)
            if answerKey != nil {
                let layer = MediaLayer(factory: factory, sendKey: mediaKey(), receiveKey: theirs)
                layer.attach(pc)
                media[from] = layer
            }
        }
        let sentKey = answerKey
        remoteDescSet[from] = true
        pc.setRemoteDescription(LKRTCSessionDescription(type: .offer, sdp: sdp)) { _ in
            Task { @MainActor in
                self.flushIce(from)
                pc.answer(for: LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)) { answer, _ in
                    guard let answer else { return }
                    pc.setLocalDescription(answer) { _ in }
                    let clean = CallEngine.sanitize(answer.sdp)
                    Task { @MainActor in
                        var body: [String: Any] = ["type": "group-answer", "groupId": groupId, "sdp": ["type": "answer", "sdp": clean]]
                        if let sentKey { body["mk"] = sentKey }
                        _ = await self.signal(from, body)
                    }
                }
            }
        }
    }

    // MARK: WebRTC

    private func requestMedia(video: Bool) async -> Bool {
        guard await VoiceRecorder.permission() else { return false }
        if video, AVCaptureDevice.authorizationStatus(for: .video) != .authorized { return await AVCaptureDevice.requestAccess(for: .video) }
        return true
    }

    private func setUpShared(video: Bool) {
        if factory == nil {
            LKRTCInitializeSSL()
            factory = LKRTCPeerConnectionFactory(encoderFactory: LKRTCDefaultVideoEncoderFactory(), decoderFactory: LKRTCDefaultVideoDecoderFactory())
        }
        guard let factory else { return }
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playAndRecord, mode: video ? .videoChat : .voiceChat, options: [.allowBluetooth, .allowBluetoothA2DP])
        try? s.setActive(true)
        audioSource = factory.audioSource(with: LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        if video {
            let src = factory.videoSource()
            videoSource = src
            capturer = LKRTCCameraVideoCapturer(delegate: src)
            let preview = factory.videoTrack(with: src, trackId: "preview")
            let view = LKRTCMTLVideoView(frame: .zero)
            view.videoContentMode = .scaleAspectFill
            view.transform = CGAffineTransform(scaleX: -1, y: 1)
            preview.add(view)
            localView = view
            startCapture()
        }
        try? s.overrideOutputAudioPort(video ? .speaker : .none)
    }

    private func connect(_ peer: String, initiator: Bool, groupId: String, type: String) {
        // Fail closed: never a peer connection under Tor or in airplane mode (Android).
        guard !TorService.enabled, !AppSettings.airplaneOn, let factory, let audioSource else { return }
        pcs[peer]?.close()
        Task {
            let config = LKRTCConfiguration()
            config.iceServers = await IceServers.forCall(account: self.identity?.id ?? "")
            config.sdpSemantics = .unifiedPlan
            config.continualGatheringPolicy = .gatherContinually
            if !self.isContact(peer) || AccountSpace.current.defaults.bool(forKey: IceServers.hideIpKey) { config.iceTransportPolicy = .relay }
            let delegate = MeshDelegate(engine: self, peer: peer, groupId: groupId)
            guard self.roomId == groupId,
                  let pc = factory.peerConnection(with: config, constraints: LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil), delegate: delegate)
            else { return }
            objc_setAssociatedObject(pc, &MeshDelegate.key, delegate, .OBJC_ASSOCIATION_RETAIN)
            self.pcs[peer] = pc
            self.remoteDescSet[peer] = false
            let a = factory.audioTrack(with: audioSource, trackId: "audio-" + peer)
            a.isEnabled = !self.muted
            pc.add(a, streamIds: ["stream0"])
            self.audioTracks[peer] = a
            if type == "video", let vs = self.videoSource {
                let v = factory.videoTrack(with: vs, trackId: "video-" + peer)
                v.isEnabled = self.cameraOn
                pc.add(v, streamIds: ["stream0"])
                self.videoTracks[peer] = v
            }
            guard initiator else { return }
            let sealed: String? = self.keyIdentity != nil ? await CallMediaKey.seal(self.mediaKey(), to: peer, identity: self.keyIdentity!) : nil
            let c = LKRTCMediaConstraints(mandatoryConstraints: ["OfferToReceiveAudio": "true", "OfferToReceiveVideo": type == "video" ? "true" : "false"], optionalConstraints: nil)
            pc.offer(for: c) { sdp, _ in
                guard let sdp else { return }
                pc.setLocalDescription(sdp) { _ in }
                let clean = CallEngine.sanitize(sdp.sdp)
                Task { @MainActor in
                    var body: [String: Any] = ["type": "group-offer", "groupId": groupId, "callType": type, "sdp": ["type": "offer", "sdp": clean]]
                    if let sealed { body["mk"] = sealed }
                    _ = await self.signal(peer, body)
                }
            }
        }
    }

    fileprivate func connected(_ peer: String) {
        everConnected = true
        if let i = participants.firstIndex(where: { $0.peerId == peer }) { participants[i].connected = true }
        else { participants.append(GroupCallParticipant(peerId: peer, connected: true)) }
    }

    fileprivate func remoteVideo(_ peer: String, _ track: LKRTCVideoTrack) {
        let view = LKRTCMTLVideoView(frame: .zero)
        view.videoContentMode = .scaleAspectFill
        track.add(view)
        remoteViews[peer] = view
        connected(peer)
        if let i = participants.firstIndex(where: { $0.peerId == peer }) { participants[i].hasVideo = true }
    }

    fileprivate func removePeer(_ peer: String) {
        pcs[peer]?.close()
        pcs[peer] = nil; audioTracks[peer] = nil; videoTracks[peer] = nil; media[peer] = nil
        pendingIce[peer] = nil; remoteDescSet[peer] = nil; remoteViews[peer] = nil
        participants.removeAll { $0.peerId == peer }
    }

    private func flushIce(_ peer: String) {
        guard let pc = pcs[peer] else { return }
        for c in pendingIce[peer] ?? [] { pc.add(c) { _ in } }
        pendingIce[peer] = []
    }

    private func startCapture() {
        guard let capturer else { return }
        let position: AVCaptureDevice.Position = frontCamera ? .front : .back
        guard let device = LKRTCCameraVideoCapturer.captureDevices().first(where: { $0.position == position })
                ?? LKRTCCameraVideoCapturer.captureDevices().first else { return }
        let formats = LKRTCCameraVideoCapturer.supportedFormats(for: device)
        let format = formats.min(by: { a, b in
            let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription), db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
            return abs(Int(da.width) - 1280) + abs(Int(da.height) - 720) < abs(Int(db.width) - 1280) + abs(Int(db.height) - 720)
        }) ?? formats.first
        guard let format else { return }
        capturer.stopCapture()
        capturer.startCapture(with: device, format: format, fps: 30)
        localView?.transform = frontCamera ? CGAffineTransform(scaleX: -1, y: 1) : .identity
    }

    // MARK: controls

    func toggleMic() { muted.toggle(); audioTracks.values.forEach { $0.isEnabled = !muted } }
    func toggleSpeaker() { speaker.toggle(); try? AVAudioSession.sharedInstance().overrideOutputAudioPort(speaker ? .speaker : .none) }
    func toggleCamera() { cameraOn.toggle(); videoTracks.values.forEach { $0.isEnabled = cameraOn } }
    func switchCamera() { frontCamera.toggle(); startCapture() }

    fileprivate func signal(_ to: String, _ body: [String: Any]) async -> Bool {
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

// One connection's events, routed to the engine with the member they belong to.
private final class MeshDelegate: NSObject, LKRTCPeerConnectionDelegate {
    static var key = 0
    weak var engine: GroupCallEngine?
    let peer: String
    let groupId: String
    init(engine: GroupCallEngine, peer: String, groupId: String) { self.engine = engine; self.peer = peer; self.groupId = groupId }

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange stateChanged: LKRTCSignalingState) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didAdd stream: LKRTCMediaStream) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove stream: LKRTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: LKRTCPeerConnection) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceConnectionState) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceGatheringState) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove candidates: [LKRTCIceCandidate]) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didOpen dataChannel: LKRTCDataChannel) {}

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didGenerate candidate: LKRTCIceCandidate) {
        guard let line = CallEngine.scrub(candidate.sdp) else { return }
        let c: [String: Any] = ["sdpMid": candidate.sdpMid ?? "0", "sdpMLineIndex": candidate.sdpMLineIndex, "candidate": line]
        let peer = peer, gid = groupId
        Task { @MainActor [weak engine] in _ = await engine?.signal(peer, ["type": "group-ice-candidate", "groupId": gid, "candidate": c]) }
    }

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCPeerConnectionState) {
        let peer = peer
        Task { @MainActor [weak engine] in
            if newState == .connected { engine?.connected(peer) }
            else if newState == .failed || newState == .closed { engine?.removePeer(peer) }
        }
    }

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didAdd rtpReceiver: LKRTCRtpReceiver, streams mediaStreams: [LKRTCMediaStream]) {
        guard let track = rtpReceiver.track as? LKRTCVideoTrack else { return }
        let peer = peer
        Task { @MainActor [weak engine] in engine?.remoteVideo(peer, track) }
    }
}
