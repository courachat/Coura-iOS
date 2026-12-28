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
            Text(label).font(roboto(15, .medium)).foregroundStyle(ink.opacity(message.opened == true ? 0.7 : 1))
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
        if let u = f.localURL { try? FileManager.default.removeItem(at: u) }
        f.local = nil; f.url = nil; f.key = nil; f.inline = nil
        chats.setFile(f, message: m.id, peer: peer)
    }
}
