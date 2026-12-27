import SwiftUI

// Ephemeral rooms (CHANNELS.md §15, Android NewRoomScreen / ChannelRoomScreen): a channel where
// every member writes under a pseudonym, shown as a group conversation, destroyed on every phone at
// a time fixed when it was made.

// "Participant-0421": a member's name, from its pseudonym only (Android pseudonymName).
func roomPseudonym(_ pk: String) -> String {
    let n = (UInt64(pk.prefix(8), radix: 16) ?? 0) % 10000
    return String(format: String(localized: "Participant-%@", bundle: AppLanguage.bundle), String(format: "%04d", n))
}

// "18 h", "2 d 5 h", "45 min": what is left before the end, to the minute (Android roomTimeLeft).
func roomTimeLeft(_ endsAt: Int64, now: Date = Date()) -> String {
    let left = max(0, endsAt - Int64(now.timeIntervalSince1970))
    let minutes = max(1, Int((left + 59) / 60))
    let hours = Int((left + 3599) / 3600)
    let fmt: (String, Int) -> String = { key, v in String(format: String(localized: String.LocalizationValue(key), bundle: AppLanguage.bundle), v) }
    if minutes < 60 { return fmt("%lld min", minutes) }
    if minutes < 24 * 60 { return minutes % 60 == 0 ? fmt("%lld h", minutes / 60) : fmt("%lld h", minutes / 60) + " " + fmt("%lld min", minutes % 60) }
    return hours % 24 == 0 ? fmt("%lld d", hours / 24) : fmt("%lld d", hours / 24) + " " + fmt("%lld h", hours % 24)
}

// "Ephemeral room · Destroyed in 18 h", in the accent color.
struct RoomCountdownLine: View {
    let endsAt: Int64
    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { ctx in
            HStack(spacing: 5) {
                Image("mo_timer").renderingMode(.template).resizable().frame(width: 16, height: 16)
                Text(String(localized: "Ephemeral room", bundle: AppLanguage.bundle) + " · "
                     + String(format: String(localized: "Destroyed in %@", bundle: AppLanguage.bundle), roomTimeLeft(endsAt, now: ctx.date)))
                    .font(roboto(14, .semibold))
            }
            .foregroundStyle(Palette.accentBlue)
        }
    }
}

// A room on screen: members' messages in bubbles with their pseudonym, mine on the right, a
// writing bar for everyone; it closes by itself at its end.
struct RoomView: View {
    let channelId: String
    @ObservedObject var store = ChannelStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var menu = false
    @State private var confirmDestroy = false
    @State private var showRoomInfo = false
    @State private var sharing: String?
    @State private var confirmLeave = false
    @ObservedObject var polls = PollStore.shared
    @State private var newPoll = false
    @State private var editingPoll: ChannelPost?
    @State private var pollMenu: ChannelPost?
    @State private var closePollAsk: String?

    var body: some View {
        let c = store.channel(channelId)
        let me = ChannelCreator.isMine(channelId) ? channelId : (c?.memberPk ?? "")
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                ZStack {
                    Circle().fill(Palette.accentBlue.opacity(0.18))
                    Image("mo_forum").renderingMode(.template).resizable().frame(width: 20, height: 20).foregroundStyle(Palette.accentBlue)
                }
                .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 0) {
                    Text(c?.name ?? "").font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite).lineLimit(1)
                    if let end = c?.endsAt {
                        TimelineView(.periodic(from: .now, by: 60)) { ctx in
                            Text(String(format: String(localized: "Destroyed in %@", bundle: AppLanguage.bundle), roomTimeLeft(end, now: ctx.date)))
                                .font(roboto(12)).foregroundStyle(Palette.accentBlue)
                        }
                    }
                }
                .padding(.leading, 12)
                Spacer()
                Button { menu = true } label: {
                    Image(systemName: "ellipsis").rotationEffect(.degrees(90)).font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
            }
            .padding(.horizontal, 4).padding(.vertical, 4)
            .background(Palette.bgDark2.ignoresSafeArea(edges: .top))
            Divider().overlay(Palette.border)
            if ChannelCreator.isMine(channelId) { ChannelRequestsBanner(channelId: channelId) }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 4) {
                        let posts = (c?.posts ?? []).filter { !$0.deleted }
                        ForEach(posts) { p in bubble(p, mine: (p.author ?? channelId) == me).id(p.id) }
                    }
                    .padding(.vertical, 8)
                }
                .onAppear { if let last = c?.posts.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                .onChange(of: c?.posts.count ?? 0) { _, _ in if let last = store.channel(channelId)?.posts.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } } }
                .refreshable { await refresh() }
            }
            .background(ChatBackground().ignoresSafeArea())
            HStack(spacing: 8) {
                // Polls, as in a group (Android ChannelComposer onPoll).
                Button { newPoll = true } label: {
                    Image(systemName: "chart.bar.xaxis").font(.system(size: 18)).foregroundStyle(Palette.textMuted).frame(width: 38, height: 44)
                }
                .accessibilityIdentifier("roomPoll")
                TextField("", text: $draft, prompt: Text("Message…").foregroundColor(Palette.textMuted.opacity(0.6)), axis: .vertical)
                    .font(roboto(16)).foregroundStyle(Palette.textWhite).lineLimit(1...5)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 20).fill(Palette.surfaceBg2))
                    .accessibilityIdentifier("roomField")
                Button {
                    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return }
                    draft = ""
                    Task { _ = await ChannelCreator.publishRoomPost(channelId, text: text) }
                } label: {
                    SendGlyph().fill(.white).frame(width: 20, height: 20).frame(width: 48, height: 48).background(Circle().fill(Palette.appAccent))
                }
                .accessibilityIdentifier("roomSend")
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
        }
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(isPresented: $showRoomInfo) { ChannelInfoView(channelId: channelId, onRemoved: { dismiss() }, onSearch: {}) }
        .task {
            store.markRead(channelId); Notifier.shared.openConversation = channelId
            await refresh()
        }
        .onDisappear { if Notifier.shared.openConversation == channelId { Notifier.shared.openConversation = nil } }
        // The end: gone from this phone at once.
        .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { _ in
            store.sweepRooms()
            if store.channel(channelId) == nil { dismiss() }
        }
        // Votes and reactions of the latest messages, every 15 s while the room is open (Android).
        .onReceive(Timer.publish(every: 15, on: .main, in: .common).autoconnect()) { _ in
            Task { await ChannelSocial.sync(channelId) }
        }
        .overlay { overlays(c) }
        .overlay { pollOverlays(me) }
        .sheet(isPresented: Binding(get: { sharing != nil }, set: { if !$0 { sharing = nil } })) {
            ActivityView(items: [sharing ?? ""]).presentationDetents([.medium, .large])
        }
        .fullScreenCover(isPresented: $newPoll) {
            // Names in a room's polls are pseudonyms already: whoever makes one may still hide them.
            NewPollView(showHideNames: true, onDismiss: { newPoll = false }) { spec in
                newPoll = false
                Task { if !(await ChannelCreator.publishRoomPost(channelId, text: "", poll: spec)) { Toast.shared.show(String(localized: "Upload failed", bundle: AppLanguage.bundle)) } }
            }
        }
        .fullScreenCover(item: $editingPoll) { p in
            NewPollView(showHideNames: true, initial: PollSpec.parse(json: p.poll), onDismiss: { editingPoll = nil }) { spec in
                editingPoll = nil
                Task { if !(await ChannelCreator.editPoll(channelId, postId: p.id, spec: spec)) { Toast.shared.show(String(localized: "Upload failed", bundle: AppLanguage.bundle)) } }
            }
        }
    }

    // Votes counted in the room: blocked people's left out (Android).
    private func roomVotes(_ postId: String) -> [PollVote] {
        let blocked = Set(store.channel(channelId)?.blocked ?? [])
        return polls.votes("ch:" + channelId, postId).filter { !blocked.contains($0.voter) }
    }

    // A poll's actions on a long press: close or edit it (its author), take my vote back (Android).
    private func pollActions(_ p: ChannelPost, me: String) -> [(String, String)] {
        guard let spec = PollSpec.parse(json: p.poll) else { return [] }
        let now = ChannelEngine.now()
        let open = spec.closedAt == nil && (spec.endTime.map { $0 > now } ?? true)
        let votes = roomVotes(p.id)
        var items: [(String, String)] = []
        if open && spec.revote && votes.contains(where: { $0.voter == me && (!$0.choices.isEmpty || $0.other) }) { items.append(("retract", "Take back my vote")) }
        if (p.author ?? channelId) == me && open {
            items.append(("close", "Close the poll"))
            if !votes.contains(where: { !$0.choices.isEmpty || $0.other }) && (now - p.ts) * 1000 < Reactions.editWindowMs { items.append(("edit", "Edit")) }
        }
        return items
    }

    @ViewBuilder private func pollOverlays(_ me: String) -> some View {
        if let p = pollMenu {
            DropdownMenuView(items: pollActions(p, me: me), danger: [], onClose: { pollMenu = nil }) { id in
                pollMenu = nil
                switch id {
                case "retract": Task { await ChannelSocial.vote(channelId, post: p.id, choices: [], other: false, otherText: "") }
                case "close": closePollAsk = p.id
                case "edit": editingPoll = p
                default: break
                }
            }
        }
        if let pid = closePollAsk {
            DeleteConfirmDialog(title: "Close the poll?", message: "Nobody will be able to vote any more. The results stay visible.",
                                confirmLabel: "Close the poll", onCancel: { closePollAsk = nil }) {
                closePollAsk = nil
                Task { await ChannelCreator.closePoll(channelId, postId: pid) }
            }
        }
    }

    // The room's menu (Android's): info, share, mute, approval, clear, destroy (creator) or leave.
    private func menuItems(_ c: ChannelRec?) -> [(String, String)] {
        let mine = ChannelCreator.isMine(channelId)
        var items: [(String, String)] = [("info", "Room info")]
        if mine || c?.share == true { items.append(("share", "Share the link")) }
        items.append(("mute", (c?.muted ?? false) ? "Unmute" : "Mute"))
        if mine { items.append(("approve", "Approve new participants")) }
        items.append(("clear", "Clear content"))
        items.append(mine ? ("destroy", "Destroy the room now") : ("leave", "Leave the room"))
        return items
    }

    private func pick(_ id: String, _ c: ChannelRec?) {
        menu = false
        switch id {
        case "share": sharing = ChannelCreator.permanentLink(channelId)
        case "mute": if var ch = c { ch.muted.toggle(); store.upsert(ch) }
        case "approve":
            let on = ChannelCreator.own(channelId)?.approve != true
            if on { Toast.shared.show("Nobody joins the room until you accept them.") }
            Task { await ChannelCreator.setApproval(channelId, on: on) }
        case "leave": confirmLeave = true
        case "info": showRoomInfo = true
        case "clear": if var ch = c { ch.posts = []; ch.unread = 0; ch.clearedBefore = ChannelEngine.now(); store.upsert(ch) }
        case "destroy": confirmDestroy = true
        default: break
        }
    }

    @ViewBuilder private func overlays(_ c: ChannelRec?) -> some View {
        if menu {
            DropdownMenuView(items: menuItems(c), danger: ["leave", "destroy"], onClose: { menu = false }) { id in pick(id, c) }
        }
        if confirmDestroy {
            DeleteConfirmDialog(title: "Destroy the room now", message: "The room and all its messages will be destroyed for everyone, now. This cannot be undone.",
                                confirmLabel: "Destroy", onCancel: { confirmDestroy = false }) {
                confirmDestroy = false
                Task { await ChannelCreator.closeChannel(channelId); dismiss() }
            }
        }
        if confirmLeave {
            DeleteConfirmDialog(title: "Leave channel", confirmLabel: "Leave", onCancel: { confirmLeave = false }) {
                confirmLeave = false
                Task { await ChannelEngine.leave(channelId) }
                dismiss()
            }
        }
    }

    private func refresh() async {
        if ChannelCreator.isMine(channelId) { await ChannelCreator.admit(channelId) }
        await ChannelEngine.sync(channelId)
    }

    private func bubble(_ p: ChannelPost, mine: Bool) -> some View {
        HStack(alignment: .top, spacing: 6) {
            if mine { Spacer(minLength: 60) }
            if !mine {
                ProfileAvatar(id: p.author ?? channelId, name: roomPseudonym(p.author ?? channelId), size: 32).padding(.top, 4)
            }
            VStack(alignment: .leading, spacing: 2) {
                if !mine {
                    Text(p.author == channelId ? (store.channel(channelId)?.name ?? "") : roomPseudonym(p.author ?? ""))
                        .font(roboto(13, .bold)).foregroundStyle(AvatarColors.brightColor(p.author ?? channelId)).lineLimit(1)
                }
                if let spec = PollSpec.parse(json: p.poll) {
                    let me = ChannelCreator.isMine(channelId) ? channelId : (store.channel(channelId)?.memberPk ?? "")
                    PollCard(spec: spec, votes: roomVotes(p.id), myId: me, isAuthor: mine, shuffleSeed: p.id + me, onBubble: mine) { choices, other, text in
                        Task { await ChannelSocial.vote(channelId, post: p.id, choices: choices, other: other, otherText: text) }
                    }
                    .frame(minWidth: 240)
                } else {
                    Text(p.text).font(roboto(16)).foregroundStyle(mine ? .white : Palette.textWhite)
                }
                Text(formatTimestamp(p.ts * 1000)).font(roboto(11)).foregroundStyle((mine ? Color.white : Palette.textWhite).opacity(0.55))
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 12).fill(mine ? Palette.bubbleSent : Palette.bubbleReceived))
            .fixedSize(horizontal: false, vertical: true)
            .onLongPressGesture { if p.poll != nil && !pollActions(p, me: ChannelCreator.isMine(channelId) ? channelId : (store.channel(channelId)?.memberPk ?? "")).isEmpty { pollMenu = p } }
            if !mine { Spacer(minLength: 60) }
        }
        .padding(.horizontal, 12)
    }
}

// "New ephemeral room" (Android NewRoomScreen): name, description, lifetime, participants, voice.
struct NewRoomView: View {
    let onCreated: (String) -> Void
    @EnvironmentObject var account: Account
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var about = ""
    @State private var duration: Int64 = 86_400
    @State private var maxMembers = 0
    @State private var share = false
    @State private var voice = true
    @State private var approve = false
    @State private var creating = false
    private let durations: [(Int64, LocalizedStringKey)] = [(6 * 3600, "6 hours"), (86_400, "24 hours"), (7 * 86_400, "7 days"), (15 * 86_400, "15 days"), (30 * 86_400, "30 days")]

    var body: some View {
        let can = !name.trimmingCharacters(in: .whitespaces).isEmpty && !creating
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Button { dismiss() } label: { Image(systemName: "xmark").font(.system(size: 18, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 32, height: 32) }
                    Text("New ephemeral room").font(roboto(17, .bold)).foregroundStyle(Palette.textWhite)
                    Spacer()
                    Button(action: create) {
                        HStack(spacing: 8) {
                            if creating { ProgressView().tint(.white).scaleEffect(0.7); Text("Creating…") } else { Text("Create →") }
                        }
                        .font(roboto(14, .semibold)).foregroundStyle(can || creating ? .white : Palette.textMuted)
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .background(Capsule().fill(can || creating ? Palette.appAccent : Palette.border))
                    }
                    .disabled(!can)
                    .accessibilityIdentifier("createRoom")
                }
                .padding(.horizontal, 20).padding(.vertical, 16)
                InfoCard {
                    VStack(spacing: 8) {
                        underlined($name, "Room name", 64, size: 17)
                        underlined($about, "Description (optional)", 512, size: 15)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                }
                InfoSectionTitle(text: "Room lifetime")
                InfoCard { chips(durations.map { ($0.0, $0.1) }, selected: duration) { duration = $0 }.padding(14) }
                InfoSectionTitle(text: "Participants")
                InfoCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Maximum number").font(roboto(15)).foregroundStyle(Palette.textWhite)
                        chips([(0, "No limit"), (5, "5"), (10, "10"), (20, "20"), (50, "50")].map { (Int64($0.0), LocalizedStringKey($0.1)) },
                              selected: Int64(maxMembers)) { maxMembers = Int($0) }
                    }
                    .padding(14)
                    Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 14)
                    switchRow("Allow participants to share the link", nil, $share)
                    Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 14)
                    switchRow("Approve new participants", "Nobody joins the room until you accept them.", $approve)
                }
                InfoSectionTitle(text: "Messages")
                InfoCard {
                    switchRow("Allow voice messages", "A voice can reveal who is speaking. “Disguise my voice” stays available in the room info.", $voice)
                }
                Text("Everyone writes under a pseudonym given automatically. Nothing can be copied, saved, shared or forwarded. When the time is up, the room and everything in it is destroyed on every phone. The duration can't be extended.")
                    .font(roboto(13)).foregroundStyle(Palette.textMuted).lineSpacing(5).padding(.horizontal, 32).padding(.top, 14).padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }

    private func underlined(_ text: Binding<String>, _ hint: LocalizedStringKey, _ max: Int, size: CGFloat) -> some View {
        VStack(spacing: 4) {
            TextField("", text: Binding(get: { text.wrappedValue }, set: { text.wrappedValue = String($0.prefix(max)) }),
                      prompt: Text(hint).foregroundColor(Palette.textMuted), axis: .vertical)
                .font(roboto(size)).foregroundStyle(Palette.textWhite).lineLimit(1...4)
            Rectangle().fill(Palette.border).frame(height: 1)
        }
    }

    private func chips(_ options: [(Int64, LocalizedStringKey)], selected: Int64, _ pick: @escaping (Int64) -> Void) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 8)], alignment: .leading, spacing: 8) {
            ForEach(options, id: \.0) { value, label in
                Text(label).font(roboto(14, .medium)).foregroundStyle(selected == value ? .white : Palette.textWhite)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(selected == value ? Palette.appAccent : Palette.surfaceBg2))
                    .onTapGesture { pick(value) }
            }
        }
    }

    private func switchRow(_ label: LocalizedStringKey, _ note: LocalizedStringKey?, _ on: Binding<Bool>) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(roboto(15)).foregroundStyle(Palette.textWhite)
                if let note { Text(note).font(roboto(13)).foregroundStyle(Palette.textMuted) }
            }
            Spacer()
            CouraSwitch(isOn: on)
        }
        .padding(14)
    }

    private func create() {
        guard let sk = account.privateKey() else { return }
        creating = true
        Task {
            if let _ = await ChannelCreator.create(name: name.trimmingCharacters(in: .whitespaces), about: about.trimmingCharacters(in: .whitespacesAndNewlines),
                                                  retention: 5, comments: false, accountSk: sk, roomSecs: duration, maxMembers: maxMembers,
                                                  share: share, voice: voice, approve: approve),
               let id = ChannelStore.shared.channels.last?.id {
                onCreated(id)
            } else {
                creating = false
                Toast.shared.show(String(localized: "Could not create the room. Check your connection.", bundle: AppLanguage.bundle))
            }
        }
    }
}

// A member's pseudonym as Android names it (pseudonymName): "Subscriber-1234" in a channel,
// "Participant-1234" in a room.
@MainActor
func channelPseudonym(_ pk: String, channelId: String) -> String {
    if ChannelStore.shared.channel(channelId)?.isRoom == true { return roomPseudonym(pk) }
    let n = (UInt64(pk.prefix(8), radix: 16) ?? 0) % 10000
    return String(format: String(localized: "Subscriber-%@", bundle: AppLanguage.bundle), String(format: "%04d", n))
}
