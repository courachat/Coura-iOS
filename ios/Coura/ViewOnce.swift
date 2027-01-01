import SwiftUI
import AVKit

// View-once messages (Android ViewOnceBubble / ViewOnceScreen / ViewOnceToggleBadge): a photo,
// video or voice message sent with "isViewOnce"; the recipient opens it once, full screen, then its
// file goes from the phone and the bubble says "Opened". The sender can never open it again, and
// learns it was opened from {"isViewOnceOpenedReceipt", "messageId"} (only with read receipts on).

// The "1" in the writing bar: on, the next photo, video or voice message is view-once.
struct ViewOnceToggleBadge: View {
    let isOn: Bool
    let onToggle: () -> Void
    var body: some View {
        ZStack {
            if isOn {
                Circle().fill(Palette.accentBlue)
            } else {
                Circle().trim(from: 0, to: 0.5).stroke(Palette.textMuted, lineWidth: 1.3).rotationEffect(.degrees(-90))
                Circle().trim(from: 0.5, to: 1).stroke(Palette.textMuted, style: StrokeStyle(lineWidth: 1.3, dash: [2.5, 2.5])).rotationEffect(.degrees(-90))
            }
            Text("1").font(.system(size: 12, weight: .bold)).foregroundStyle(isOn ? .white : Palette.textMuted)
        }
        .frame(width: 26, height: 26)
        .contentShape(Circle())
        .onTapGesture(perform: onToggle)
        .accessibilityIdentifier("viewOnceToggle")
    }
}

// The bubble: no preview at all, only what it is, or "Opened".
struct ViewOnceBubble: View {
    let message: ChatStore.Message
    let file: Attachment
    let onOpen: () -> Void
    // A channel post shows its own time under it.
    var showTime = true

    private var label: LocalizedStringKey {
        if message.opened == true { return "Opened" }
        switch file.kind {
        case "video": return "View-once video"
        case "audio": return "View-once voice message"
        case "audiofile": return "View-once audio"
        default: return "View-once photo"
        }
    }

    var body: some View {
        let ink: Color = message.sent ? .white : Palette.textWhite
        let opened = message.opened == true
        // Still going out (or failed to): the upload circle in place of the "1", never a preview.
        let uploading = message.sent && (message.status == "sending" || message.status == "error")
        let failed = message.status == "error"
        VStack(alignment: .trailing, spacing: 0) {
            HStack(spacing: 5) {
                if uploading {
                    UploadCircle(messageId: message.id, failed: failed, size: 30, iconSize: 16, onRetry: onOpen)
                } else if opened {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 15)).foregroundStyle(ink.opacity(0.7))
                        .frame(width: 30, height: 30).background(Circle().fill(ink.opacity(0.18)))
                } else {
                    // Half solid, half dashed: the same ring as the writing bar's view-once toggle.
                    ZStack {
                        Circle().trim(from: 0, to: 0.5).stroke(ink, lineWidth: 1.1).rotationEffect(.degrees(-90))
                        Circle().trim(from: 0.5, to: 1).stroke(ink, style: StrokeStyle(lineWidth: 1.1, dash: [2, 2])).rotationEffect(.degrees(-90))
                        Text("1").font(roboto(11, .bold)).foregroundStyle(ink)
                    }
                    .frame(width: 22, height: 22)
                }
                // The title already says "view once"; opened, in italics and fainter.
                Text(label).font(roboto(13)).italic(opened).foregroundStyle(ink.opacity(opened ? 0.55 : 0.75))
            }
            .padding(.leading, 10).padding(.trailing, 12).padding(.top, 8)
            if showTime { HStack(spacing: 2) {
                Text(failed && uploading ? String(localized: "ctx.upload.failedShort", bundle: AppLanguage.bundle) : messageTime(message.ts))
                    .font(roboto(11)).foregroundStyle(ink.opacity(0.55))
                if message.sent && !uploading { Tick(status: message.status) }
            }
            .padding(.horizontal, 7).padding(.bottom, 3) }
        }
        .padding(.bottom, showTime ? 0 : 8)
        .frame(maxWidth: 220, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { if !uploading && !opened { onOpen() } }
        .accessibilityIdentifier("viewOnceBubble")
    }
}

// Opened once, full screen; closing it takes the file away for good.
struct ViewOnceView: View {
    let url: URL
    let kind: String
    // An audio file's name, shown in its bubble.
    var name: String? = nil
    // Who sent it: the avatar of its voice bubble (Android VoiceMessagePlayer).
    var senderId: String = ""
    var senderName: String = ""
    let onClose: () -> Void
    @State private var player: AVPlayer?
    // A voice played from a copy in the media folder, gone when this closes.
    @State private var voiceCopy: String?
    private let voiceId = "vo-" + UUID().uuidString

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            Group {
                if kind == "image", let d = try? Data(contentsOf: url), let img = UIImage(data: d) {
                    Image(uiImage: img).resizable().scaledToFit()
                } else if kind == "audio" {
                    // A recorded voice: the conversation's voice bubble (waveform, avatar), floating on
                    // black, with no time (Android VoiceMessagePlayer in ViewOnceScreen).
                    if let local = voiceCopy {
                        VoiceBubble(message: ChatStore.Message(id: voiceId, text: "", ts: 0, sent: false, status: "delivered",
                                                               file: Attachment(kind: "audio", name: "voice.aac", mime: "audio/aac", size: 0, url: nil, key: nil,
                                                                                inline: nil, local: local, duration: nil, width: nil, height: nil)),
                                    file: Attachment(kind: "audio", name: "voice.aac", mime: "audio/aac", size: 0, url: nil, key: nil,
                                                     inline: nil, local: local, duration: nil, width: nil, height: nil),
                                    avatarId: senderId, avatarName: senderName, onDownload: {}, showTime: false)
                            .padding(.horizontal, 8).padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 16).fill(Palette.bubbleReceived))
                            .frame(maxWidth: 320)
                    }
                } else if kind == "audiofile" {
                    // Same received bubble as in the conversation, floating on black (Android).
                    ViewOnceAudio(url: url, name: name)
                } else if let player {
                    VideoPlayer(player: player)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack {
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 20, weight: .medium)).foregroundStyle(.white).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("viewOnceClose")
                Spacer()
                Text("View once").font(roboto(12)).foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Capsule().fill(Color.black.opacity(0.6)))
                    .padding(16)
            }
        }
        .onAppear {
            if kind == "audio", voiceCopy == nil, let d = try? Data(contentsOf: url) {
                voiceCopy = FileTransfer.store(d, id: voiceId, ext: url.pathExtension.isEmpty ? "aac" : url.pathExtension)
            }
            guard kind == "video" else { return }
            try? AVAudioSession.sharedInstance().setCategory(.playback)
            let p = AVPlayer(url: url)
            player = p
            p.play()
        }
        // Played to the end: closed, and gone (Android setOnCompletionListener).
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)) { n in
            if let item = n.object as? AVPlayerItem, item === player?.currentItem { onClose() }
        }
        .onDisappear {
            player?.pause()
            if VoicePlayer.shared.playingId == voiceId { VoicePlayer.shared.stop() }
            if let c = voiceCopy { FileTransfer.remove(c); voiceCopy = nil }
        }
    }
}

// View-once files of channel and room posts (Android ChannelMedia view-once): opened once by a
// reader, then gone from this phone; in a room its author learns it was opened ("opened").
@MainActor
enum ChannelViewOnce {
    struct Shown: Identifiable { let post: String; let index: Int; let url: URL; let kind: String; var id: String { post + "-" + String(index) } }

    // True when the file is view-once (handled here, whatever happened).
    static func open(_ cid: String, post p: ChannelPost, index i: Int, mine: Bool, show: @escaping (URL, String) -> Void) -> Bool {
        guard i < p.files.count, p.files[i].viewOnce == true else { return false }
        let f = p.files[i]
        if mine || f.opened == true { return true }
        if let u = f.localURL, FileManager.default.fileExists(atPath: u.path) { show(u, f.kind); return true }
        MediaDownloads.shared.fetch(f, message: p.id + "-" + String(i)) { done in
            guard var c = ChannelStore.shared.channel(cid), let pi = c.posts.firstIndex(where: { $0.id == p.id }), i < c.posts[pi].files.count else { return }
            c.posts[pi].files[i] = done
            ChannelStore.shared.upsert(c)
            if let u = done.localURL { show(u, done.kind) }
        }
        return true
    }

    // Closed: the file leaves this phone, the post says "Opened"; in a room, its author is told.
    static func closed(_ cid: String, _ s: Shown) {
        guard var c = ChannelStore.shared.channel(cid), let pi = c.posts.firstIndex(where: { $0.id == s.post }), s.index < c.posts[pi].files.count else { return }
        var f = c.posts[pi].files[s.index]
        if let n = f.local { FileTransfer.remove(n) }
        f.local = nil; f.url = nil; f.key = nil; f.opened = true
        c.posts[pi].files[s.index] = f
        ChannelStore.shared.upsert(c)
        if c.isRoom { ChannelViews.markOpened(cid, post: s.post) }
    }
}

@MainActor
enum ViewOnce {
    static let kinds: Set<String> = ["image", "video", "audio", "audiofile"]

    // Opened by the recipient: marked here, the sender told (read receipts on), the file gone once closed.
    static func markOpened(_ m: ChatStore.Message, peer: String, chats: ChatStore, account: Account) {
        guard m.opened != true else { return }
        chats.setOpened(m.id, peer: peer)
        guard AccountSpace.current.defaults.bool(forKey: "coura.pref.readReceipts"),
              let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        let text = jsonString(["isViewOnceOpenedReceipt": true, "messageId": m.id])
        let store = account.store
        Task { _ = try? await Messenger.sendText(text, to: peer, myId: id, myPubkeyHex: pub, privkey: sk, store: store, relays: RelayPool()) }
    }

    static func discard(_ m: ChatStore.Message, peer: String, chats: ChatStore) {
        guard var f = m.file else { return }
        if let n = f.local { FileTransfer.remove(n) }
        f.local = nil; f.url = nil; f.key = nil; f.inline = nil
        chats.setFile(f, message: m.id, peer: peer)
    }
}

// "Disguise my voice" for this message only, next to the view-once badge (Android
// VoiceDisguiseToggleBadge): filled when on, outlined and muted when off.
struct VoiceDisguiseToggleBadge: View {
    let isOn: Bool
    let onToggle: () -> Void
    var body: some View {
        Image("mo_record_voice_over").renderingMode(.template).resizable().frame(width: 15, height: 15)
            .foregroundStyle(isOn ? .white : Palette.textMuted)
            .frame(width: 26, height: 26)
            .background(Circle().fill(isOn ? Palette.accentBlue : .clear))
            .overlay(Circle().stroke(isOn ? .clear : Palette.textMuted, lineWidth: 1.3))
            .contentShape(Circle())
            .onTapGesture(perform: onToggle)
            .accessibilityIdentifier("voiceDisguiseBadge")
    }
}

// A view-once voice message or audio file, played here only (its own player, not the chat's).
private struct ViewOnceAudio: View {
    let url: URL
    let name: String?
    @State private var player: AVAudioPlayer?
    @State private var playing = false
    @State private var progress: Double = 0
    @State private var current = 0
    private let tick = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()
    var body: some View {
        HStack(spacing: 10) {
            Button {
                guard let p = player else { return }
                if p.isPlaying { p.pause(); playing = false } else { p.play(); playing = true }
            } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill").font(.system(size: 18)).foregroundStyle(.white)
                    .frame(width: 40, height: 40).background(Circle().fill(Palette.accentBlue))
            }
            .buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 4) {
                if let name { Text(name).font(roboto(13, .medium)).foregroundStyle(Palette.textWhite).lineLimit(1) }
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Palette.textMuted.opacity(0.3)).frame(height: 4)
                        Capsule().fill(Palette.accentBlue).frame(width: g.size.width * progress, height: 4)
                    }
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onEnded { v in
                        guard let p = player, p.duration > 0 else { return }
                        let f = min(max(v.location.x / max(g.size.width, 1), 0), 1)
                        p.currentTime = f * p.duration; progress = f; current = Int(p.currentTime)
                    })
                }
                .frame(height: 16)
                Text(String(format: "%d:%02d", current / 60, current % 60)).font(roboto(11)).foregroundStyle(Palette.textMuted)
            }
            .frame(width: 180)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 16).fill(Palette.bubbleReceived))
        .onAppear {
            try? AVAudioSession.sharedInstance().setCategory(.playback)
            player = try? AVAudioPlayer(contentsOf: url)
            player?.prepareToPlay()
            player?.play(); playing = player != nil
        }
        .onDisappear { player?.stop() }
        .onReceive(tick) { _ in
            guard let p = player else { return }
            if p.duration > 0 { progress = p.currentTime / p.duration }
            current = Int(p.currentTime)
            if playing && !p.isPlaying { playing = false }
        }
    }
}
