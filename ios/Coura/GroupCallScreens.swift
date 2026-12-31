import SwiftUI

// Full-screen group call (Android GroupCallScreen): black background, a video grid or the
// participants' avatars, "N participants" and the time on top, the action pill at the bottom.
struct GroupCallScreen: View {
    @ObservedObject var engine = GroupCallEngine.shared
    @EnvironmentObject var account: Account
    @State private var connected = false
    @State private var moreMenu = false
    @State private var sharing: String?

    var body: some View {
        let isVideo = engine.callType == "video"
        let hasVideo = engine.participants.contains { $0.hasVideo }
        ZStack {
            Color.black.ignoresSafeArea()
            if isVideo && hasVideo {
                let cols = engine.participants.count <= 2 ? 1 : 2
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: cols), spacing: 2) {
                        ForEach(engine.participants.prefix(8)) { p in tile(p) }
                    }
                }
                .ignoresSafeArea()
            } else {
                VStack {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 86), spacing: 16)], spacing: 16) {
                        ForEach(engine.participants) { p in avatar(p) }
                    }
                    .padding(.horizontal, 20).padding(.top, 140)
                    Spacer()
                }
            }
            if isVideo && engine.cameraOn, let local = engine.localView {
                VStack {
                    HStack {
                        Spacer()
                        VideoView(view: local).frame(width: 100, height: 150)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.35), lineWidth: 2))
                            .padding(.top, 120).padding(.trailing, 20)
                    }
                    Spacer()
                }
            }
            VStack {
                HStack(spacing: 0) {
                    Button { engine.minimized = true } label: {
                        Image("mi_close_fullscreen").renderingMode(.template).resizable().frame(width: 22, height: 22).foregroundStyle(.white)
                            .frame(width: 48, height: 48).background(Circle().fill(Color.white.opacity(0.15)))
                    }
                    VStack(spacing: 0) {
                        Text(statusText).font(roboto(15, .semibold)).foregroundStyle(.white)
                        if connected { CallTimer(since: engine.joinedAt).font(mono(12)).foregroundStyle(.white.opacity(0.7)) }
                    }
                    .frame(maxWidth: .infinity)
                    Spacer().frame(width: 40)
                }
                .padding(.horizontal, 4).padding(.top, 56)
                Spacer()
                HStack(spacing: 8) {
                    btn("mi_more_horiz", active: false) { moreMenu.toggle() }
                    if isVideo { btn(engine.cameraOn ? "ic_videocam" : "mi_videocam_off", active: engine.cameraOn) { engine.toggleCamera() } }
                    btn("mi_volume_up", active: engine.speaker) { engine.toggleSpeaker() }
                    btn(engine.muted ? "mi_mic_off" : "mi_mic", active: !engine.muted) { engine.toggleMic() }
                    Button { engine.leave() } label: {
                        Image("mi_call_end").renderingMode(.template).resizable().frame(width: 24, height: 24).foregroundStyle(.white)
                            .frame(width: 56, height: 56).background(Circle().fill(Color(hex: 0xf25f5c)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("endGroupCall")
                }
                .padding(8)
                .background(Capsule().fill(Color(hex: 0x141414).opacity(0.85)))
                .padding(.bottom, 56)
            }
            if moreMenu {
                Color.black.opacity(0.001).ignoresSafeArea().onTapGesture { moreMenu = false }
                VStack {
                    Spacer()
                    HStack {
                        VStack(alignment: .leading, spacing: 0) {
                            menuItem("ic_share_circles", "Share") { moreMenu = false; shareLink() }
                            menuItem("mi_message", "Send a message") { moreMenu = false; engine.minimized = true }
                        }
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0x1E1E1E)))
                        .padding(.leading, 24).padding(.bottom, 142)
                        Spacer()
                    }
                }
            }
        }
        .task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            connected = true
        }
        .sheet(isPresented: Binding(get: { sharing != nil }, set: { if !$0 { sharing = nil } })) {
            ActivityView(items: [sharing ?? ""]).presentationDetents([.medium, .large])
        }
    }

    private var statusText: String {
        if !connected { return String(localized: "Connecting…", bundle: AppLanguage.bundle) }
        let n = engine.participants.count
        return n == 1 ? String(localized: "1 participant", bundle: AppLanguage.bundle) : String(localized: "\(n) participants", bundle: AppLanguage.bundle)
    }

    // A call link's own link; a group's is shared from its info page.
    private func shareLink() {
        // A group's call: the group's invitation link, so someone new can join (Android).
        if let gid = engine.roomId, let g = GroupJoin.shared.groups?.group(gid) {
            Task {
                guard let link = await GroupInviteSheet.inviteLink(g, approval: false, account: account) else {
                    Toast.shared.show(String(localized: "✗ Failed to create the link", bundle: AppLanguage.bundle)); return
                }
                sharing = String(format: String(localized: "Join the group \"%@\" on Coura: %@", bundle: AppLanguage.bundle), g.name, link)
            }
            return
        }
        guard let gid = engine.roomId, let r = CallLinks.shared.link(gid), let me = engine.identity?.id else {
            Toast.shared.show(String(localized: "✗ Failed to create the link", bundle: AppLanguage.bundle)); return
        }
        let link = CallLinks.fullLink(CallLinks.code(host: me, r))
        sharing = String(format: String(localized: "Join my Coura call: %@", bundle: AppLanguage.bundle), link)
    }

    private func name(_ p: GroupCallParticipant) -> String { p.isMe ? "" : engine.nameOf(p.peerId) }

    private func avatar(_ p: GroupCallParticipant) -> some View {
        VStack(spacing: 8) {
            ProfileAvatar(id: p.peerId, name: name(p), size: 64, fontSize: 22)
                .overlay(Circle().stroke(Color.white.opacity(0.15), lineWidth: 2))
            Text(p.isMe ? String(localized: "Me", bundle: AppLanguage.bundle) : name(p)).font(roboto(12))
                .foregroundStyle(.white.opacity(0.7)).lineLimit(1).frame(maxWidth: 70)
        }
    }

    private func tile(_ p: GroupCallParticipant) -> some View {
        ZStack(alignment: .bottomLeading) {
            Color(hex: 0x111111)
            if let v = p.isMe ? engine.localView : engine.remoteViews[p.peerId] { VideoView(view: v) }
            else { ProfileAvatar(id: p.peerId, name: name(p), size: 64, fontSize: 22).frame(maxWidth: .infinity, maxHeight: .infinity) }
            Text(p.isMe ? String(localized: "You", bundle: AppLanguage.bundle) : name(p)).font(roboto(12, .medium)).foregroundStyle(.white)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.6))).padding(4)
        }
        .aspectRatio(0.85, contentMode: .fit)
        .clipped()
    }

    private func btn(_ icon: String, active: Bool, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            Image(icon).renderingMode(.template).resizable().frame(width: 22, height: 22)
                .foregroundStyle(active ? Color(hex: 0x0d1b2a) : .white)
                .frame(width: 50, height: 50).background(Circle().fill(active ? Color.white.opacity(0.95) : Color(hex: 0x3A3A3A)))
        }
        .buttonStyle(.plain)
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

// The minimized call (Android GroupCallMiniBubble), for one-to-one and group calls alike: a pill
// that can be dragged, a tap restores the call screen.
struct CallMiniBubble: View {
    let title: String
    let since: Date?
    let video: Bool
    let muted: Bool
    let cameraOn: Bool
    let onRestore: () -> Void
    let onMic: () -> Void
    let onCam: () -> Void
    let onEnd: () -> Void
    // 1 for a one-to-one call, larger for a group call (Android sizeScale 1.3).
    var sizeScale: CGFloat = 1
    @State private var offset = CGSize(width: 16, height: 120)
    @GestureState private var drag = CGSize.zero

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Palette.textWhite).frame(width: 32, height: 32).background(Circle().fill(Palette.textWhite.opacity(0.1)))
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(roboto(12, .semibold)).foregroundStyle(Palette.textWhite).lineLimit(1)
                CallTimer(since: since).font(mono(11)).foregroundStyle(Palette.textWhite.opacity(0.7))
            }
            .frame(minWidth: 60, maxWidth: 90, alignment: .leading)
            if video { mini(cameraOn ? "ic_videocam" : "mi_videocam_off", Palette.textWhite, onCam) }
            mini(muted ? "mi_mic_off" : "mi_mic", Palette.textWhite, onMic)
            mini("mi_call_end", Color(hex: 0xf25f5c), onEnd)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 28).fill(Palette.surfaceBg))
        .overlay(RoundedRectangle(cornerRadius: 28).stroke(Palette.border, lineWidth: 1.5))
        .scaleEffect(sizeScale)
        .onTapGesture(perform: onRestore)
        .offset(x: offset.width + drag.width, y: offset.height + drag.height)
        .gesture(DragGesture().updating($drag) { v, s, _ in s = v.translation }
            .onEnded { v in offset.width += v.translation.width; offset.height += v.translation.height })
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityIdentifier("callMiniBubble")
    }

    private func mini(_ icon: String, _ tint: Color, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            Image(icon).renderingMode(.template).resizable().frame(width: 15, height: 15).foregroundStyle(tint)
                .frame(width: 28, height: 28).background(Circle().fill(Palette.textWhite.opacity(0.08)))
        }
        .buttonStyle(.plain)
    }
}

// A group call going on that I am not in (Android GroupActiveCallBanner): Decline or Join.
struct GroupActiveCallBanner: View {
    let groupName: String
    let call: ActiveGroupCall
    let myId: String
    let nameOf: (String) -> String
    let onJoin: () -> Void
    let onDecline: () -> Void

    var body: some View {
        let others = call.participants.filter { $0 != myId }.map(nameOf)
        let subtitle: String = {
            switch others.count {
            case 0: return String(localized: "Nobody right now", bundle: AppLanguage.bundle)
            case 1, 2: return others.joined(separator: ", ")
            default: return String(localized: "\(others.prefix(2).joined(separator: ", ")) and \(others.count - 2) others", bundle: AppLanguage.bundle)
            }
        }()
        let kind = String(localized: call.callType == "video" ? "Video call in progress" : "Call in progress", bundle: AppLanguage.bundle)
        HStack(spacing: 10) {
            Image("ic_calls").renderingMode(.template).resizable().frame(width: 17, height: 17).foregroundStyle(Color(hex: 0x06d6a0))
                .frame(width: 34, height: 34).background(Circle().fill(Color(hex: 0x06d6a0).opacity(0.18)))
            VStack(alignment: .leading, spacing: 0) {
                Text(kind + " · " + groupName).font(roboto(13, .semibold)).foregroundStyle(Palette.textWhite).lineLimit(1)
                Text(subtitle).font(roboto(12)).foregroundStyle(Palette.textMuted).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onDecline) { Text("Decline").font(roboto(13, .semibold)).foregroundStyle(Color(hex: 0xff5555)) }
                .padding(.horizontal, 8)
            Button(action: onJoin) {
                Text("Join").font(roboto(13, .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 16).padding(.vertical, 8).background(RoundedRectangle(cornerRadius: 20).fill(Color(hex: 0x06d6a0)))
            }
            .accessibilityIdentifier("joinGroupCall")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(Palette.surfaceBg)
    }
}

// A group call ringing, over every screen but its group's own (which has the same banner).
struct GroupRingBanner: View {
    @ObservedObject var engine = GroupCallEngine.shared
    @EnvironmentObject var account: Account
    @EnvironmentObject var groups: GroupStore
    var body: some View {
        if let gid = engine.ringing, engine.viewingGroup != gid, let call = engine.activeCalls[gid],
           engine.roomId != gid, !engine.dismissed.contains(gid), let me = account.couraId {
            let name = groups.group(gid)?.name ?? ""
            GroupActiveCallBanner(groupName: name, call: call, myId: me, nameOf: engine.nameOf,
                                  onJoin: { engine.join(gid, type: call.callType, title: name) },
                                  onDecline: { engine.dismissBanner(gid) })
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .shadow(color: .black.opacity(0.25), radius: 8, y: 2)
                .padding(.horizontal, 10).padding(.top, 6)
                .onTapGesture { CallLinkSignals.shared.openChat = gid }
                .accessibilityIdentifier("groupRingBanner")
        }
    }
}

// The group call over everything, or its bubble once minimized.
struct GroupCallOverlay: View {
    @ObservedObject var engine = GroupCallEngine.shared
    var body: some View {
        if engine.active {
            if engine.minimized {
                CallMiniBubble(title: engine.title, since: engine.joinedAt, video: engine.callType == "video", muted: engine.muted,
                               cameraOn: engine.cameraOn, onRestore: { engine.minimized = false }, onMic: { engine.toggleMic() },
                               onCam: { engine.toggleCamera() }, onEnd: { engine.leave() }, sizeScale: 1.3)
            } else {
                GroupCallScreen()
            }
        }
    }
}

// The group's call menu (Android GroupChatScreen): Voice call, Video call, Choose participants.
struct GroupCallMenu: View {
    let onClose: () -> Void
    let onPick: (String) -> Void
    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.clear.contentShape(Rectangle()).onTapGesture(perform: onClose)
            VStack(alignment: .leading, spacing: 0) {
                item("audio", "ic_calls", "Voice call")
                item("video", "ic_videocam", "Video call")
                item("choose", "mo_person_search", "Choose participants")
            }
            .padding(.vertical, 8)
            .fixedSize()
            .background(RoundedRectangle(cornerRadius: 14).fill(Palette.dialogBg).shadow(color: .black.opacity(0.2), radius: 8, y: 2))
            .padding(.top, 60).padding(.trailing, 48)
        }
    }
    private func item(_ id: String, _ icon: String, _ label: LocalizedStringKey) -> some View {
        Button { onPick(id) } label: {
            HStack(spacing: 12) {
                Image(icon).renderingMode(.template).resizable().frame(width: 20, height: 20)
                Text(label).font(roboto(15))
            }
            .foregroundStyle(Palette.textWhite)
            .frame(minHeight: 48).padding(.horizontal, 12).padding(.trailing, 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("groupCall-" + id)
    }
}

// "Choose participants" (Android GroupCallSelectScreen): tick members, then call them.
struct GroupCallSelectView: View {
    let members: [String]
    let nameOf: (String) -> String
    let onBack: () -> Void
    let onStart: ([String], String) -> Void
    @State private var selected: [String] = []

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button(action: onBack) {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.textWhite)
                        .frame(width: 48, height: 48)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text("Choose participants").font(roboto(16, .semibold)).foregroundStyle(Palette.textWhite)
                    Text(String(localized: "\(selected.count) selected", bundle: AppLanguage.bundle)).font(roboto(12)).foregroundStyle(Palette.textMuted)
                }
                Spacer()
            }
            .padding(.horizontal, 4).padding(.vertical, 8)
            .background(Palette.bgDark2)
            Rectangle().fill(Palette.border).frame(height: 1)
            if members.isEmpty {
                Text("No other members").font(roboto(14)).foregroundStyle(Palette.textMuted).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(members, id: \.self) { m in
                            let on = selected.contains(m)
                            HStack(spacing: 14) {
                                ZStack {
                                    Circle().fill(on ? Palette.accentBlue : Palette.border).frame(width: 24, height: 24)
                                    if on { Image("mi_check").renderingMode(.template).resizable().frame(width: 14, height: 14).foregroundStyle(.white) }
                                }
                                ProfileAvatar(id: m, name: nameOf(m), size: 40, fontSize: 14)
                                Text(nameOf(m)).font(roboto(15, .medium)).foregroundStyle(Palette.textWhite)
                                Spacer()
                            }
                            .padding(.horizontal, 16).padding(.vertical, 12)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if on { selected.removeAll { $0 == m } }
                                else if selected.count < 74 { selected.append(m) }
                                else { Toast.shared.show(String(localized: "⚠ A COURA group call can have at most 75 participants", bundle: AppLanguage.bundle)) }
                            }
                        }
                    }
                }
                if !selected.isEmpty {
                    Rectangle().fill(Palette.border).frame(height: 1)
                    HStack {
                        Spacer()
                        startButton("ic_calls", "Voice call") { onStart(selected, "audio") }
                        Spacer()
                        startButton("ic_videocam", "Video call") { onStart(selected, "video") }
                        Spacer()
                    }
                    .padding(.horizontal, 16).padding(.vertical, 14)
                    .background(Palette.bgDark2)
                }
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
    }

    private func startButton(_ icon: String, _ label: LocalizedStringKey, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            HStack(spacing: 8) {
                Image(icon).renderingMode(.template).resizable().frame(width: 18, height: 18).foregroundStyle(Palette.accentBlue)
                Text(label).font(roboto(14, .medium)).foregroundStyle(Palette.textWhite)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .background(Capsule().fill(Palette.surfaceBg2))
        }
        .buttonStyle(.plain)
    }
}
