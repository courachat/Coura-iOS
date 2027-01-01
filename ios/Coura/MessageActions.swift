import SwiftUI
import AVFoundation

// Where a message its author deleted for everyone was (Android DeletedMessageBubble): no content,
// only that a message was there; a long press selects it, to delete it here like any message.
struct DeletedTraceBubble: View {
    let ts: Int64
    let selected: Bool
    // Something is selected: a tap selects it too (Android onTap in selection mode).
    var selecting = false
    let onSelect: () -> Void
    @AppStorage(BubbleShape.key) private var shapeId = "classic"
    var body: some View {
        HStack {
            HStack(spacing: 6) {
                Image("mo_block").renderingMode(.template).resizable().frame(width: 15, height: 15).foregroundStyle(Palette.textMuted)
                Text("This message was deleted").font(roboto(14).italic()).foregroundStyle(Palette.textMuted)
                Text(Date(timeIntervalSince1970: Double(ts) / 1000), style: .time).font(roboto(11)).foregroundStyle(Palette.textMuted).padding(.leading, 4)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            // The bubble shape chosen in Appearance (Android BubbleShapeState).
            .background(BubbleShape.shape(shapeId, sent: false, runStart: true).fill(Palette.bubbleReceived))
            Spacer(minLength: 60)
        }
        .padding(.horizontal, 12).padding(.vertical, 3)
        .background(selected ? Palette.accentBlue.opacity(0.12) : .clear)
        .contentShape(Rectangle())
        .onLongPressGesture(minimumDuration: 0.4, perform: onSelect)
        .onTapGesture { if selected || selecting { onSelect() } }
    }
}

// What a long press on a message offers, as Android's ChatScreen: the selection bar, the reaction
// bar above the selected message, the reply quote and its composer bar, "Delete this message?",
// and forwarding.
enum Reactions {
    // Android ChannelManager.REACTION_CHOICES: a closed list, the default ones first.
    static let choices = ["👍", "❤️", "🔥", "👏", "🎉", "😂", "😢", "🙏",
                          "👎", "😭", "😍", "🥰", "🤔", "👀", "👊", "🤷", "🤦", "🙇",
                          "🧠", "💯", "💔", "🕊️", "🫶", "💪", "🤝", "🥇", "🥈",
                          "🥉", "🙈", "🙉", "🙊", "✍️", "🌹", "👌", "✌️",
                          "😀", "😉", "😋", "😘", "🤪", "🤭", "🤫", "🤐", "🙄", "😡", "🤮",
                          "✅", "⚠️", "🚨"]
    static let defaults = Array(choices.prefix(8))
    // How long after sending a text may be edited (Android EDIT_WINDOW_MS), and the margin the
    // receiving side allows for clocks.
    static let editWindowMs: Int64 = 24 * 60 * 60 * 1000
    static let editClockMarginMs: Int64 = 10 * 60 * 1000

    static func isEditable(_ m: ChatStore.Message) -> Bool {
        m.sent && !m.text.isEmpty && ["sent", "delivered", "seen", "read"].contains(m.status)
            && Int64(TrustedClock.now * 1000) - m.ts < editWindowMs
            && !m.text.contains("coura://") && (m.poll ?? "").isEmpty
    }
}

// The bar replacing the chat header while messages are selected (Android SelectionBar): ✕, the
// count, then the actions in their order, Delete last; what does not fit goes into ⋮.
struct MessageSelectionBar: View {
    struct Action: Identifiable { let id: String; let label: String; let icon: String; let rank: Int; let run: () -> Void }
    let count: Int
    let actions: [Action]
    let onClose: () -> Void
    @State private var menu = false

    var body: some View {
        GeometryReader { geo in
            let slots = max(1, Int((geo.size.width - 8 - 48 - 40) / 48))
            let ordered = actions.sorted { ($0.rank == 0 ? Int.max : $0.rank) < ($1.rank == 0 ? Int.max : $1.rank) }
            // An action without an icon always goes in the ⋮ menu (Android BarAction with no icon).
            let iconable = actions.filter { !$0.icon.isEmpty }
            let fits = iconable.count == actions.count && ordered.count <= slots
            let kept = fits ? ordered : Array(iconable.sorted { $0.rank < $1.rank }.prefix(max(0, slots - 1)))
            let keptIds = Set(kept.map(\.id))
            let inMenu = actions.filter { !keptIds.contains($0.id) }.sorted { $0.rank < $1.rank }
            HStack(spacing: 0) {
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("msgsel-close")
                Text("\(count)").font(roboto(18, .semibold)).foregroundStyle(Palette.textWhite).padding(.leading, 4)
                Spacer()
                ForEach(ordered.filter { keptIds.contains($0.id) }) { a in
                    BarIcon(asset: a.icon, id: "msgsel-" + a.id, action: a.run)
                        .accessibilityLabel(Text(LocalizedStringKey(a.label)))
                }
                if !inMenu.isEmpty {
                    Button { menu = true } label: {
                        Image(systemName: "ellipsis").rotationEffect(.degrees(90)).font(.system(size: 20, weight: .medium))
                            .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                    }
                    .popover(isPresented: $menu) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(inMenu) { a in
                                Button { menu = false; a.run() } label: {
                                    Text(LocalizedStringKey(a.label)).font(roboto(15)).foregroundStyle(Palette.textWhite)
                                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading).padding(.horizontal, 12)
                                }
                            }
                        }
                        .padding(.vertical, 8).background(Palette.dialogBg)
                        .presentationCompactAdaptation(.popover)
                    }
                }
            }
            .padding(.horizontal, 4)
            .frame(height: 56)
        }
        .frame(height: 56)
        .background(Palette.bgDark2.ignoresSafeArea(edges: .top))
    }
}

// The eight quick reactions and "+" for the whole list (Android ReactionBar); mine highlighted, a
// tap on it takes it back.
struct ReactionBar: View {
    let mine: String?
    let onPick: (String) -> Void
    @State private var more = false
    var body: some View {
        HStack(spacing: 0) {
            ForEach(Reactions.defaults, id: \.self) { e in
                Text(e).font(.system(size: 24))
                    .padding(.horizontal, 5).padding(.vertical, 6)
                    .background(Circle().fill(e == mine ? Palette.accentBlue.opacity(0.22) : .clear))
                    .onTapGesture { onPick(e == mine ? "" : e) }
                    .accessibilityIdentifier("react-" + e)
            }
            Image(systemName: "plus").font(.system(size: 16, weight: .medium)).foregroundStyle(Palette.textWhite.opacity(0.7))
                .frame(width: 32, height: 32).background(Circle().fill(Palette.textWhite.opacity(0.08)))
                .padding(.leading, 2)
                .onTapGesture { more = true }
                .accessibilityAddTraits(.isButton).accessibilityLabel(Text("More reactions"))
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 28).fill(Palette.dialogBg).shadow(color: .black.opacity(0.25), radius: 6, y: 2))
        .fullScreenCover(isPresented: $more) {
            ReactionPicker(mine: mine, onPick: { more = false; onPick($0) }, onDismiss: { more = false })
                .presentationBackground(.clear)
        }
    }
}

private struct ReactionPicker: View {
    let mine: String?
    let onPick: (String) -> Void
    let onDismiss: () -> Void
    var body: some View {
        MaterialAlert(title: "Reactions", confirm: nil, dismiss: "Cancel", background: Palette.dialogBg, onDismiss: onDismiss) {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 44))], spacing: 2) {
                    ForEach(Reactions.choices, id: \.self) { e in
                        Text(e).font(.system(size: 24)).padding(6)
                            .background(Circle().fill(e == mine ? Palette.accentBlue.opacity(0.22) : .clear))
                            .onTapGesture { onPick(e == mine ? "" : e) }
                    }
                }
            }
            .frame(maxHeight: 360)
        }
    }
}

// Under a bubble: one chip per emoji given (with how many in a group), mine outlined; a tap shows
// who reacted with what, where mine can be taken back (Android ReactionChips).
struct ReactionChips: View {
    let reactions: [String: ChatStore.Reaction]
    let myId: String
    let sent: Bool
    var showCounts = false
    var nameOf: (String) -> String = { $0 }
    let onRemoveMine: () -> Void
    @State private var showWho = false

    var body: some View {
        let given = reactions.filter { !$0.value.e.isEmpty }
        if !given.isEmpty {
            let counts = Dictionary(grouping: given.values, by: \.e).map { ($0.key, $0.value.count) }.sorted { $0.1 > $1.1 }
            let mine = given[myId]?.e
            HStack(spacing: 4) {
                if sent { Spacer() }
                ForEach(counts, id: \.0) { emoji, n in
                    HStack(spacing: 3) {
                        Text(emoji).font(.system(size: 14))
                        if showCounts && n > 1 { Text("\(n)").font(roboto(12, .medium)).foregroundStyle(Palette.textWhite.opacity(0.85)) }
                    }
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 12).fill(emoji == mine ? Palette.accentBlue.opacity(0.22) : Palette.dialogBg))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(emoji == mine ? Palette.accentBlue.opacity(0.6) : Palette.border, lineWidth: 1))
                    .onTapGesture { showWho = true }
                }
                if !sent { Spacer() }
            }
            .padding(.horizontal, 14)
            .offset(y: -2)
            .accessibilityIdentifier("reactionChips")
            .fullScreenCover(isPresented: $showWho) {
                MaterialAlert(title: "Reactions", confirm: nil, dismiss: "Close", background: Palette.dialogBg, onDismiss: { showWho = false }) {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(given.sorted { ($0.key == myId ? 1 : 0, $0.value.at) > ($1.key == myId ? 1 : 0, $1.value.at) }, id: \.key) { id, r in
                                HStack {
                                    VStack(alignment: .leading, spacing: 0) {
                                        Text(id == myId ? "You" : LocalizedStringKey(nameOf(id))).font(roboto(16)).foregroundStyle(Palette.textWhite)
                                        if id == myId { Text("Tap to remove").font(roboto(13)).foregroundStyle(Palette.textMuted) }
                                    }
                                    Spacer()
                                    Text(r.e).font(.system(size: 22))
                                }
                                .padding(.vertical, 8).padding(.horizontal, 4).contentShape(Rectangle())
                                .onTapGesture { if id == myId { showWho = false; onRemoveMine() } }
                            }
                        }
                    }
                    .frame(maxHeight: 360)
                }
                .presentationBackground(.clear)
            }
        }
    }
}

// The quote at the top of a reply bubble: colored bar, author, up to two lines of what was said
// (Android ReplyQuote). A tap goes to the original.
struct ReplyQuote: View {
    let author: String?
    let preview: String
    let mine: Bool
    var onTap: (() -> Void)? = nil
    // The quoted author's colour (in a group, the member's bright colour; Android accent).
    var accent: Color = Palette.accentBlue
    var body: some View {
        HStack(spacing: 0) {
            Rectangle().fill(accent).frame(width: 4)
            VStack(alignment: .leading, spacing: 0) {
                if let author {
                    Text(author).font(roboto(12.5, .semibold)).foregroundStyle(mine ? .white : accent).lineLimit(1)
                }
                Text(preview).font(roboto(13)).foregroundStyle((mine ? Color.white : Palette.textWhite).opacity(0.75)).lineLimit(2).lineSpacing(1.8)
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(mine ? Color.black.opacity(0.16) : Palette.textWhite.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture { onTap?() }
        .accessibilityIdentifier("replyQuote")
    }
}

// Swipe a bubble to the right to reply (Android SwipeToReply): it follows the finger with
// resistance, a reply arrow fades in on its left, a light vibration marks the point past which
// lifting the finger replies, and it springs back.
struct SwipeToReply<Content: View>: View {
    let enabled: Bool
    let onReply: () -> Void
    @ViewBuilder let content: Content
    @State private var offset: CGFloat = 0
    @State private var armed = false
    private let threshold: CGFloat = 64, maxOffset: CGFloat = 96

    var body: some View {
        let progress = min(max(offset / threshold, 0), 1)
        ZStack(alignment: .leading) {
            Image(systemName: "arrowshape.turn.up.left.fill").font(.system(size: 13))
                .foregroundStyle(Palette.textWhite.opacity(0.8))
                .frame(width: 30, height: 30).background(Circle().fill(Palette.textMuted.opacity(0.18)))
                .scaleEffect(0.6 + 0.4 * progress).opacity(progress)
                .padding(.leading, 14)
            content.offset(x: offset)
        }
        .simultaneousGesture(enabled ? DragGesture(minimumDistance: 18)
            .onChanged { v in
                guard abs(v.translation.width) > abs(v.translation.height) * 1.5 else { return }
                offset = min(max(v.translation.width * 0.6, 0), maxOffset)
                let now = offset >= threshold
                if now && !armed { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
                armed = now
            }
            .onEnded { _ in
                if armed { onReply() }
                armed = false
                withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) { offset = 0 }
            } : nil)
    }
}

// The system share sheet for a text (Android's ACTION_SEND chooser).
struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: items, applicationActivities: nil) }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// Above the writing bar while replying (or editing): who and what, ✕ to cancel.
struct ReplyComposerBar: View {
    let author: String
    let preview: String
    var accent: Color = Palette.accentBlue
    let onClose: () -> Void
    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                Rectangle().fill(accent).frame(width: 4)
                VStack(alignment: .leading, spacing: 0) {
                    Text(LocalizedStringKey(author)).font(roboto(13, .semibold)).foregroundStyle(accent).lineLimit(1)
                    Text(preview).font(roboto(13)).foregroundStyle(Palette.textMuted).lineLimit(1)
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                Spacer(minLength: 0)
            }
            .fixedSize(horizontal: false, vertical: true)
            .background(Palette.textWhite.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            Button(action: onClose) {
                Image(systemName: "xmark").font(.system(size: 15, weight: .medium)).foregroundStyle(Palette.textMuted)
                    .frame(width: 48, height: 48)
            }
            .accessibilityIdentifier("composerClose")
        }
        .padding(.leading, 12).padding(.trailing, 4).padding(.top, 6).padding(.bottom, 2)
        .background(Palette.bgDark2)
    }
}

// "Delete this message?" (Android DeleteDialog): for everyone (only when every selected message is
// mine), for me, cancel.
struct MessageDeleteDialog: View {
    let allMine: Bool
    let onForMe: () -> Void
    let onForEveryone: () -> Void
    let onCancel: () -> Void
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let secondary = scheme == .dark ? Color.white.opacity(0.08) : Color(hex: 0xF1F3F6)
        ZStack {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture(perform: onCancel)
            VStack(spacing: 8) {
                Text("Delete this message?").font(roboto(15, .semibold)).foregroundStyle(Palette.textWhite)
                    .frame(maxWidth: .infinity).multilineTextAlignment(.center).padding(.bottom, 16)
                if allMine {
                    Button(action: onForEveryone) {
                        Text("Delete for everyone").font(roboto(13, .semibold)).foregroundStyle(Palette.textWhite)
                            .frame(maxWidth: .infinity).frame(height: 40)
                            .background(RoundedRectangle(cornerRadius: 12).fill(secondary))
                    }
                    .accessibilityIdentifier("deleteForEveryone")
                }
                Button(action: onForMe) {
                    Text("Delete for me").font(roboto(13)).foregroundStyle(Palette.textWhite)
                        .frame(maxWidth: .infinity).frame(height: 40)
                        .background(RoundedRectangle(cornerRadius: 12).fill(secondary))
                }
                .accessibilityIdentifier("deleteForMe")
                Button(action: onCancel) {
                    Text("Cancel").font(roboto(13)).foregroundStyle(Palette.textMuted)
                        .frame(maxWidth: .infinity).frame(height: 40)
                }
                .accessibilityIdentifier("deleteCancel")
            }
            .padding(.horizontal, 24).padding(.top, 24).padding(.bottom, 20)
            .background(RoundedRectangle(cornerRadius: 18).fill(Palette.dialogBg))
            .padding(.horizontal, 36)
        }
    }
}

// "Forward" (Android ForwardModal): search, Recent (the 8 latest chats), Groups, All my contacts;
// several recipients may be ticked; one recipient opens their chat after sending.
// One message to forward: its text, its file (sent again, freshly encrypted, as Android does).
struct ForwardItem { let text: String; var file: Attachment? = nil; var fileURL: URL? = nil }

struct ForwardView: View {
    let items: [ForwardItem]
    let onDismiss: () -> Void
    var onOpen: (String) -> Void = { _ in }
    @EnvironmentObject var chats: ChatStore
    @EnvironmentObject var groups: GroupStore
    @EnvironmentObject var account: Account
    @ObservedObject private var lock = ChatLock.shared
    @State private var query = ""
    @State private var picked: [String] = []
    @State private var sending = false
    @FocusState private var focused: Bool
    // Voice messages never leave COURA (Android ChatScreen forwardableTargets): left out, and said.
    private var forwardable: [ForwardItem] { items.filter { $0.file?.isVoice != true } }

    var body: some View {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let match: (String, String) -> Bool = { name, id in q.isEmpty || name.lowercased().contains(q) || id.lowercased().contains(q) }
        let recentIds = chats.conversations.filter { $0.inList && !lock.isLocked($0.id) }.sorted { $0.lastTs > $1.lastTs }.prefix(8).map(\.id)
        let recents = recentIds.compactMap { id in chats.conversation(id) }.filter { match($0.name, $0.id) }
        let gs = groups.groups.filter { !lock.isLocked($0.id) && match($0.name, $0.id) }
        let contacts = chats.conversations.filter { $0.name != $0.id && !recentIds.contains($0.id) && !lock.isLocked($0.id) && match($0.name, $0.id) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button(action: onDismiss) {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("forwardBack")
                Text("Forward").font(roboto(17, .bold)).foregroundStyle(Palette.textWhite)
                Spacer()
            }
            .padding(.horizontal, 4).padding(.vertical, 8)
            let skipped = items.count - forwardable.count
            if skipped > 0 {
                Text(String(format: skipped == 1 ? String(localized: "ⓘ %lld voice message skipped", bundle: AppLanguage.bundle)
                                                 : String(localized: "ⓘ %lld voice messages skipped", bundle: AppLanguage.bundle), skipped))
                    .font(roboto(12)).foregroundStyle(Palette.textMuted)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 4)
            }
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.system(size: 15)).foregroundStyle(Palette.textMuted)
                TextField("", text: $query, prompt: Text("Search…").foregroundColor(Palette.textMuted))
                    .font(roboto(14)).foregroundStyle(Palette.textWhite).focused($focused)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .overlay(RoundedRectangle(cornerRadius: 20).stroke(Palette.border, lineWidth: 1))
            .padding(.horizontal, 16).padding(.vertical, 8)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !recents.isEmpty {
                        section("Recent")
                        ForEach(recents) { c in row(id: c.id, name: c.shownName, sub: LinkEngine.isLink(c.id) ? String(localized: "Link contact", bundle: AppLanguage.bundle) : c.id, isGroup: false) }
                    }
                    if !gs.isEmpty {
                        section("Groups")
                        ForEach(gs) { g in row(id: g.id, name: g.name, sub: String(localized: "Group", bundle: AppLanguage.bundle), isGroup: true) }
                    }
                    if !contacts.isEmpty {
                        section("All my contacts")
                        ForEach(contacts) { c in row(id: c.id, name: c.shownName, sub: LinkEngine.isLink(c.id) ? String(localized: "Link contact", bundle: AppLanguage.bundle) : c.id, isGroup: false) }
                    }
                    if recents.isEmpty && gs.isEmpty && contacts.isEmpty {
                        (q.isEmpty ? Text("No contacts or groups") : Text("No results")).font(roboto(14)).foregroundStyle(Palette.textMuted)
                            .frame(maxWidth: .infinity).padding(40)
                    }
                }
            }
            Button(action: send) {
                Group {
                    if sending { ProgressView().tint(.white) }
                    else if picked.count <= 1 { Text("Send") } else { Text("Send to \(picked.count) recipients") }
                }
                .font(roboto(14, .semibold)).foregroundStyle(.white)
                .frame(maxWidth: .infinity).frame(height: 40)
                .background(RoundedRectangle(cornerRadius: 12).fill(picked.isEmpty ? Color.clear : Palette.accentBlue))
            }
            .disabled(picked.isEmpty || sending || forwardable.isEmpty)
            .padding(16)
            .accessibilityIdentifier("forwardSend")
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .onAppear { focused = true }
    }

    private func section(_ title: String) -> some View {
        Text(LocalizedStringKey(title)).font(roboto(12, .semibold)).foregroundStyle(Palette.textMuted)
            .padding(.horizontal, 16).padding(.vertical, 8)
    }

    private func row(id: String, name: String, sub: String, isGroup: Bool) -> some View {
        let on = picked.contains(id)
        return HStack(spacing: 12) {
            ProfileAvatar(id: id, name: name, size: 42, fontSize: 15, isGroup: isGroup)
            VStack(alignment: .leading, spacing: 0) {
                Text(name).font(roboto(15, .semibold)).foregroundStyle(Palette.textWhite).lineLimit(1)
                Text(sub).font(roboto(12)).foregroundStyle(Palette.textMuted).lineLimit(1)
            }
            Spacer()
            ZStack {
                Circle().fill(on ? Palette.accentBlue : Palette.surfaceBg2)
                if on { Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white) }
            }
            .frame(width: 22, height: 22)
        }
        .padding(.horizontal, 16).padding(.vertical, 10).contentShape(Rectangle())
        .onTapGesture { if on { picked.removeAll { $0 == id } } else { picked.append(id) } }
        .accessibilityIdentifier("forward-" + id)
    }

    private func send() {
        guard !picked.isEmpty, let myId = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        sending = true
        let targets = picked
        let store = account.store
        Task {
            var now = Int64(TrustedClock.now * 1000)
            for target in targets {
                for item in forwardable {
                    now += 1
                    let mid = UUID().uuidString.lowercased()
                    let text = item.text
                    if let f = item.file {
                        await forwardFile(f, at: item.fileURL, caption: text, to: target, mid: mid, ts: now, myId: myId, pub: pub, sk: sk, store: store)
                        continue
                    }
                    if target.hasPrefix("GRP-"), let g = groups.group(target) {
                        groups.add(.init(id: mid, senderId: myId, text: text, ts: now, sent: true, status: "sending"), group: target, countsUnread: false)
                        let me = GroupMessenger.Identity(id: myId, pubkeyHex: pub, privkey: sk, store: store)
                        let ok = await GroupMessenger.sendText(text, groupId: target, members: g.members, messageId: mid, ts: now, me: me, relays: RelayPool())
                        groups.setStatus(ok ? "sent" : "error", message: mid, group: target)
                    } else {
                        chats.add(.init(id: mid, text: text, ts: now, sent: true, status: "sending"), peer: target)
                        do {
                            _ = try await Messenger.sendText(text, to: target, myId: myId, myPubkeyHex: pub, privkey: sk, store: store,
                                                             relays: RelayPool(), messageId: mid, ts: now)
                            chats.setStatus("sent", message: mid, peer: target)
                        } catch { chats.setStatus("error", message: mid, peer: target) }
                    }
                }
            }
            sending = false
            // "✓ Forwarded to Alice, Bob…" (Android forward_done).
            let names = targets.map { t in groups.group(t)?.name ?? chats.conversation(t)?.name ?? t }
            let shown = names.count <= 2 ? names.joined(separator: ", ") : names.prefix(2).joined(separator: ", ") + "…"
            Toast.shared.show(String(format: String(localized: "✓ Forwarded to %@", bundle: AppLanguage.bundle), shown))
            onDismiss()
            if targets.count == 1 { onOpen(targets[0]) }
        }
    }

    // A file message: the copy on this phone, prepared, encrypted and uploaded again, then sent like
    // one picked here. Not downloaded yet: nothing to send.
    private func forwardFile(_ f: Attachment, at fileURL: URL? = nil, caption: String, to target: String, mid: String, ts: Int64,
                             myId: String, pub: String, sk: Data, store: FileKeyValueStore) async {
        guard let url = fileURL ?? f.localURL, let data = try? Data(contentsOf: url),
              var local = await FileSender.prepare(data, name: f.name, mime: f.mime, id: mid, voiceSeconds: f.isVoice ? (f.duration ?? 0) : nil, original: true)
        else { Toast.shared.show("Couldn't open the file"); return }
        local.viewOnce = nil
        if target.hasPrefix("GRP-"), let g = groups.group(target) {
            groups.add(.init(id: mid, senderId: myId, text: caption, ts: ts, sent: true, status: "sending", file: local), group: target, countsUnread: false)
            guard let up = await FileSender.upload(local, accountSk: sk) else { groups.setStatus("error", message: mid, group: target); return }
            let me = GroupMessenger.Identity(id: myId, pubkeyHex: pub, privkey: sk, store: store)
            let ok = await GroupMessenger.sendFile(up, caption: caption, groupId: target, members: g.members, messageId: mid, ts: ts, me: me, relays: RelayPool())
            groups.setFile(up, message: mid, group: target)
            groups.setStatus(ok ? "sent" : "error", message: mid, group: target)
        } else {
            chats.add(.init(id: mid, text: caption, ts: ts, sent: true, status: "sending", file: local), peer: target)
            guard let up = await FileSender.upload(local, accountSk: sk) else { chats.setStatus("error", message: mid, peer: target); return }
            var fields = up.fields(caption: caption)
            if f.isVoice { fields["fileSize"] = nil }
            do {
                _ = try await Messenger.sendFile(fields, to: target, myId: myId, myPubkeyHex: pub, privkey: sk, store: store,
                                                 relays: RelayPool(), messageId: mid, ts: ts)
                chats.setFile(up, message: mid, peer: target)
                chats.setStatus("sent", message: mid, peer: target)
            } catch { chats.setStatus("error", message: mid, peer: target) }
        }
    }
}

// Search inside a conversation (Android ChatSearchBar): back, the field, then "n/N" with up (older)
// and down (more recent), or, while empty, "Go to a date".
struct ChatSearchBar: View {
    @Binding var query: String
    let count: Int
    let pos: Int
    let onOlder: () -> Void
    let onNewer: () -> Void
    let onPickDate: () -> Void
    let onClose: () -> Void
    @FocusState private var focused: Bool
    var body: some View {
        HStack(spacing: 0) {
            Button(action: onClose) {
                Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
            }
            .accessibilityIdentifier("searchClose")
            TextField("", text: $query, prompt: Text("Search…").foregroundColor(Palette.textMuted))
                .font(roboto(16)).foregroundStyle(Palette.textWhite).focused($focused)
                .accessibilityIdentifier("chatSearchField")
            if !query.isEmpty {
                (count == 0 ? Text("No results") : Text("\(pos + 1)/\(count)")).font(roboto(13)).foregroundStyle(Palette.textMuted)
                    .padding(.horizontal, 4)
                Button(action: onOlder) {
                    Image(systemName: "chevron.up").font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(pos < count - 1 ? Palette.textWhite : Palette.textMuted).frame(width: 40, height: 40)
                }
                .disabled(pos >= count - 1)
                Button(action: onNewer) {
                    Image(systemName: "chevron.down").font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(pos > 0 ? Palette.textWhite : Palette.textMuted).frame(width: 40, height: 40)
                }
                .disabled(pos <= 0)
            } else {
                Button(action: onPickDate) {
                    Image(systemName: "calendar").font(.system(size: 20)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityLabel(Text("Go to a date"))
            }
        }
        .padding(.horizontal, 4).padding(.vertical, 10)
        .background(Palette.bgDark2.ignoresSafeArea(edges: .top))
        .onAppear { focused = true }
    }
}

// Picks a day up to today (Android ChatDatePicker); answers its local midnight.
struct ChatDatePicker: View {
    let onPick: (Date) -> Void
    let onDismiss: () -> Void
    @State private var day = Date()
    var body: some View {
        MaterialAlert(title: "Go to a date", confirm: "OK", background: Palette.dialogBg, onDismiss: onDismiss,
                      onConfirm: { onPick(Calendar.current.startOfDay(for: day)) }) {
            DatePicker("", selection: $day, in: ...Date(), displayedComponents: .date)
                .datePickerStyle(.graphical).tint(Palette.appAccent)
        }
    }
}

// Messages matching a search, the most recent first (as Android's searchMatches).
// The text searched, marked in the bubbles while a conversation search is open (Android
// ChatSearchHighlight); the bubbles redraw when it changes.
@MainActor
final class ChatSearchHighlight: ObservableObject {
    static let shared = ChatSearchHighlight()
    @Published var query = ""
    nonisolated(unsafe) static var current = ""
    func set(_ q: String) { if query != q { query = q; Self.current = q } }
}

// What a message offers to the search (Android chatSearchText): its text, a photo's or file's
// caption, a document's or audio file's name; nothing for a view-once, a keyed or a poll message.
func chatSearchText(text: String, file: Attachment?, poll: String?, keyed: Bool) -> String {
    if keyed || file?.viewOnce == true || PollSpec.parse(json: poll) != nil { return "" }
    guard let f = file else { return text }
    if f.isVoice { return "" }
    return [text, f.kind == "image" || f.kind == "video" ? "" : f.name].filter { !$0.isEmpty }.joined(separator: " ")
}

func searchMatches<M>(_ messages: [M], _ query: String, text: (M) -> String, id: (M) -> String) -> [String] {
    let q = query.trimmingCharacters(in: .whitespaces)
    guard !q.isEmpty else { return [] }
    return messages.reversed().filter { text($0).localizedCaseInsensitiveContains(q) }.map(id)
}

// Pinned messages at the top of a conversation (Android PinnedBanner): the current one, a mark
// per pinned message when there are several; a tap opens it and moves on to the next.
// One pinned item as the banner shows it (Android pinnedEntry).
struct PinnedEntry {
    let id: String
    let text: String
    var icon: String? = nil
    var thumb: URL? = nil
    var isVideo = false
    init(id: String, text: String, file: Attachment?) {
        self.id = id
        guard let f = file else { self.text = text; return }
        let pic = f.viewOnce == true ? nil : f.localURL
        switch f.kind {
        case "image": self.text = String(localized: "Photo", bundle: AppLanguage.bundle); icon = "photo"; thumb = pic
        case "video": self.text = String(localized: "Video", bundle: AppLanguage.bundle); icon = "video"; thumb = pic; isVideo = true
        case "audio":
            let d = f.duration ?? 0
            self.text = String(localized: "Voice message", bundle: AppLanguage.bundle) + (d > 0 ? " (\(d / 60):\(String(format: "%02d", d % 60)))" : "")
            icon = "mic"
        case "audiofile": self.text = f.name.isEmpty ? String(localized: "File", bundle: AppLanguage.bundle) : f.name; icon = "headphones"
        default: self.text = f.name.isEmpty ? String(localized: "File", bundle: AppLanguage.bundle) : f.name; icon = "doc.text"
        }
    }
}

struct PinnedBanner: View {
    let items: [PinnedEntry]
    var title: String = "Pinned message"
    let onOpen: (String) -> Void
    @State private var index = 0
    init(texts: [(String, String)], title: String = "Pinned message", onOpen: @escaping (String) -> Void) {
        items = texts.map { PinnedEntry(id: $0.0, text: $0.1, file: nil) }; self.title = title; self.onOpen = onOpen
    }
    init(items: [PinnedEntry], title: String = "Pinned message", onOpen: @escaping (String) -> Void) {
        self.items = items; self.title = title; self.onOpen = onOpen
    }
    private var texts: [(String, String)] { items.map { ($0.id, $0.text) } }
    var body: some View {
        let i = min(index, max(0, texts.count - 1))
        let shown = texts[i]
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if texts.count > 1 {
                    VStack(spacing: 2) {
                        ForEach(texts.indices, id: \.self) { k in
                            RoundedRectangle(cornerRadius: 2).fill(Palette.accentBlue.opacity(k == i ? 1 : 0.3)).frame(width: 3)
                        }
                    }
                    .frame(height: 32)
                } else {
                    RoundedRectangle(cornerRadius: 2).fill(Palette.accentBlue).frame(width: 3, height: 32)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text(texts.count > 1 ? "\(String(localized: String.LocalizationValue(title), bundle: AppLanguage.bundle)) \(i + 1)/\(texts.count)"
                                         : String(localized: String.LocalizationValue(title), bundle: AppLanguage.bundle))
                        .font(roboto(13, .semibold)).foregroundStyle(Palette.accentBlue).lineLimit(1)
                    HStack(spacing: 4) {
                        if let icon = items[i].icon { Image(systemName: icon).font(.system(size: 12)).foregroundStyle(Palette.textMuted) }
                        Text(shown.1).font(roboto(13)).foregroundStyle(Palette.textMuted).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if let u = items[i].thumb { PinnedThumb(url: u, isVideo: items[i].isVideo) }
                else { Image("coura_pin").renderingMode(.template).resizable().frame(width: 18, height: 18).foregroundStyle(Palette.textMuted) }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(Palette.bgDark2)
            .contentShape(Rectangle())
            .onTapGesture {
                onOpen(shown.0)
                if texts.count > 1 { index = (i + 1) % texts.count }
            }
            .accessibilityIdentifier("pinnedBanner")
            Rectangle().fill(Palette.border).frame(height: 1)
        }
    }
}

// "How long should this message stay pinned?" (Android PinDurationDialog): 24 h, 7 days (chosen
// by default), 30 days, always.
struct PinDurationDialog: View {
    var title: LocalizedStringKey = "How long should this message stay pinned?"
    // A channel post's note says "la" in French (Android pin_duration_note_post).
    var note: LocalizedStringKey = "You can unpin it at any time."
    let onDismiss: () -> Void
    let onPin: (Int64) -> Void
    @State private var chosen: Int64 = 604800
    private let choices: [(Int64, String)] = [(86400, "24 hours"), (604800, "7 days"), (2_592_000, "30 days"), (0, "Always")]
    var body: some View {
        MaterialAlert(title: title, confirm: "Pin", confirmColor: Palette.accentBlue,
                      background: Palette.dialogBg, titleSize: 18, onDismiss: onDismiss, onConfirm: { onPin(chosen) }) {
            VStack(alignment: .leading, spacing: 0) {
                Text(note).font(roboto(14)).foregroundStyle(Palette.textMuted).padding(.bottom, 8)
                ForEach(choices, id: \.0) { secs, label in
                    HStack(spacing: 12) {
                        PrivacyRadio(selected: chosen == secs)
                        Text(LocalizedStringKey(label)).font(roboto(16)).foregroundStyle(Palette.textWhite)
                        Spacer()
                    }
                    .padding(.vertical, 10).contentShape(Rectangle())
                    .onTapGesture { chosen = secs }
                }
            }
        }
    }
}

// A pinned photo's or video's small picture (a video's first frame).
private struct PinnedThumb: View {
    let url: URL
    let isVideo: Bool
    @State private var image: UIImage?
    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable().scaledToFill() } else { Palette.textMuted.opacity(0.2) }
        }
        .frame(width: 38, height: 38).clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: url) {
            let u = url, video = isVideo
            image = await Task.detached { () -> UIImage? in
                if video {
                    let g = AVAssetImageGenerator(asset: AVURLAsset(url: u)); g.appliesPreferredTrackTransform = true
                    g.maximumSize = CGSize(width: 120, height: 120)
                    return (try? g.copyCGImage(at: .zero, actualTime: nil)).map { UIImage(cgImage: $0) }
                }
                return UIImage(contentsOfFile: u.path)?.preparingThumbnail(of: CGSize(width: 120, height: 120))
            }.value
        }
    }
}

// The pin icon at a text's size, tinted like the text (Android PinGlyph).
@MainActor private var pinGlyphs: [CGFloat: UIImage] = [:]
@MainActor func pinGlyph(_ size: CGFloat) -> Image {
    if let g = pinGlyphs[size] { return Image(uiImage: g) }
    guard let src = UIImage(named: "coura_pin_filled") else { return Image(systemName: "pin.fill") }
    let img = UIGraphicsImageRenderer(size: CGSize(width: size, height: size)).image { _ in
        src.draw(in: CGRect(x: 0, y: 0, width: size, height: size))
    }.withRenderingMode(.alwaysTemplate)
    pinGlyphs[size] = img
    return Image(uiImage: img)
}

// A line starting with "📌 " (Android PIN_MARK): the pin drawn as an icon in the text's colour.
@MainActor func pinAwareText(_ s: String, size: CGFloat) -> Text {
    guard s.hasPrefix("📌") else { return Text(s) }
    let rest = String(s.dropFirst()).trimmingCharacters(in: .whitespaces)
    return Text(pinGlyph(size)).baselineOffset(-size * 0.12) + Text(" " + rest)
}
