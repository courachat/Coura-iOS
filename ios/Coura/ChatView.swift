import SwiftUI

// One conversation, as Android's ChatScreen: the header (back, avatar, name, call, menu), the
// message area with COURA's default background, the encryption notice, day labels, bubbles
// ("classic" shape, 16 sp text, time and ticks), and the writing bar.
struct ChatView: View {
    let peerId: String
    var onContactInfo: () -> Void = {}
    @EnvironmentObject var account: Account
    @EnvironmentObject var chats: ChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var showMenu = false
    @State private var showClear = false
    @State private var showAddContact = false

    var body: some View {
        let conv = chats.conversation(peerId)
        VStack(spacing: 0) {
            ChatHeader(peerId: peerId, name: conv?.name ?? peerId, onBack: { dismiss() },
                       onContactInfo: onContactInfo, onMenu: { showMenu = true })
            Divider().overlay(Palette.border)
            // The writing bar floats on the chat background, as on Android.
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            EncryptionBanner().padding(.top, 8)
                            ForEach(Array(groupedByDay(conv?.messages ?? []).enumerated()), id: \.offset) { _, day in
                                DayLabel(text: day.label)
                                ForEach(day.messages) { m in
                                    MessageBubble(message: m).id(m.id)
                                        .accessibilityElement(children: .combine)
                                        .accessibilityIdentifier(m.sent ? "bubbleSent" : "bubbleReceived")
                                }
                            }
                        }
                        .padding(.bottom, 8)
                    }
                    .onAppear { if let last = conv?.messages.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                    .onChange(of: conv?.messages.count ?? 0) { _ in
                        if let last = chats.conversation(peerId)?.messages.last {
                            withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                }
                InputBar(text: $draft, onSend: send)
            }
        }
        // The wallpaper under the whole screen, from its very top, as Android paints it; the header stays solid.
        .background(ChatBackground().ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { chats.markRead(peerId) }
        .overlay {
            if showMenu {
                ChatMenu(known: (conv?.name ?? peerId) != peerId, muted: conv?.isMuted ?? false,
                         onClose: { showMenu = false }) { id in
                    showMenu = false
                    switch id {
                    case "contact":
                        if (conv?.name ?? peerId) != peerId { onContactInfo() } else { showAddContact = true }
                    case "clear": showClear = true
                    case "mute": chats.setMuted(!(conv?.isMuted ?? false), peer: peerId)
                    default: break
                    }
                }
            }
            if showClear { ClearContentDialog(peerId: peerId, onClose: { showClear = false }) }
            if showAddContact { ContactDialog(prefillId: peerId, onClose: { showAddContact = false }) }
        }
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        draft = ""
        let msgId = UUID().uuidString.lowercased()
        chats.add(.init(id: msgId, text: text, ts: Int64(Date().timeIntervalSince1970 * 1000), sent: true, status: "sending"), peer: peerId)
        Task {
            do {
                _ = try await Messenger.sendText(text, to: peerId, myId: id, myPubkeyHex: pub, privkey: sk,
                                                 store: account.store, relays: RelayPool(), messageId: msgId)
                chats.setStatus("sent", message: msgId, peer: peerId)
            } catch {
                chats.setStatus("error", message: msgId, peer: peerId)
            }
        }
    }

    private struct Day { let label: String; let messages: [ChatStore.Message] }
    private func groupedByDay(_ messages: [ChatStore.Message]) -> [Day] {
        var days: [Day] = []
        let cal = Calendar.current
        for m in messages {
            let date = Date(timeIntervalSince1970: TimeInterval(m.ts) / 1000)
            let label = cal.isDateInToday(date) ? "Today" : cal.isDateInYesterday(date) ? "Yesterday"
                : DateFormatter.localizedString(from: date, dateStyle: .long, timeStyle: .none)
            if let last = days.last, last.label == label {
                days[days.count - 1] = Day(label: label, messages: last.messages + [m])
            } else {
                days.append(Day(label: label, messages: [m]))
            }
        }
        return days
    }
}

struct ChatHeader: View {
    let peerId: String
    let name: String
    let onBack: () -> Void
    var onContactInfo: () -> Void = {}
    var onMenu: () -> Void = {}
    var body: some View {
        HStack(spacing: 0) {
            Button(action: onBack) {
                Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
            }
            .accessibilityIdentifier("back")
            // Avatar and name open the contact info, as on Android.
            HStack(spacing: 0) {
                ProfileAvatar(id: peerId, name: name, size: 40, fontSize: 16)
                Text(name).font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite)
                    .lineLimit(1).padding(.leading, 12)
                Spacer()
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onContactInfo)
            .accessibilityIdentifier("chatTitle")
            Image("ic_calls").renderingMode(.template).resizable().frame(width: 24, height: 24)
                .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
            Button(action: onMenu) {
                Image(systemName: "ellipsis").rotationEffect(.degrees(90)).font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
            }
            .accessibilityIdentifier("chatMenu")
        }
        .padding(.horizontal, 4).padding(.vertical, 4)
        .background(Palette.bgDark2.ignoresSafeArea(edges: .top))
    }
}

// COURA's default wallpaper ("coura", as Android's channelBackground): blue, covered with line
// drawings of mixed sizes. The 480 pt tile (coura_motifs) is the exact pattern Android lays out
// (same seed and placement, see layoutChannelMotifs), repeated edge to edge.
struct ChatBackground: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let dark = scheme == .dark
        let ink = dark ? Color(hex: 0x5B8FD6, alpha: 0.05) : Color(hex: 0x8DBDEB, alpha: 0.13)
        // The tile goes in as a symbol, tinted by foregroundStyle (a resolved image's own shading
        // is ignored for this vector asset).
        Canvas { ctx, size in
            guard let tile = ctx.resolveSymbol(id: 0) else { return }
            let side: CGFloat = 480
            var y: CGFloat = 0
            while y < size.height {
                var x: CGFloat = 0
                while x < size.width {
                    ctx.draw(tile, in: CGRect(x: x, y: y, width: side, height: side))
                    x += side
                }
                y += side
            }
        } symbols: {
            Image("coura_motifs").renderingMode(.template).resizable()
                .foregroundStyle(ink).frame(width: 480, height: 480).tag(0)
        }
        .background(dark ? Color(hex: 0x0E1A2B) : Color(hex: 0xE5F1FC))
        .clipped()
    }
}

struct EncryptionBanner: View {
    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "lock").font(.system(size: 12))
            Text("End-to-end encrypted conversation. Only the people in this conversation can read your messages.")
                .font(roboto(13, .medium)).multilineTextAlignment(.center)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10).fill(Palette.appAccent.opacity(0.25)))
        .padding(.horizontal, 32)
    }
}

struct DayLabel: View {
    let text: String
    var body: some View {
        Text(LocalizedStringKey(text)).font(roboto(13, .semibold)).foregroundStyle(.white)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Capsule().fill(Palette.appAccent.opacity(0.25)))
            .padding(.vertical, 6)
    }
}

// "Classic" bubble: 8 dp corners, the bottom one on the sender's side nearly square (2 dp).
struct MessageBubble: View {
    let message: ChatStore.Message
    // In a group: who wrote a received message, in their bright color (13 pt bold, as Android),
    // with their avatar beside the bubble. Inside a run from the same member the avatar keeps its
    // place but is not drawn, so the bubbles stay aligned.
    var senderName: String? = nil
    var senderColor: Color = .clear
    var avatarId: String? = nil
    var showSender = true
    @EnvironmentObject var settings: AppSettings
    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            if message.sent { Spacer(minLength: 60) }
            if !message.sent, let avatarId {
                ProfileAvatar(id: avatarId, name: senderName ?? "", size: 32)
                    .opacity(showSender ? 1 : 0)
                    .padding(.top, 4).padding(.trailing, 6)
            }
            BubbleLayout {
                if let senderName, !message.sent, showSender {
                    Text(senderName).font(roboto(13, .bold)).foregroundStyle(senderColor).lineLimit(1)
                }
                Text(message.text)
                    .font(roboto(MessageFontSize.size(settings.messageFontSize)))
                    .foregroundStyle(message.sent ? .white : Palette.textWhite)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 4) {
                    Text(formatTimestamp(message.ts)).font(roboto(12))
                        .foregroundStyle(message.sent ? Color.white.opacity(0.75) : Palette.textMuted)
                    if message.sent { Tick(status: message.status) }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(UnevenRoundedRectangle(
                topLeadingRadius: 8,
                bottomLeadingRadius: message.sent ? 8 : 2,
                bottomTrailingRadius: message.sent ? 2 : 8,
                topTrailingRadius: 8
            ).fill(message.sent ? Palette.bubbleSent : Palette.bubbleReceived))
            // Same maximum width as Android's bubbles (305 dp).
            .frame(maxWidth: 305, alignment: message.sent ? .trailing : .leading)
            if !message.sent { Spacer(minLength: 60) }
        }
        .padding(.horizontal, 12)
    }
}

// A bubble's content: the lines stacked, the text at the start, the last one (time and ticks) at the
// end; as wide as its widest line, never wider than offered, so a long text wraps.
struct BubbleLayout: Layout {
    var spacing: CGFloat = 2
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) }
        let width = min(sizes.map(\.width).max() ?? 0, proposal.width ?? .infinity)
        let height = sizes.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, sizes.count - 1))
        return CGSize(width: width, height: height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for (i, sub) in subviews.enumerated() {
            let size = sub.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            let x = i == subviews.count - 1 ? bounds.maxX - size.width : bounds.minX
            sub.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: bounds.width, height: nil))
            y += size.height + spacing
        }
    }
}

struct Tick: View {
    let status: String
    var body: some View {
        switch status {
        case "sending", "error":
            Image(systemName: "clock").font(.system(size: 11)).foregroundStyle(Color.white.opacity(0.5))
        case "delivered":
            Image("ic_ticks_double").renderingMode(.template).resizable().frame(width: 16, height: 11)
                .foregroundStyle(Color.white.opacity(0.7))
        default:
            Image("ic_tick_single").renderingMode(.template).resizable().frame(width: 16, height: 11)
                .foregroundStyle(Color.white.opacity(0.5))
        }
    }
}

struct InputBar: View {
    @Binding var text: String
    let onSend: () -> Void
    // Settings → Chats → "Enter key sends": the return key sends instead of starting a new line.
    @AppStorage("coura.pref.enterSends") private var enterSends = false
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let dark = scheme == .dark
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        HStack(alignment: .bottom, spacing: 6) {
            // "Add" (attachments) at the start of the field, the camera at the end while it is empty.
            HStack(spacing: 4) {
                Image("ic_add_attach").renderingMode(.template).resizable().frame(width: 24, height: 24)
                    .foregroundStyle(Palette.textWhite).frame(width: 36, height: 36)
                TextField("", text: $text, prompt: Text("Message…").font(roboto(15)).foregroundColor(Palette.textMuted.opacity(0.5)),
                          axis: .vertical)
                    .font(roboto(16)).foregroundStyle(Palette.textWhite).lineLimit(1...5)
                    .submitLabel(enterSends ? .send : .return)
                    .onChange(of: text) { _, v in
                        // A vertical field puts the return key in the text: taken as "send" when asked.
                        if enterSends, v.hasSuffix("\n") { text = String(v.dropLast()); onSend() }
                    }
                    .accessibilityIdentifier("messageField")
                if empty {
                    Image(systemName: "camera").font(.system(size: 22))
                        .foregroundStyle(Palette.textMuted.opacity(0.6)).frame(width: 36, height: 36)
                }
            }
            .padding(.leading, 4).padding(.trailing, 14).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 20).fill(dark ? Palette.surfaceBg2 : Palette.bgDark))
            // Mic (long press) or send: blue in the light theme; in the dark theme the mic is light grey.
            Button(action: onSend) {
                Group {
                    if empty {
                        Image("ic_mic").renderingMode(.template).resizable().frame(width: 20, height: 20)
                            .foregroundStyle(dark ? Color(hex: 0x0d1117) : .white)
                    } else {
                        SendGlyph().fill(.white).frame(width: 20, height: 20)
                    }
                }
                .frame(width: 48, height: 48)
                .background(Circle().fill(dark && empty ? Color(hex: 0xE8EAF0) : Palette.appAccent))
            }
            .accessibilityIdentifier("sendMessage")
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
    }
}


// Material's "Send" arrow (Icons.AutoMirrored.Filled.Send) in its 24 grid.
struct SendGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24
        var p = Path()
        p.move(to: CGPoint(x: 2.01 * s, y: 21 * s))
        p.addLine(to: CGPoint(x: 23 * s, y: 12 * s))
        p.addLine(to: CGPoint(x: 2.01 * s, y: 3 * s))
        p.addLine(to: CGPoint(x: 2 * s, y: 10 * s))
        p.addLine(to: CGPoint(x: 17 * s, y: 12 * s))
        p.addLine(to: CGPoint(x: 2 * s, y: 14 * s))
        p.closeSubpath()
        return p.offsetBy(dx: rect.minX, dy: rect.minY)
    }
}

// The chat's ⋮ menu, as Android's DropdownMenu there: a small card under the header's right corner,
// 48 pt rows. Key mode reads like airplane mode in the main menu (OFF in grey).
struct ChatMenu: View {
    let known: Bool
    let muted: Bool
    let onClose: () -> Void
    let onSelect: (String) -> Void
    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.clear.contentShape(Rectangle()).onTapGesture(perform: onClose)
            VStack(alignment: .leading, spacing: 0) {
                item("contact", known ? "View contact" : "Add to contacts")
                item("search", "Search")
                item("clear", "Clear content")
                item("mute", muted ? "Unmute" : "Mute")
                Button { onSelect("keymode") } label: {
                    (Text("Key mode:") + Text("OFF").foregroundColor(Palette.textMuted).font(roboto(15, .semibold)))
                        .font(roboto(15)).foregroundStyle(Palette.textWhite)
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading).padding(.horizontal, 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                item("verify", "Verify security code")
            }
            .padding(.vertical, 8)
            .fixedSize()
            .background(RoundedRectangle(cornerRadius: 4).fill(Palette.dialogBg)
                .shadow(color: .black.opacity(0.2), radius: 4, y: 2))
            .padding(.top, 56).padding(.trailing, 8)
        }
    }

    private func item(_ id: String, _ label: String) -> some View {
        Button { onSelect(id) } label: {
            Text(LocalizedStringKey(label)).font(roboto(15)).foregroundStyle(Palette.textWhite)
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading).padding(.horizontal, 12)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("chatMenu-" + id)
    }
}
