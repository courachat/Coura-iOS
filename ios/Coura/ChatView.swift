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
    // Long press selects (Android selectedIds); a tap then adds or removes.
    @State private var selected: Set<String> = []
    @State private var deleting = false
    @State private var replyTarget: ChatStore.Message?
    @State private var editTarget: ChatStore.Message?
    @State private var forwardTexts: [String]?
    @State private var shareText: String?
    @State private var highlight: String?
    @State private var searching = false
    @State private var query = ""
    @State private var searchPos = 0
    @State private var pickDate = false
    @State private var jumpDay: Date?
    @State private var showFingerprint = false
    @State private var jumpTo: String?
    // A message about to be pinned: its duration is asked first.
    @State private var pinAsk: String?
    @State private var viewing: Attachment?
    @State private var sharingFile: URL?

    var body: some View {
        let conv = chats.conversation(peerId)
        let messages = conv?.messages ?? []
        let selectedMsgs = messages.filter { selected.contains($0.id) }
        VStack(spacing: 0) {
            if searching && selected.isEmpty {
                ChatSearchBar(query: $query, count: matches.count, pos: searchPos,
                              onOlder: { searchPos += 1 }, onNewer: { searchPos -= 1 }, onPickDate: { pickDate = true },
                              onClose: { searching = false; query = ""; highlight = nil })
            } else if selected.isEmpty {
                ChatHeader(peerId: peerId, name: conv?.name ?? peerId, onBack: { dismiss() },
                           onContactInfo: onContactInfo, onMenu: { showMenu = true })
                Divider().overlay(Palette.border)
            } else {
                MessageSelectionBar(count: selected.count, actions: barActions(selectedMsgs), onClose: { selected = [] })
            }
            // Pinned messages (Android PinnedBanner): the current one, a mark per pinned message;
            // a tap goes to it and moves on to the next.
            let pinned = conv?.pinnedIds() ?? []
            if !pinned.isEmpty {
                PinnedBanner(texts: pinned.compactMap { id in messages.first { $0.id == id }.map { (id, $0.text) } }) { id in
                    jumpTo = id
                }
            }
            // The writing bar floats on the chat background, as on Android.
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            EncryptionBanner().padding(.top, 8).padding(.bottom, 4)
                            ForEach(Array(groupedByDay(messages).enumerated()), id: \.offset) { _, day in
                                DayLabel(text: day.label)
                                ForEach(day.messages) { m in
                                    bubble(m, all: messages, proxy: proxy).id(m.id)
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
                    // The current search result, centered and highlighted.
                    .onChange(of: query) { _, _ in searchPos = 0; showMatch(proxy) }
                    .onChange(of: searchPos) { _, _ in showMatch(proxy) }
                    .onChange(of: jumpTo) { _, id in
                        guard let id else { return }
                        withAnimation { proxy.scrollTo(id, anchor: .center) }
                        highlight = id
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { if highlight == id { highlight = nil }; jumpTo = nil }
                    }
                    .onChange(of: jumpDay) { _, day in
                        guard let day, let m = messages.first(where: { $0.ts >= Int64(day.timeIntervalSince1970 * 1000) }) else { return }
                        withAnimation { proxy.scrollTo(m.id, anchor: .top) }
                    }
                }
                // Reactions offered while exactly one message is selected, at the top of the feed.
                .overlay(alignment: .top) {
                    if selectedMsgs.count == 1, let target = selectedMsgs.first, let me = account.couraId {
                        ReactionBar(mine: target.reactions?[me]?.e.nilIfEmpty) { e in
                            selected = []
                            react(target.id, emoji: e)
                        }
                        .padding(.top, 6)
                    }
                }
                if let t = replyTarget {
                    ReplyComposerBar(author: replyAuthor(t), preview: t.text) { replyTarget = nil }
                }
                if let t = editTarget {
                    ReplyComposerBar(author: "Edit", preview: t.text) { editTarget = nil; draft = "" }
                }
                InputBar(text: $draft, onSend: { editTarget != nil ? submitEdit() : send() })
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
                    case "search": searching = true
                    case "verify": showFingerprint = true
                    case "mute": chats.setMuted(!(conv?.isMuted ?? false), peer: peerId)
                    default: break
                    }
                }
            }
            if showClear {
                ClearContentDialog(peerId: peerId, onClose: { showClear = false }, onEveryone: clearForEveryone, everyoneBold: true)
            }
            if showAddContact { ContactDialog(prefillId: peerId, onClose: { showAddContact = false }) }
            if pickDate {
                ChatDatePicker(onPick: { d in pickDate = false; jumpDay = d }, onDismiss: { pickDate = false })
            }
            if deleting {
                MessageDeleteDialog(allMine: !selectedMsgs.isEmpty && selectedMsgs.allSatisfy(\.sent),
                                    onForMe: { deleteSelected(forEveryone: false) },
                                    onForEveryone: { deleteSelected(forEveryone: true) },
                                    onCancel: { deleting = false })
            }
            if let id = pinAsk {
                PinDurationDialog(onDismiss: { pinAsk = nil }) { dur in
                    pinAsk = nil
                    setPin(id, pinned: true, dur: dur)
                }
            }
        }
        .fullScreenCover(isPresented: Binding(get: { forwardTexts != nil }, set: { if !$0 { forwardTexts = nil } })) {
            ForwardView(texts: forwardTexts ?? [], onDismiss: { forwardTexts = nil })
        }
        .fullScreenCover(isPresented: $showFingerprint) { FingerprintView(peerId: peerId, onDismiss: { showFingerprint = false }) }
        .sheet(isPresented: Binding(get: { shareText != nil }, set: { if !$0 { shareText = nil } })) {
            ActivityView(items: [shareText ?? ""]).presentationDetents([.medium, .large])
        }
        .sheet(isPresented: Binding(get: { sharingFile != nil }, set: { if !$0 { sharingFile = nil } })) {
            if let sharingFile { ActivityView(items: [sharingFile]).presentationDetents([.medium, .large]) }
        }
        .fullScreenCover(isPresented: Binding(get: { viewing != nil }, set: { if !$0 { viewing = nil } })) {
            if let url = viewing?.localURL { MediaViewer(url: url, isVideo: viewing?.kind == "video", onClose: { viewing = nil }) }
        }
    }

    // One message: selectable, swipe right to reply, its quote, its reactions under it.
    @ViewBuilder
    private func bubble(_ m: ChatStore.Message, all: [ChatStore.Message], proxy: ScrollViewProxy) -> some View {
        if m.isSystem == true {
            // A neutral line: small, centered, no bubble (Android system messages).
            Text(m.text).font(roboto(13, .semibold)).foregroundStyle(.white).multilineTextAlignment(.center)
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(Capsule().fill(Palette.appAccent.opacity(0.25)))
                .padding(.vertical, 4).frame(maxWidth: .infinity)
        } else {
            messageRow(m, all: all, proxy: proxy)
        }
    }

    @ViewBuilder
    private func messageRow(_ m: ChatStore.Message, all: [ChatStore.Message], proxy: ScrollViewProxy) -> some View {
        let isSelected = selected.contains(m.id)
        let target = m.replyTo.flatMap { rid in all.first { $0.id == rid } }
        VStack(spacing: 0) {
            SwipeToReply(enabled: selected.isEmpty, onReply: { editTarget = nil; replyTarget = m }) {
                MessageBubble(message: m,
                              quote: m.replyTo == nil ? nil : (target.map(replyAuthor), target?.text ?? String(localized: "Message unavailable", bundle: AppLanguage.bundle)),
                              onQuoteTap: target == nil || !selected.isEmpty ? nil : {
                                  withAnimation { proxy.scrollTo(target!.id, anchor: .center) }
                                  highlight = target!.id
                                  DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { if highlight == target!.id { highlight = nil } }
                              },
                              pinnedMark: chats.conversation(peerId)?.pinnedIds().contains(m.id) == true,
                              runStart: startsRun(m, all),
                              onFile: selected.isEmpty ? { openFile(m) } : nil,
                              myId: account.couraId, peerFallback: peerId)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(m.sent ? "bubbleSent" : "bubbleReceived")
            }
            if let r = m.reactions, let me = account.couraId {
                ReactionChips(reactions: r, myId: me, sent: m.sent, onRemoveMine: { react(m.id, emoji: "") })
            }
        }
        .padding(.vertical, 2)
        .background(isSelected ? Palette.accentBlue.opacity(0.2) : highlight == m.id ? Palette.accentBlue.opacity(0.16) : .clear)
        .contentShape(Rectangle())
        .onTapGesture {
            guard !selected.isEmpty else { return }
            if isSelected { selected.remove(m.id) } else { selected.insert(m.id) }
        }
        .onLongPressGesture(minimumDuration: 0.4) {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            if selected.isEmpty { selected.insert(m.id) }
        }
    }

    // A file: fetched first; then a photo or a video opens here, anything else in another app
    // (Android opens documents with the phone's viewer).
    private func openFile(_ m: ChatStore.Message) {
        guard let f = m.file else { return }
        guard let url = f.localURL, FileManager.default.fileExists(atPath: url.path) else {
            MediaDownloads.shared.fetch(f, message: m.id, peer: peerId, chats: chats); return
        }
        if f.kind == "image" || f.kind == "video" { viewing = f }
        else if f.kind != "audio" { sharingFile = url }
    }

    // Android's rules for the bar: Copy for texts, Share and Forward too; Edit for one recent text
    // of mine; Delete always.
    private func barActions(_ msgs: [ChatStore.Message]) -> [MessageSelectionBar.Action] {
        let sorted = msgs.sorted { $0.ts < $1.ts }
        let texts = sorted.map(\.text)
        var list: [MessageSelectionBar.Action] = [
            .init(id: "copy", label: "Copy", icon: "coura_copy", rank: 1) {
                UIPasteboard.general.string = texts.joined(separator: "\n")
                selected = []
            },
            .init(id: "share", label: "Share", icon: "ic_share_circles", rank: 5) {
                shareText = texts.joined(separator: "\n")
                selected = []
            },
            .init(id: "forward", label: "Forward", icon: "ic_forward", rank: 6) {
                forwardTexts = texts
                selected = []
            },
            .init(id: "delete", label: "Delete", icon: "ic_delete_trash", rank: 0) { deleting = true },
        ]
        // Pin / unpin for both sides (the banner at the top), one message at a time.
        if msgs.count == 1, let m = msgs.first {
            let isPinned = chats.conversation(peerId)?.pinnedIds().contains(m.id) == true
            list.append(.init(id: "pin", label: isPinned ? "Unpin" : "Pin", icon: isPinned ? "coura_pin_filled" : "coura_pin", rank: 3) {
                selected = []
                if isPinned { setPin(m.id, pinned: false, dur: 0) } else { pinAsk = m.id }
            })
        }
        if msgs.count == 1, let m = msgs.first, Reactions.isEditable(m) {
            list.append(.init(id: "edit", label: "Edit", icon: "coura_edit", rank: 4) {
                selected = []
                replyTarget = nil
                editTarget = m
                draft = m.text
            })
        }
        return list
    }

    // A run: messages from the same side, the same day, under 10 minutes apart (Android runStarts).
    private func startsRun(_ m: ChatStore.Message, _ all: [ChatStore.Message]) -> Bool {
        guard let i = all.firstIndex(where: { $0.id == m.id }), i > 0 else { return true }
        let above = all[i - 1]
        if above.isSystem == true || above.sent != m.sent { return true }
        let cal = Calendar.current
        let d1 = Date(timeIntervalSince1970: TimeInterval(m.ts) / 1000), d2 = Date(timeIntervalSince1970: TimeInterval(above.ts) / 1000)
        return !cal.isDate(d1, inSameDayAs: d2) || abs(m.ts - above.ts) > 10 * 60_000
    }

    // Pinned or unpinned here and on the other phone (Android sendPin); a pin leaves the notice.
    private func setPin(_ id: String, pinned: Bool, dur: Int64) {
        let at = Int64(Date().timeIntervalSince1970 * 1000)
        if chats.applyPin(id, peer: peerId, pinned: pinned, at: at, durSec: dur) && pinned {
            chats.addNotice("📌 " + String(localized: "You pinned a message", bundle: AppLanguage.bundle), peer: peerId)
        }
        sendControl(["type": "pin", "id": id, "pin": pinned, "at": at, "dur": dur])
    }

    private var matches: [String] { searchMatches(chats.conversation(peerId)?.messages ?? [], query, text: { $0.text }, id: { $0.id }) }
    private func showMatch(_ proxy: ScrollViewProxy) {
        let list = matches
        guard searchPos >= 0, searchPos < list.count else { highlight = nil; return }
        highlight = list[searchPos]
        withAnimation { proxy.scrollTo(list[searchPos], anchor: .center) }
    }

    private func replyAuthor(_ m: ChatStore.Message) -> String {
        m.sent ? String(localized: "You", bundle: AppLanguage.bundle) : (chats.conversation(peerId)?.name ?? peerId)
    }

    private func deleteSelected(forEveryone: Bool) {
        let targets = (chats.conversation(peerId)?.messages ?? []).filter { selected.contains($0.id) }
        chats.deleteMessages(Set(targets.map(\.id)), peer: peerId)
        selected = []
        deleting = false
        guard forEveryone else { return }
        // A "deleted" instruction per message of mine, through the session (Android sendDeletion).
        for m in targets where m.sent {
            sendControl(["type": "deleted", "id": m.id, "trace": false])
        }
    }

    private func react(_ id: String, emoji: String) {
        guard let me = account.couraId else { return }
        let at = Int64(Date().timeIntervalSince1970 * 1000)
        guard chats.applyReaction(id, peer: peerId, reactor: me, emoji: emoji, at: at) else { return }
        sendControl(["type": "react", "id": id, "e": emoji, "at": at])
    }

    private func submitEdit() {
        guard let t = editTarget else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        editTarget = nil
        draft = ""
        guard !text.isEmpty, text != t.text else { return }
        let at = Int64(Date().timeIntervalSince1970 * 1000)
        chats.applyEdit(t.id, peer: peerId, text: text, at: at)
        sendControl(["type": "edited", "id": t.id, "text": text, "at": at]) { ok in
            // Not delivered: the old text comes back, so both phones keep showing the same.
            if !ok { chats.revertEdit(t, peer: peerId) }
        }
    }

    // Cleared on both phones: the other side gets clear_conv on the plain channel (Android).
    private func clearForEveryone() {
        chats.clear(peerId)
        guard let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        let payload: [String: Any] = ["type": "clear_conv", "from": id, "to": peerId,
                                      "ts": Int64(Date().timeIntervalSince1970 * 1000), "id": UUID().uuidString.lowercased()]
        let peer = peerId
        Task { _ = try? await Messenger.sendPayload(payload, to: peer, myPubkeyHex: pub, privkey: sk, relays: RelayPool()) }
    }

    private func sendControl(_ body: [String: Any], done: @escaping (Bool) -> Void = { _ in }) {
        guard let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        let text = jsonString(body)
        let store = account.store
        let peer = peerId
        Task {
            let ok = (try? await Messenger.sendText(text, to: peer, myId: id, myPubkeyHex: pub, privkey: sk, store: store, relays: RelayPool())) != nil
            done(ok)
        }
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        draft = ""
        let replyTo = replyTarget?.id
        replyTarget = nil
        let msgId = UUID().uuidString.lowercased()
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        // Settings → Chats → Disappearing messages: the delay travels with the message.
        let ttl = ChatPrefs.defaultTtl
        chats.add(.init(id: msgId, text: text, ts: ts, sent: true, status: "sending", replyTo: replyTo,
                        expiresAt: ttl.map { ts + $0 * 1000 }), peer: peerId)
        Task {
            do {
                _ = try await Messenger.sendText(text, to: peerId, myId: id, myPubkeyHex: pub, privkey: sk,
                                                 store: account.store, relays: RelayPool(), messageId: msgId, ts: ts, replyTo: replyTo, ttl: ttl)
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
    // A reply: the quoted author (nil when unknown) and text, at the top of the bubble.
    var quote: (String?, String)? = nil
    var onQuoteTap: (() -> Void)? = nil
    // "📌" before the time while the message is pinned.
    var pinnedMark = false
    // The first bubble of a run (same side, same day, under 10 minutes apart).
    var runStart = true
    // A tap on a file: download it, or open it once here.
    var onFile: (() -> Void)? = nil
    var myId: String? = nil
    var peerFallback = ""
    @EnvironmentObject var settings: AppSettings
    @AppStorage(BubbleShape.key) private var shapeId = "classic"
    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            if message.sent { Spacer(minLength: 60) }
            if !message.sent, let avatarId {
                ProfileAvatar(id: avatarId, name: senderName ?? "", size: 32)
                    .opacity(showSender ? 1 : 0)
                    .padding(.top, 4).padding(.trailing, 6)
            }
            Group {
            if let f = message.file {
                fileContent(f)
            } else {
            BubbleLayout {
                if let senderName, !message.sent, showSender {
                    Text(senderName).font(roboto(13, .bold)).foregroundStyle(senderColor).lineLimit(1)
                }
                if let quote {
                    ReplyQuote(author: quote.0, preview: quote.1, mine: message.sent, onTap: onQuoteTap)
                        .padding(.horizontal, -8).padding(.top, -3).padding(.bottom, 2)
                }
                Text(message.text)
                    .font(roboto(MessageFontSize.size(settings.messageFontSize)))
                    .foregroundStyle(message.sent ? .white : Palette.textWhite)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 4) {
                    // "edited" before the time once its author changed the text.
                    if pinnedMark { Text("📌").font(.system(size: 11)) }
                    if message.editedAt != nil {
                        Text("edited").font(roboto(12)).padding(.trailing, 4)
                            .foregroundStyle(message.sent ? Color.white.opacity(0.75) : Palette.textMuted)
                    }
                    Text(formatTimestamp(message.ts)).font(roboto(12))
                        .foregroundStyle(message.sent ? Color.white.opacity(0.75) : Palette.textMuted)
                    if message.sent { Tick(status: message.status) }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            }
            }
            // Appearance > Bubble shape; the pointed style's tail only on the first bubble of a run.
            .background(BubbleShape.shape(shapeId, sent: message.sent, runStart: runStart)
                .fill(message.sent ? Palette.bubbleSent : Palette.bubbleReceived))
            .background(alignment: .topLeading) {
                if shapeId == "tail" && runStart {
                    GeometryReader { g in
                        BubbleTail(sent: message.sent).fill(message.sent ? Palette.bubbleSent : Palette.bubbleReceived)
                            .frame(width: g.size.width, height: g.size.height)
                    }
                }
            }
            // Same maximum width as Android's bubbles (305 dp).
            .frame(maxWidth: 305, alignment: message.sent ? .trailing : .leading)
            if !message.sent { Spacer(minLength: 60) }
        }
        .padding(.horizontal, 12)
    }

    // A file or a voice message, with its sender (groups) and quote above it.
    @ViewBuilder private func fileContent(_ f: Attachment) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let senderName, !message.sent, showSender {
                Text(senderName).font(roboto(13, .bold)).foregroundStyle(senderColor).lineLimit(1)
                    .padding(.horizontal, 10).padding(.top, 6)
            }
            if let quote {
                ReplyQuote(author: quote.0, preview: quote.1, mine: message.sent, onTap: onQuoteTap).padding(.horizontal, 4).padding(.top, 4)
            }
            switch f.kind {
            case "audio":
                VoiceBubble(message: message, file: f, avatarId: message.sent ? (myId ?? "") : (avatarId ?? peerFallback),
                            avatarName: message.sent ? "" : (senderName ?? ""), onDownload: { onFile?() })
            case "image", "video":
                MediaBubble(message: message, file: f, onOpen: { onFile?() }).padding(3)
                if !message.text.isEmpty {
                    Text(message.text).font(roboto(MessageFontSize.size(settings.messageFontSize)))
                        .foregroundStyle(message.sent ? .white : Palette.textWhite)
                        .padding(.horizontal, 10).padding(.bottom, 6)
                }
            case "audiofile":
                AudioFileBubble(message: message, file: f, onDownload: { onFile?() })
            default:
                DocumentBubble(message: message, file: f, onOpen: { onFile?() })
            }
        }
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
