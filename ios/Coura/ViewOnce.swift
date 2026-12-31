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
        HStack(spacing: 10) {
            ZStack {
                if message.opened == true {
                    Image(systemName: "checkmark.circle").font(.system(size: 22)).foregroundStyle(ink.opacity(0.7))
                } else {
                    Circle().stroke(ink, style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
                    Text("1").font(.system(size: 13, weight: .bold)).foregroundStyle(ink)
                }
            }
            .frame(width: 26, height: 26)
            // Opened: in italics, fainter (Android ViewOnceBubble).
            Text(label).font(roboto(15, .medium)).italic(message.opened == true).foregroundStyle(ink.opacity(message.opened == true ? 0.55 : 0.75))
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: 220, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .accessibilityIdentifier("viewOnceBubble")
    }
}

// Opened once, full screen; closing it takes the file away for good.
struct ViewOnceView: View {
    let url: URL
    let kind: String
    let onClose: () -> Void
    @State private var player: AVPlayer?

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            Group {
                if kind == "image", let d = try? Data(contentsOf: url), let img = UIImage(data: d) {
                    Image(uiImage: img).resizable().scaledToFit()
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
            guard kind != "image" else { return }
            try? AVAudioSession.sharedInstance().setCategory(.playback)
            let p = AVPlayer(url: url)
            player = p
            p.play()
        }
        .onDisappear { player?.pause() }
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
