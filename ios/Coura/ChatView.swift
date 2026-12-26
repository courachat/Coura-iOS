import SwiftUI

// One conversation, as Android's ChatScreen: the header (back, avatar, name, call, menu), the
// message area with COURA's default background, the encryption notice, day labels, bubbles
// ("classic" shape, 16 sp text, time and ticks), and the writing bar.
struct ChatView: View {
    let peerId: String
    @EnvironmentObject var account: Account
    @EnvironmentObject var chats: ChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""

    var body: some View {
        let conv = chats.conversation(peerId)
        VStack(spacing: 0) {
            ChatHeader(peerId: peerId, name: conv?.name ?? peerId, onBack: { dismiss() })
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
            .background(ChatBackground())
        }
        .background(Palette.bgDark2.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { chats.markRead(peerId) }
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
    var body: some View {
        HStack(spacing: 0) {
            Button(action: onBack) {
                Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
            }
            .accessibilityIdentifier("back")
            ProfileAvatar(id: peerId, name: name, size: 40, fontSize: 16)
            Text(name).font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite)
                .lineLimit(1).padding(.leading, 12)
            Spacer()
            Image("ic_calls").renderingMode(.template).resizable().frame(width: 24, height: 24)
                .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
            Image(systemName: "ellipsis").rotationEffect(.degrees(90)).font(.system(size: 20, weight: .medium))
                .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
        }
        .padding(.horizontal, 4).padding(.vertical, 4)
        .background(Palette.bgDark2)
    }
}

// COURA's default background: the tiled pattern in dark mode, a grid of very light dots in light
// mode (as ChatScreen does for the default wallpaper).
struct ChatBackground: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        if scheme == .dark {
            Rectangle().fill(ImagePaint(image: Image("chat_tile"), scale: 1)).ignoresSafeArea()
        } else {
            Canvas { ctx, size in
                let spacing: CGFloat = 28, r: CGFloat = 1.3
                var y = spacing / 2
                while y < size.height {
                    var x = spacing / 2
                    while x < size.width {
                        ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)),
                                 with: .color(Color(hex: 0xC5CAD0, alpha: 0.35)))
                        x += spacing
                    }
                    y += spacing
                }
            }
            .background(Palette.chatFeedBg)
        }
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
        Text(text).font(roboto(13, .semibold)).foregroundStyle(.white)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Capsule().fill(Palette.appAccent.opacity(0.25)))
            .padding(.vertical, 6)
    }
}

// "Classic" bubble: 8 dp corners, the bottom one on the sender's side nearly square (2 dp).
struct MessageBubble: View {
    let message: ChatStore.Message
    var body: some View {
        HStack {
            if message.sent { Spacer(minLength: 60) }
            VStack(alignment: .trailing, spacing: 2) {
                Text(message.text)
                    .font(roboto(16))
                    .foregroundStyle(message.sent ? .white : Palette.textWhite)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 4) {
                    Text(formatTimestamp(message.ts)).font(roboto(12))
                        .foregroundStyle(message.sent ? Color.white.opacity(0.75) : Palette.textMuted)
                    if message.sent { Tick(status: message.status) }
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(UnevenRoundedRectangle(
                topLeadingRadius: 8,
                bottomLeadingRadius: message.sent ? 8 : 2,
                bottomTrailingRadius: message.sent ? 2 : 8,
                topTrailingRadius: 8
            ).fill(message.sent ? Palette.bubbleSent : Palette.bubbleReceived))
            if !message.sent { Spacer(minLength: 60) }
        }
        .padding(.horizontal, 12)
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
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "plus").font(.system(size: 22, weight: .regular))
                    .foregroundStyle(Palette.textWhite).frame(width: 36, height: 36)
                TextField("Message…", text: $text, axis: .vertical)
                    .font(roboto(16)).lineLimit(1...5)
                    .accessibilityIdentifier("messageField")
                Image(systemName: "camera").font(.system(size: 20))
                    .foregroundStyle(Palette.textWhite).frame(width: 36, height: 36)
            }
            .padding(.leading, 4).padding(.trailing, 10).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 26).fill(scheme == .dark ? Palette.surfaceBg2 : Palette.bgDark)
                .shadow(color: .black.opacity(scheme == .dark ? 0 : 0.08), radius: 3, y: 1))
            Button(action: onSend) {
                Image(systemName: text.isEmpty ? "mic.fill" : "paperplane.fill")
                    .font(roboto(20)).foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(Circle().fill(Palette.appAccent))
            }
            .accessibilityIdentifier("sendMessage")
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
    }
}

// Temporary: start a conversation with an ID (the real "New conversation" screen comes next).
struct NewConversationView: View {
    let onOpen: (String) -> Void
    @State private var id = ""
    var body: some View {
        VStack(spacing: 16) {
            TextField("COURA ID", text: $id)
                .textInputAutocapitalization(.characters).autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("newConvId")
            Button("Open") { onOpen(id.trimmingCharacters(in: .whitespaces).uppercased()) }
                .buttonStyle(.borderedProminent)
                .disabled(id.count < 11)
                .accessibilityIdentifier("newConvOpen")
            Spacer()
        }
        .padding(24)
    }
}
