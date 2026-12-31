import SwiftUI

// The call in progress (Android CallManager's state for the screens): who, audio or video, its
// phase, the microphone and speaker, and the history line once it ends.
@MainActor
final class CallSession: ObservableObject {
    static let shared = CallSession()
    enum Status { case calling, ringing, connecting, connected, ended }

    @Published var peerId: String? { didSet { ring(); Ringer.updateIdleTimer() } }
    var peerName = ""
    @Published var callType = "audio"
    @Published var status: Status = .calling { didSet { ring() } }
    @Published var outgoing = true { didSet { ring() } }

    // Rings while a call comes in, only then.
    private func ring() {
        if peerId != nil && status == .ringing && !outgoing { Ringer.shared.start() } else { Ringer.shared.stop() }
    }
    @Published var muted = false
    @Published var speaker = false
    @Published var cameraOn = true
    @Published var minimized = false
    @Published var connectedAt: Date?
    // The engine (WebRTC and signaling) plugs in here.
    var onHangUp: (() -> Void)?

    var active: Bool { peerId != nil }

    func start(peer: String, type: String) {
        guard !active else { return }
        // Under Tor, calls would reveal the IP address (Android call_disabled_tor).
        if TorService.enabled { Toast.shared.show("🧅 Calls unavailable with Tor, to keep your IP hidden"); return }
        peerId = peer; callType = type; outgoing = true
        status = .calling; muted = false; speaker = type == "video"; cameraOn = type == "video"
        minimized = false; connectedAt = nil
        CallEngine.shared.call(peer: peer, type: type)
    }

    func incoming(peer: String, type: String) {
        guard !active else { return }
        peerId = peer; callType = type; outgoing = false
        status = .ringing; muted = false; speaker = type == "video"; cameraOn = type == "video"
        minimized = false; connectedAt = nil
    }

    func setConnected() {
        if status != .connected { status = .connected; connectedAt = Date() }
    }

    // Ends the call and writes its history line (Android CallLogEntity).
    func end(remote: Bool = false) {
        guard let peer = peerId else { return }
        if !remote { CallEngine.shared.hangUp() }
        let secs = connectedAt.map { Int(Date().timeIntervalSince($0)) } ?? 0
        let name = peerName.isEmpty ? peer : peerName
        CallLog.shared.add(CallLogEntry(id: UUID().uuidString, peerId: peer, name: name, callType: callType,
                                        outgoing: outgoing, missed: connectedAt == nil, durationSeconds: secs,
                                        ts: Int64(TrustedClock.now * 1000)))
        status = .ended
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, self.status == .ended else { return }
            self.peerId = nil
        }
    }

    func toggleMic() { muted.toggle(); CallEngine.shared.setMicrophone(!muted) }
    func toggleSpeaker() { speaker.toggle(); CallEngine.shared.setSpeaker(speaker) }
    func toggleCamera() { cameraOn.toggle(); CallEngine.shared.setCamera(cameraOn) }
}

// Shown above everything while a call is on: the full screen, or the small bar once minimized.
struct CallOverlay: View {
    @ObservedObject var session = CallSession.shared
    @EnvironmentObject var chats: ChatStore
    // Settings → Notifications → Full screen calls: off, the call arrives as a banner at the top.
    @AppStorage("coura.pref.callFullScreen") private var fullScreen = true
    var body: some View {
        if let peer = session.peerId {
            let name = chats.conversation(peer)?.name ?? peer
            let _ = { session.peerName = name }()
            if session.minimized {
                CallMiniBubble(title: name, since: session.connectedAt, video: session.callType == "video", muted: session.muted,
                               cameraOn: session.cameraOn, onRestore: { session.minimized = false }, onMic: { session.toggleMic() },
                               onCam: { session.toggleCamera() }, onEnd: { session.end() })
            } else if session.status == .ringing && !session.outgoing {
                if fullScreen { IncomingCallScreen(peerId: peer, name: name, video: session.callType == "video") }
                else { IncomingCallBanner(peerId: peer, name: name, video: session.callType == "video") }
            } else if session.callType == "video" {
                VideoCallScreen(peerId: peer, name: name)
            } else {
                CallScreen(peerId: peer, name: name)
            }
        }
    }
}

// An incoming call as a banner (Full screen calls off): who, Decline and Answer.
struct IncomingCallBanner: View {
    let peerId: String
    let name: String
    let video: Bool
    var body: some View {
        VStack {
            HStack(spacing: 12) {
                ProfileAvatar(id: peerId, name: name, size: 44, fontSize: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(roboto(16, .semibold)).foregroundStyle(.white).lineLimit(1)
                    (video ? Text("Incoming video call") : Text("Incoming voice call")).font(roboto(13)).foregroundStyle(.white.opacity(0.7))
                }
                Spacer()
                Button { CallSession.shared.end() } label: {
                    Image("mi_call_end").renderingMode(.template).resizable().frame(width: 22, height: 22).foregroundStyle(.white)
                        .frame(width: 46, height: 46).background(Circle().fill(Color(hex: 0xf25f5c)))
                }
                .accessibilityIdentifier("declineCall")
                Button { CallEngine.shared.answer() } label: {
                    Image(video ? "mi_videocam" : "mi_call").renderingMode(.template).resizable().frame(width: 22, height: 22).foregroundStyle(.white)
                        .frame(width: 46, height: 46).background(Circle().fill(Color(hex: 0x06d6a0)))
                }
                .accessibilityIdentifier("answerCall")
            }
            .buttonStyle(.plain)
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 18).fill(Color(hex: 0x0d1f35)))
            .shadow(color: .black.opacity(0.3), radius: 10, y: 3)
            .padding(.horizontal, 10).padding(.top, 6)
            Spacer()
        }
    }
}

// "00:12" from a start time, refreshed every second.
struct CallTimer: View {
    let since: Date?
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let s = since.map { max(0, Int(ctx.date.timeIntervalSince($0))) } ?? 0
            Text(String(format: "%02d:%02d", s / 60, s % 60))
        }
    }
}

private func statusText(_ s: CallSession.Status) -> LocalizedStringKey {
    switch s {
    case .calling: return "Calling…"
    case .ringing: return "Ringing…"
    case .connecting: return "Connecting…"
    case .connected: return "In call"
    case .ended: return "Call ended"
    }
}

// Full-screen audio call (Android CallScreen): dark blue gradient, the avatar in a double glow,
// the name in JetBrains Mono, the phase then the time, and the action pill at the bottom.
struct CallScreen: View {
    let peerId: String
    let name: String
    @ObservedObject var session = CallSession.shared

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(hex: 0x0d1f35), Color(hex: 0x0a1628)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            VStack(spacing: 0) {
                HStack {
                    MinimizeButton()
                    Spacer()
                }
                Spacer()
                ZStack {
                    Circle().fill(Color(hex: 0x2563EB).opacity(0.06)).frame(width: 140, height: 140)
                    Circle().fill(Color(hex: 0x2563EB).opacity(0.12)).frame(width: 120, height: 120)
                    ProfileAvatar(id: peerId, name: name, size: 100, fontSize: 38)
                }
                Text(name).font(mono(28, .bold)).kerning(4).foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.5)
                    .padding(.top, 28).padding(.horizontal, 16)
                Text(statusText(session.status)).font(roboto(14)).foregroundStyle(.white.opacity(0.5)).padding(.top, 10)
                    .accessibilityIdentifier("callStatus")
                if session.status == .connected {
                    CallTimer(since: session.connectedAt).font(mono(21, .medium)).foregroundStyle(.white.opacity(0.85)).padding(.top, 6)
                }
                Spacer()
                HStack(spacing: 14) {
                    CallActionButton(icon: session.muted ? "mi_mic_off" : "mi_mic", active: !session.muted) { session.toggleMic() }
                    CallActionButton(icon: "mi_volume_up", active: session.speaker) { session.toggleSpeaker() }
                    EndCallButton()
                }
                .padding(10)
                .background(Capsule().fill(Color(hex: 0x141414).opacity(0.85)))
                .padding(.bottom, 24)
            }
            .padding(.bottom, 36)
        }
    }
}

struct MinimizeButton: View {
    var body: some View {
        Button { CallSession.shared.minimized = true } label: {
            Image("mi_close_fullscreen").renderingMode(.template).resizable().frame(width: 24, height: 24).foregroundStyle(.white)
                .frame(width: 52, height: 52).background(Circle().fill(Color.black.opacity(0.2)))
        }
        .accessibilityLabel(Text("Minimize"))
        .padding(16)
    }
}

struct CallActionButton: View {
    let icon: String
    let active: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(icon).renderingMode(.template).resizable().frame(width: 28, height: 28)
                .foregroundStyle(active ? Color(hex: 0x1a1a1a) : .white)
                .frame(width: 64, height: 64)
                .background(Circle().fill(active ? Color.white.opacity(0.95) : Color.white.opacity(0.12)))
        }
        .buttonStyle(.plain)
    }
}

struct EndCallButton: View {
    var body: some View {
        Button { CallSession.shared.end() } label: {
            Image("mi_call_end").renderingMode(.template).resizable().frame(width: 28, height: 28).foregroundStyle(.white)
                .frame(width: 64, height: 64).background(Circle().fill(Color(hex: 0xf25f5c)))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("endCall")
    }
}

// An incoming call (Android IncomingCallActivity): who calls, audio or video, decline or answer.
struct IncomingCallScreen: View {
    let peerId: String
    let name: String
    let video: Bool
    @ObservedObject var session = CallSession.shared
    @ObservedObject private var photos = ProfilePhotos.shared

    var body: some View {
        // "Neither name nor content" (notification settings): the caller stays hidden here too.
        let hidden = AccountSpace.current.defaults.string(forKey: "coura.pref.notifContent") == "none"
        let shown = hidden ? "COURA" : name
        VStack(spacing: 0) {
            Spacer().frame(height: 32)
            ZStack {
                Circle().fill(Color(hex: 0x1f2a3a))
                if !hidden, let img = photos.image(peerId) {
                    Image(uiImage: img).resizable().scaledToFill().frame(width: 120, height: 120).clipShape(Circle())
                } else {
                    Text(shown.prefix(1).uppercased()).font(roboto(48, .semibold)).foregroundStyle(.white)
                }
            }
            .frame(width: 120, height: 120)
            Text(shown).font(roboto(28, .semibold)).foregroundStyle(.white).multilineTextAlignment(.center)
                .padding(.top, 24)
            (video ? Text("Incoming video call") : Text("Incoming voice call")).font(roboto(16)).foregroundStyle(.white.opacity(0.7))
                .padding(.top, 8)
            Spacer()
            HStack(spacing: 0) {
                Spacer()
                actionButton("mi_call_end", Color(hex: 0xE53935), "Decline", id: "declineCall") { session.end() }
                Spacer()
                actionButton("mi_call", Color(hex: 0x2E7D32), "Reply", id: "answerCall") { CallEngine.shared.answer() }
                Spacer()
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 48)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(hex: 0x0d1117).ignoresSafeArea())
    }

    private func actionButton(_ icon: String, _ color: Color, _ label: LocalizedStringKey, id: String, _ tap: @escaping () -> Void) -> some View {
        VStack(spacing: 8) {
            Button(action: tap) {
                Image(icon).renderingMode(.template).resizable().frame(width: 32, height: 32).foregroundStyle(.white)
                    .frame(width: 72, height: 72).background(Circle().fill(color))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(id)
            Text(label).font(roboto(14)).foregroundStyle(.white)
        }
    }
}

// A WebRTC video view (local camera or the other side), from the engine.
struct VideoView: UIViewRepresentable {
    let view: UIView
    func makeUIView(context: Context) -> UIView {
        let host = UIView()
        host.backgroundColor = .black
        host.clipsToBounds = true
        attach(view, to: host)
        return host
    }
    func updateUIView(_ host: UIView, context: Context) {
        if view.superview !== host { attach(view, to: host) }
    }
    private func attach(_ v: UIView, to host: UIView) {
        v.removeFromSuperview()
        v.frame = host.bounds
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.addSubview(v)
    }
}

// Full-screen video call (Android VideoCallScreen): the other side full size and my camera in
// the corner (a tap swaps them), the name and phase on top, the action pill at the bottom; a tap
// on the screen hides or shows the controls.
struct VideoCallScreen: View {
    let peerId: String
    let name: String
    @ObservedObject var session = CallSession.shared
    @ObservedObject var engine = CallEngine.shared
    @State private var controls = true
    @State private var swapped = false
    @State private var moreMenu = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            Group {
                if session.status != .connected {
                    if session.cameraOn, let local = engine.localView { VideoView(view: local) } else { avatarFill }
                } else {
                    let bigLocal = swapped
                    if bigLocal { if session.cameraOn, let local = engine.localView { VideoView(view: local) } else { avatarFill } }
                    else if let remote = engine.remoteView, engine.remoteVideo { VideoView(view: remote) } else { avatarFill }
                }
            }
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .onTapGesture { withAnimation { controls.toggle() } }
            if session.status == .connected {
                let smallView: UIView? = swapped ? (engine.remoteVideo ? engine.remoteView : nil) : (session.cameraOn ? engine.localView : nil)
                if let smallView {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            ZStack(alignment: .topTrailing) {
                                VideoView(view: smallView)
                                if !swapped {
                                    Button { engine.switchCamera() } label: {
                                        Image("mi_flip_camera_android").renderingMode(.template).resizable().frame(width: 20, height: 20)
                                            .foregroundStyle(.white).frame(width: 38, height: 38)
                                            .background(Circle().fill(Color.black.opacity(0.55)))
                                    }
                                    .padding(8)
                                }
                            }
                            .frame(width: controls ? 175 : 110, height: controls ? 280 : 150)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.35), lineWidth: 2))
                            .onTapGesture { swapped.toggle() }
                            .padding(.trailing, 16).padding(.bottom, controls ? 120 : 8)
                        }
                    }
                }
            }
            VStack(spacing: 0) {
                if controls {
                    VStack(spacing: 4) {
                        Text(name).font(mono(21, .bold)).kerning(3).foregroundStyle(.white).lineLimit(1)
                        Text(session.status == .calling ? "Video calling…" : statusTextKey).font(roboto(13)).foregroundStyle(.white.opacity(0.7))
                        if session.status == .connected {
                            CallTimer(since: session.connectedAt).font(mono(14)).foregroundStyle(.white.opacity(0.8))
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 48).padding(.bottom, 20)
                    .background(LinearGradient(colors: [Color.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom))
                    .transition(.opacity)
                }
                Spacer()
                if controls {
                    HStack(spacing: 8) {
                        VideoActionButton(icon: "mi_more_horiz", active: false) { moreMenu.toggle() }
                        VideoActionButton(icon: session.cameraOn ? "ic_videocam" : "mi_videocam_off", active: session.cameraOn) { session.toggleCamera() }
                        VideoActionButton(icon: "mi_volume_up", active: session.speaker) { session.toggleSpeaker() }
                        VideoActionButton(icon: session.muted ? "mi_mic_off" : "mi_mic", active: !session.muted) { session.toggleMic() }
                        Button { session.end() } label: {
                            Image("mi_call_end").renderingMode(.template).resizable().frame(width: 22, height: 22).foregroundStyle(.white)
                                .frame(width: 56, height: 56).background(Circle().fill(Color(hex: 0xf25f5c)))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("endCall")
                    }
                    .padding(8)
                    .background(Capsule().fill(Color(hex: 0x141414).opacity(0.85)))
                    .padding(.bottom, 12)
                    .transition(.opacity)
                }
            }
            VStack {
                HStack {
                    Button { session.minimized = true } label: {
                        Image("mi_close_fullscreen").renderingMode(.template).resizable().frame(width: 22, height: 22).foregroundStyle(.white)
                            .frame(width: 48, height: 48).background(Circle().fill(Color.black.opacity(0.4)))
                    }
                    .padding(16)
                    Spacer()
                }
                Spacer()
            }
            if moreMenu {
                Color.black.opacity(0.001).ignoresSafeArea().onTapGesture { moreMenu = false }
                VStack {
                    Spacer()
                    HStack {
                        VStack(alignment: .leading, spacing: 0) {
                            menuItem("mi_flip_camera_android", "Switch camera") { moreMenu = false; engine.switchCamera() }
                            menuItem("mi_message", "Send a message") { moreMenu = false; session.minimized = true }
                        }
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0x1E1E1E)))
                        .padding(.leading, 24).padding(.bottom, 110)
                        Spacer()
                    }
                }
            }
        }
    }

    private var statusTextKey: LocalizedStringKey {
        switch session.status {
        case .calling: return "Calling…"
        case .ringing: return "Ringing…"
        case .connecting: return "Connecting…"
        case .connected: return "In call"
        case .ended: return "Call ended"
        }
    }

    private var avatarFill: some View {
        ZStack { Color(hex: 0x111111); ProfileAvatar(id: peerId, name: name, size: 96, fontSize: 32) }
    }

    private func menuItem(_ icon: String, _ label: LocalizedStringKey, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            HStack(spacing: 12) {
                Image(icon).renderingMode(.template).resizable().frame(width: 20, height: 20)
                Text(label).font(roboto(14))
            }
            .foregroundStyle(.white).padding(.horizontal, 16).padding(.vertical, 12)
        }
        .buttonStyle(.plain)
    }
}

struct VideoActionButton: View {
    let icon: String
    let active: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(icon).renderingMode(.template).resizable().frame(width: 22, height: 22)
                .foregroundStyle(active ? Color(hex: 0x0d1b2a) : .white)
                .frame(width: 50, height: 50)
                .background(Circle().fill(active ? Color.white.opacity(0.95) : Color.white.opacity(0.12)))
        }
        .buttonStyle(.plain)
    }
}
