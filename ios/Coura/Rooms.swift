import SwiftUI
import PhotosUI

// Ephemeral rooms (CHANNELS.md §15, Android NewRoomScreen / ChannelRoomScreen): a channel where
// every member writes under a pseudonym, shown as a group conversation, destroyed on every phone at
// a time fixed when it was made.

// "Participant-0421": a member's name, from its pseudonym only (Android pseudonymName).
func roomPseudonym(_ pk: String) -> String {
    let n = (UInt64(pk.prefix(8), radix: 16) ?? 0) % 10000
    return String(format: String(localized: "Participant-%@", bundle: AppLanguage.bundle), String(format: "%04d", n))
}

// "18 h", "2 d 5 h", "45 min": what is left before the end, to the minute (Android roomTimeLeft).
func roomTimeLeft(_ endsAt: Int64, now: Date = Date(timeIntervalSince1970: TrustedClock.now)) -> String {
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
                     + String(format: String(localized: "Destroyed in %@", bundle: AppLanguage.bundle), roomTimeLeft(endsAt)))
                    .font(roboto(14, .semibold))
            }
            .foregroundStyle(Palette.accentBlue)
        }
    }
}

// A room on screen (Android ChannelRoomScreen): shown as a group conversation, every member under a
// pseudonym, mine on the right; selection, replies, edits, reactions, pins, polls and search as in a
// group; no copy, save, share or forward (§15). It closes by itself at its end.
struct RoomView: View {
    let channelId: String
    @ObservedObject var store = ChannelStore.shared
    @ObservedObject var polls = PollStore.shared
    @ObservedObject var social = ChannelSocialStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var showShare = false
    @State private var draft = ""
    @State private var menu = false
    @State private var confirmDestroy = false
    @State private var showRoomInfo = false
    // Picked files waiting above the writing field (Android attachedUris).
    @State private var pending: [PendingFile] = []
    @State private var sharing: String?
    @State private var confirmLeave = false
    @State private var confirmClear = false
    @State private var newPoll = false
    @State private var editingPoll: ChannelPost?
    @State private var closePollAsk: String?
    @State private var selected: Set<String> = []
    @State private var replyTarget: ChannelPost?
    @State private var editTarget: ChannelPost?
    @State private var deleting = false
    @State private var pinAsk: String?
    @State private var highlight: String?
    @State private var searching = false
    @State private var query = ""
    @State private var searchPos = 0
    @State private var pickDate = false
    @State private var jumpDay: Date?
    @State private var picking = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var pickingDocs = false
    @State private var attaching = false
    @State private var showCamera = false
    @State private var viewer: ViewerState?
    @State private var viewOnceMode = false
    @State private var viewOnceOpen: ChannelViewOnce.Shown?
    @EnvironmentObject var account: Account

    private var me: String { ChannelCreator.isMine(channelId) ? channelId : (store.channel(channelId)?.memberPk ?? "") }
    private var isCreator: Bool { ChannelCreator.isMine(channelId) }
    private func author(_ p: ChannelPost) -> String { p.author ?? channelId }
    // The creator's messages carry the room's name, the others their pseudonym.
    private func nameOf(_ pk: String) -> String { pk == channelId ? (store.channel(channelId)?.name ?? "") : roomPseudonym(pk) }
    private func preview(_ p: ChannelPost) -> String {
        if let s = PollSpec.parse(json: p.poll) { return "📊 " + s.question }
        if !p.text.isEmpty { return p.text }
        return p.files.first?.preview ?? ""
    }
    private var visible: [ChannelPost] { (store.channel(channelId)?.posts ?? []).filter { !$0.deleted } }
    private var matches: [String] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        return visible.reversed().filter { $0.text.localizedCaseInsensitiveContains(q) || $0.files.contains { $0.name.localizedCaseInsensitiveContains(q) } }.map(\.id)
    }

    var body: some View {
        let c = store.channel(channelId)
        VStack(spacing: 0) {
            if !selected.isEmpty {
                MessageSelectionBar(count: selected.count, actions: barActions(c), onClose: { selected = [] })
            } else if searching {
                ChatSearchBar(query: $query, count: matches.count, pos: searchPos,
                              onOlder: { searchPos += 1 }, onNewer: { searchPos -= 1 }, onPickDate: { pickDate = true },
                              onClose: { searching = false; query = ""; highlight = nil })
            } else {
                header(c)
            }
            Divider().overlay(Palette.border)
            if isCreator { ChannelRequestsBanner(channelId: channelId) }
            let pinned = (c?.pinnedIds ?? []).compactMap { id in visible.first { $0.id == id } }
            ScrollViewReader { proxy in
                VStack(spacing: 0) {
                    if !pinned.isEmpty {
                        PinnedBanner(texts: pinned.map { ($0.id, preview($0)) }) { id in bringToView(id, proxy) }
                    }
                    messages(c, proxy: proxy)
                }
                .onChange(of: query) { _, _ in searchPos = 0; showMatch(proxy) }
                .onChange(of: searchPos) { _, _ in showMatch(proxy) }
                .onChange(of: jumpDay) { _, day in
                    guard let day else { return }
                    jumpDay = nil
                    if let p = visible.first(where: { Double($0.ts) >= day.timeIntervalSince1970 }) ?? visible.last { bringToView(p.id, proxy) }
                }
            }
            .background(ChatBackground().ignoresSafeArea())
            .overlay(alignment: .top) {
                // Reactions offered while exactly one message is selected (not a poll), as in a group.
                if selected.count == 1, let id = selected.first, let p = visible.first(where: { $0.id == id }), p.poll == nil, c?.reactionsOpen ?? true {
                    ReactionBar(mine: social.reactions(channelId, post: id)[me]?.e.nilIfEmpty) { e in
                        selected = []
                        Task { await ChannelSocial.react(channelId, post: id, emoji: e) }
                    }
                    .padding(.top, 6)
                }
            }
            // Only while one may write (Android canWrite): not ended or closed, admitted, not refused.
            if canWrite(store.channel(channelId)) { composer() }
        }
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { if ChannelOpen.infoFor == channelId { ChannelOpen.infoFor = nil; showRoomInfo = true } }
        .navigationDestination(isPresented: $showRoomInfo) { ChannelInfoView(channelId: channelId, onRemoved: { dismiss() }, onSearch: { showRoomInfo = false; searching = true }) }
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
        .sheet(isPresented: Binding(get: { sharing != nil }, set: { if !$0 { sharing = nil } })) {
            ActivityView(items: [sharing ?? ""]).presentationDetents([.medium, .large])
        }
        .photosPicker(isPresented: $picking, selection: $picked, maxSelectionCount: 20, matching: .any(of: [.images, .videos]))
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            Task { for item in items { if let x = await loadPicked(item) { pending.append(PendingFile(data: x.0, name: x.1, mime: x.2)) } } }
        }
        .fileImporter(isPresented: $pickingDocs, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                for u in urls {
                    let scoped = u.startAccessingSecurityScopedResource()
                    defer { if scoped { u.stopAccessingSecurityScopedResource() } }
                    if FileLimit.fits(u), let d = try? Data(contentsOf: u) { pending.append(PendingFile(data: d, name: u.lastPathComponent, mime: FileSender.mime(for: u), original: true)) }
                }
            }
        }
        .fullScreenCover(item: $viewer) { v in
            // Nothing leaves a room (§15): no save, share or forward.
            FileViewer(items: v.items, index: v.index, canExport: false, feed: v.feed, title: v.title, onClose: { viewer = nil })
        }
        .fullScreenCover(item: $viewOnceOpen) { s in
            ViewOnceView(url: s.url, kind: s.kind) { ChannelViewOnce.closed(channelId, s); viewOnceOpen = nil }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker(onDone: { d, n, m in showCamera = false; pending.append(PendingFile(data: d, name: n, mime: m)) }, onCancel: { showCamera = false })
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
        .navigationDestination(isPresented: $showShare) { ChannelShareView(channelId: channelId) }
    }

    // Avatar, name and countdown (a tap opens the room's info), the bell, then ⋮ (Android).
    private func header(_ c: ChannelRec?) -> some View {
        HStack(spacing: 0) {
            Button { dismiss() } label: {
                Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
            }
            .accessibilityIdentifier("back")
            // Only the title opens the info page, as in a channel (Android).
            ChannelAvatarView(channel: c, name: c?.name ?? "", size: 40)
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(c?.name ?? "").font(roboto(17, .bold)).foregroundStyle(Palette.textWhite).lineLimit(1)
                    if let end = c?.endsAt {
                        TimelineView(.periodic(from: .now, by: 60)) { ctx in
                            Text(String(format: String(localized: "Destroyed in %@", bundle: AppLanguage.bundle), roomTimeLeft(end)))
                                .font(roboto(13)).foregroundStyle(Palette.textMuted).lineLimit(1)
                        }
                    }
                }
                .padding(.leading, 10)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .onTapGesture { showRoomInfo = true }
            Button { if var ch = c { ch.muted.toggle(); store.upsert(ch) } } label: {
                Image((c?.muted ?? false) ? "ic_bell_off" : "ic_bell").renderingMode(.template).resizable()
                    .frame(width: 22, height: 22).foregroundStyle(Palette.textWhite).frame(width: 44, height: 48)
            }
            Button { menu = true } label: {
                Image(systemName: "ellipsis").rotationEffect(.degrees(90)).font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Palette.textWhite).frame(width: 44, height: 48)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 10)
        .background(Palette.bgDark2.ignoresSafeArea(edges: .top))
    }

    @ViewBuilder private func messages(_ c: ChannelRec?, proxy: ScrollViewProxy) -> some View {
        let posts = visible
        ZStack {
            if posts.isEmpty, c?.joinState == "refused" || (c?.joinState == "pending" && !isCreator) {
                Text(c?.joinState == "refused" ? "You no longer have access to this room." : "Your request has been sent. If space remains, you will enter the room as soon as the creator approves it.")
                    .font(roboto(14)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center).padding(32)
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    EncryptionBanner(text: "Room encrypted end to end. Only the people taking part in this room can read its messages. Everyone appears under a pseudonym: nobody, not even the creator, sees your COURA ID.")
                        .padding(.top, 8).padding(.bottom, 4)
                    ForEach(Array(posts.enumerated()), id: \.element.id) { i, p in
                        if i == 0 || !Calendar.current.isDate(Date(timeIntervalSince1970: TimeInterval(posts[i - 1].ts)), inSameDayAs: Date(timeIntervalSince1970: TimeInterval(p.ts))) {
                            DayLabel(text: dayLabelText(p.ts * 1000))
                        }
                        row(posts, i, proxy: proxy).id(p.id)
                    }
                }
                .padding(.vertical, 8)
            }
            .onAppear { if let last = posts.last { proxy.scrollTo(last.id, anchor: .bottom) } }
            .onChange(of: posts.count) { _, _ in if let last = visible.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } } }
            .refreshable { await refresh() }
        }
    }

    // One message: the group bubble (name and avatar once per run), its reply quote, reactions under it.
    @ViewBuilder private func row(_ posts: [ChannelPost], _ i: Int, proxy: ScrollViewProxy) -> some View {
        let p = posts[i]
        let mine = author(p) == me
        let first = i == 0 || author(posts[i - 1]) != author(p)
        let isSelected = selected.contains(p.id)
        let target = p.replyTo.flatMap { rid in posts.first { $0.id == rid } }
        let blocked = Set(store.channel(channelId)?.blocked ?? [])
        let reactions = social.reactions(channelId, post: p.id).filter { !blocked.contains($0.key) }.mapValues { ChatStore.Reaction(e: $0.e, at: $0.at) }
        VStack(spacing: 0) {
            // Shown on screen: its "seen" goes in the next receipt (§15).
            Color.clear.frame(height: 0).onAppear { if !mine { ChannelViews.markSeen(channelId, post: p.id) } }
            SwipeToReply(enabled: selected.isEmpty && canWrite(store.channel(channelId)) && !p.id.hasPrefix("local-"), onReply: { editTarget = nil; replyTarget = p }) {
                // Ticks on my own, as in a group: sent, received by at least one participant, seen by one (§15, §5.9).
                MessageBubble(message: ChatStore.Message(id: p.id, text: shownText(p), ts: p.ts * 1000, sent: mine,
                                                         status: p.status == "sending" ? "sending" : p.status == "failed" ? "error"
                                                             : (p.seenCount ?? 0) > 0 ? "seen" : (p.recvCount ?? 0) > 0 ? "delivered" : "sent",
                                                         editedAt: p.editedAt.map { $0 * 1000 }, file: p.files.count == 1 || !album(p).isEmpty ? p.files[0] : nil, poll: p.poll,
                                                         preview: p.preview, opened: p.files.first?.opened), lineFactor: 1.375,
                              senderName: nameOf(author(p)), senderColor: AvatarColors.brightColor(author(p)),
                              avatarId: author(p), showSender: first,
                              quote: p.replyTo == nil ? nil : (target.map { nameOf(author($0)) }, target.map(preview) ?? String(localized: "Message unavailable", bundle: AppLanguage.bundle)),
                              onQuoteTap: target == nil || !selected.isEmpty ? nil : { bringToView(target!.id, proxy) },
                              pinnedMark: store.channel(channelId)?.pinnedIds.contains(p.id) == true,
                              onFile: selected.isEmpty && p.files.count == 1 ? { open(p) } : nil,
                              myId: me,
                              pollVotes: p.poll == nil ? [] : roomVotes(p.id),
                              onPollVote: { ch, o, t in Task { await ChannelSocial.vote(channelId, post: p.id, choices: ch, other: o, otherText: t) } },
                              album: album(p),
                              onAlbumOpen: selected.isEmpty ? { cm in if let i = album(p).firstIndex(where: { $0.id == cm.id }) { open(p, i) } } : nil, selected: isSelected)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(mine ? "roomBubbleSent" : "roomBubbleReceived")
            }
            if !reactions.isEmpty {
                ReactionChips(reactions: reactions, myId: me, sent: mine, showCounts: true, nameOf: nameOf,
                              onRemoveMine: { Task { await ChannelSocial.react(channelId, post: p.id, emoji: "") } })
                    .padding(.leading, mine ? 0 : 38)
            }
        }
        .padding(.vertical, 2)
        .background(isSelected ? Palette.accentBlue.opacity(0.2) : highlight == p.id ? Palette.accentBlue.opacity(0.16) : .clear)
        .contentShape(Rectangle())
        .onTapGesture {
            guard !selected.isEmpty else { return }
            if isSelected { selected.remove(p.id) } else { selected.insert(p.id) }
        }
        .onLongPressGesture(minimumDuration: 0.4) {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            if selected.isEmpty { selected.insert(p.id) }
        }
    }

    // One file per message (a caption beside it); several in one item, from an older app: their names.
    private func shownText(_ p: ChannelPost) -> String {
        if p.files.count < 2 || !album(p).isEmpty { return p.text }
        return (p.files.map { "📎 " + $0.preview } + (p.text.isEmpty ? [] : [p.text])).joined(separator: "\n")
    }

    // A file: fetched first; a photo or a video then opens here.
    private func open(_ p: ChannelPost, _ i: Int = 0) {
        guard i < p.files.count else { return }
        if ChannelViewOnce.open(channelId, post: p, index: i, mine: author(p) == me, show: { viewOnceOpen = ChannelViewOnce.Shown(post: p.id, index: i, url: $0, kind: $1) }) { return }
        let f = p.files[i]
        if let u = f.localURL, FileManager.default.fileExists(atPath: u.path) {
            if f.kind != "audio" { viewer = viewerFor(p, i) }
            return
        }
        let cid = channelId
        MediaDownloads.shared.fetch(f, message: p.id + "-\(i)") { done in
            guard var c = ChannelStore.shared.channel(cid), let pi = c.posts.firstIndex(where: { $0.id == p.id }), i < c.posts[pi].files.count else { return }
            c.posts[pi].files[i] = done
            ChannelStore.shared.upsert(c)
        }
    }

    // The files of a post as the viewer's pages: its photos and videos together, any other alone.
    private func viewerFor(_ p: ChannelPost, _ i: Int) -> ViewerState {
        let page = { (k: Int) in ChatStore.Message(id: p.id + "-\(k)", text: "", ts: p.ts * 1000, sent: author(p) == me, status: "sent", file: p.files[k]) }
        let media = { (k: Int) in p.files[k].kind == "image" || p.files[k].kind == "video" }
        let who = author(p) == me ? String(localized: "You", bundle: AppLanguage.bundle) : nameOf(author(p))
        guard media(i) else { return ViewerState(items: [page(i)], index: 0, title: who) }
        let ks = p.files.indices.filter { media($0) && p.files[$0].viewOnce != true && p.files[$0].localURL != nil }
        if p.files[i].kind == "video" || ks.count < 2 { return ViewerState(items: [page(i)], index: 0, title: who) }
        return ViewerState(items: ks.map(page), index: ks.firstIndex(of: i) ?? 0, feed: true, title: who)
    }

    // Several photos or videos of one message: its album (Android's grid), each with its own id.
    private func album(_ p: ChannelPost) -> [ChatStore.Message] {
        guard p.files.count > 1, p.files.allSatisfy({ $0.kind == "image" || $0.kind == "video" }) else { return [] }
        return p.files.indices.map { i in ChatStore.Message(id: p.id + "-\(i)", text: "", ts: p.ts * 1000, sent: author(p) == me, status: "sent", file: p.files[i]) }
    }

    // Photos and videos (metadata gone) or documents: each uploaded, then one message each, the
    // caption with the last (Android sendChannelFiles).
    private func sendPicked(_ items: [PhotosPickerItem]) {
        let caption = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = ""
        Task {
            var loaded: [(Data, String, String)] = []
            for item in items { if let x = await loadPicked(item) { loaded.append(x) } }
            await upload(loaded, caption: caption)
        }
    }

    private func sendDocuments(_ urls: [URL]) {
        var loaded: [(Data, String, String)] = []
        for u in urls {
            let scoped = u.startAccessingSecurityScopedResource()
            defer { if scoped { u.stopAccessingSecurityScopedResource() } }
            if FileLimit.fits(u), let d = try? Data(contentsOf: u) { loaded.append((d, u.lastPathComponent, FileSender.mime(for: u))) }
        }
        Task { await upload(loaded, caption: "") }
    }

    // A voice message, disguised first when this room's voice disguise is on (as in a group).
    private func sendVoice(_ data: Data, _ secs: Int) {
        let mode = VoiceDisguise.sendMode(channelId)
        guard mode != VoiceDisguise.off else { Task { await upload([(data, "voice.aac", "audio/aac")], caption: "", voiceSeconds: secs) }; return }
        Task.detached {
            let out = VoiceDisguise.apply(data, mode: mode)
            await MainActor.run {
                guard let out else { Toast.shared.show(String(localized: "Couldn't disguise the voice: the message was not sent.", bundle: AppLanguage.bundle)); return }
                Task { await upload([(out, "voice.aac", "audio/aac")], caption: "", voiceSeconds: secs) }
            }
        }
    }

    private func upload(_ loaded: [(Data, String, String)], caption: String, voiceSeconds: Int? = nil) async {
        guard let sk = account.privateKey() else { return }
        // View-once (Android): each file on its own, never in an album, no preview.
        if viewOnceMode {
            viewOnceMode = false
            for (n, x) in loaded.enumerated() {
                guard var a = await FileSender.prepare(x.0, name: x.1, mime: x.2, id: UUID().uuidString.lowercased(), voiceSeconds: voiceSeconds) else { continue }
                if ViewOnce.kinds.contains(a.kind) { a.viewOnce = true; a.thumb = nil }
                guard let up = await FileSender.upload(a, accountSk: sk),
                      await ChannelCreator.publishRoomPost(channelId, text: n == loaded.count - 1 ? caption : "", files: [up]) else {
                    Toast.shared.show(String(localized: "Upload failed", bundle: AppLanguage.bundle)); continue
                }
            }
            return
        }
        // Several photos or videos: one message with all of them, up to 20 (Android MAX_POST_FILES),
        // shown as an album; the caption with the last.
        let media = loaded.allSatisfy { $0.2.hasPrefix("image/") || $0.2.hasPrefix("video/") }
        if loaded.count > 1 && media {
            let chunks = stride(from: 0, to: loaded.count, by: 20).map { Array(loaded[$0..<min($0 + 20, loaded.count)]) }
            for (n, chunk) in chunks.enumerated() {
                var ups: [Attachment] = []
                for x in chunk {
                    if let a = await FileSender.prepare(x.0, name: x.1, mime: x.2, id: UUID().uuidString.lowercased()),
                       let up = await FileSender.upload(a, accountSk: sk) { ups.append(up) }
                }
                guard !ups.isEmpty, await ChannelCreator.publishRoomPost(channelId, text: n == chunks.count - 1 ? caption : "", files: ups) else {
                    Toast.shared.show(String(localized: "Upload failed", bundle: AppLanguage.bundle)); continue
                }
            }
            return
        }
        for (n, x) in loaded.enumerated() {
            guard let a = await FileSender.prepare(x.0, name: x.1, mime: x.2, id: UUID().uuidString.lowercased(), voiceSeconds: voiceSeconds),
                  let up = await FileSender.upload(a, accountSk: sk),
                  await ChannelCreator.publishRoomPost(channelId, text: n == loaded.count - 1 ? caption : "", files: [up]) else {
                Toast.shared.show(String(localized: "Upload failed", bundle: AppLanguage.bundle)); continue
            }
        }
    }

    private func bringToView(_ id: String, _ proxy: ScrollViewProxy) {
        withAnimation { proxy.scrollTo(id, anchor: .center) }
        highlight = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if highlight == id { highlight = nil } }
    }

    private func showMatch(_ proxy: ScrollViewProxy) {
        let list = matches
        guard searchPos >= 0, searchPos < list.count else { highlight = nil; return }
        highlight = list[searchPos]
        withAnimation { proxy.scrollTo(list[searchPos], anchor: .center) }
    }

    // Android canWrite: the room still on and not closed, my request accepted (or mine), not refused.
    private func canWrite(_ c: ChannelRec?) -> Bool {
        guard let c else { return false }
        let awaiting = !isCreator && c.joinState != "member"
        return c.closedByMe != true && Int64(TrustedClock.now) < (c.endsAt ?? Int64.max) && !awaiting && c.joinState != "refused"
    }

    // The writing bar: the message answered or edited above it, polls beside the field.
    @ViewBuilder private func composer() -> some View {
        if let t = replyTarget {
            ReplyComposerBar(author: nameOf(author(t)), preview: preview(t)) { replyTarget = nil }
        }
        if let t = editTarget {
            ReplyComposerBar(author: String(localized: "Edit", bundle: AppLanguage.bundle), preview: t.text) { editTarget = nil; draft = "" }
        }
        // The group's writing bar: files, camera, voice when the room allows it (Android ChannelComposer).
        if editTarget == nil && pending.isEmpty { ChannelComposePreview(text: draft) }
        if !pending.isEmpty { AttachmentTray(files: $pending, viewOnce: $viewOnceMode) }
        InputBar(text: $draft, onSend: send, onAttach: { attaching = true }, onCamera: { showCamera = true },
                 onVoice: { data, secs in sendVoice(data, secs) }, disguiseConv: channelId, hasAttachments: !pending.isEmpty, viewOnce: $viewOnceMode, allowVoice: store.channel(channelId)?.voice ?? true, recordingHeight: 48)
    }

    private func send() {
        if !pending.isEmpty {
            let files = pending
            pending = []
            let caption = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            draft = ""
            Task { await upload(files.map { ($0.data, $0.name, $0.mime) }, caption: caption) }
            return
        }
        let text = String(draft.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4096))
        guard !text.isEmpty else { return }
        draft = ""
        let edit = editTarget, reply = replyTarget
        editTarget = nil; replyTarget = nil
        Task {
            let ok: Bool
            if let edit {
                ok = text == edit.text ? true : await ChannelCreator.editPost(channelId, postId: edit.id, text: text)
            } else {
                ok = await ChannelCreator.publishRoomPost(channelId, text: text, replyTo: reply?.id)
            }
            if !ok { Toast.shared.show(String(localized: "Upload failed", bundle: AppLanguage.bundle)) }
        }
    }

    // Votes counted in the room: blocked people's left out (Android).
    private func roomVotes(_ postId: String) -> [PollVote] {
        let blocked = Set(store.channel(channelId)?.blocked ?? [])
        return polls.votes("ch:" + channelId, postId).filter { !blocked.contains($0.voter) }
    }

    // The groups' selection bar, without copy, save, share or forward (§15): pin (the creator), edit
    // one's own text or poll, close a poll, take one's vote back, delete.
    private func barActions(_ c: ChannelRec?) -> [MessageSelectionBar.Action] {
        let chosen = visible.filter { selected.contains($0.id) }
        var list: [MessageSelectionBar.Action] = [.init(id: "delete", label: "Delete", icon: "ic_delete_trash", rank: 0) { deleting = true }]
        guard chosen.count == 1, let p = chosen.first else { return list }
        let nowMs = Int64(TrustedClock.now * 1000)
        if isCreator {
            let pinnedNow = c?.pinnedIds.contains(p.id) == true
            list.append(.init(id: "pin", label: pinnedNow ? "Unpin" : "Pin", icon: pinnedNow ? "coura_pin_filled" : "coura_pin", rank: 3) {
                selected = []
                if pinnedNow { Task { await ChannelCreator.pinPost(channelId, postId: p.id, pinned: false) } } else { pinAsk = p.id }
            })
        }
        if author(p) == me && canWrite(c) {
            if let spec = PollSpec.parse(json: p.poll) {
                let open = spec.closedAt == nil && (spec.endTime.map { $0 > nowMs / 1000 } ?? true)
                let anyVote = roomVotes(p.id).contains { !$0.choices.isEmpty || $0.other }
                if open {
                    list.append(.init(id: "closePoll", label: "Close the poll", icon: "", rank: 8) { selected = []; closePollAsk = p.id })
                }
                if open && !anyVote && nowMs - p.ts * 1000 < Reactions.editWindowMs {
                    list.append(.init(id: "edit", label: "Edit", icon: "coura_edit", rank: 4) { selected = []; editingPoll = p })
                }
            } else if p.files.isEmpty && !p.text.isEmpty && nowMs - p.ts * 1000 < Reactions.editWindowMs {
                // Same rule as a group message: one's own text, within the edit window.
                list.append(.init(id: "edit", label: "Edit", icon: "coura_edit", rank: 4) {
                    selected = []; replyTarget = nil; editTarget = p; draft = p.text
                })
            }
        }
        // A poll I voted in: take my vote back, as in a group.
        if let spec = PollSpec.parse(json: p.poll) {
            let open = spec.closedAt == nil && (spec.endTime.map { $0 > nowMs / 1000 } ?? true)
            if open && spec.revote && roomVotes(p.id).contains(where: { $0.voter == me && (!$0.choices.isEmpty || $0.other) }) {
                list.append(.init(id: "retract", label: "Take back my vote", icon: "", rank: 8) {
                    selected = []
                    Task { await ChannelSocial.vote(channelId, post: p.id, choices: [], other: false, otherText: "") }
                })
            }
        }
        return list
    }

    // Deleting: for everyone one's own messages, anyone's for the creator (§15); else from this phone.
    private func deleteSelected(forEveryone: Bool) {
        let ids = selected
        selected = []; deleting = false
        if forEveryone {
            for id in ids { Task { await ChannelCreator.deletePost(channelId, postId: id) } }
        } else if var ch = store.channel(channelId) {
            for i in ch.posts.indices where ids.contains(ch.posts[i].id) { ch.posts[i].deleted = true; ch.posts[i].text = ""; ch.posts[i].files = [] }
            store.upsert(ch)
        }
    }

    // The room's menu (Android's): info, search, share, mute, clear, destroy (creator) or leave.
    private func menuItems(_ c: ChannelRec?) -> [(String, String)] {
        var items: [(String, String)] = [("info", "Room info"), ("search", "Search")]
        if isCreator || (c?.share == true && c?.shareLink != nil) { items.append(("share", "Share room")) }
        items.append(("mute", (c?.muted ?? false) ? "ctx.channel.unmute" : "Mute"))
        items.append(("clear", "Clear content"))
        items.append(isCreator ? ("destroy", "Destroy the room now") : ("leave", "Leave the room"))
        return items
    }

    private func pick(_ id: String, _ c: ChannelRec?) {
        menu = false
        switch id {
        // The share page with its QR code (Android ChannelShareModal), not the bare share sheet.
        case "share": showShare = true
        case "mute": if var ch = c { ch.muted.toggle(); store.upsert(ch) }
        case "approve":
            let on = ChannelCreator.own(channelId)?.approve != true
            if on { Toast.shared.show("Nobody joins the room until you accept them.") }
            Task { await ChannelCreator.setApproval(channelId, on: on) }
        case "leave": confirmLeave = true
        case "info": showRoomInfo = true
        case "search": searching = true
        case "clear": confirmClear = true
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
                                confirmLabel: "Destroy the room now", onCancel: { confirmDestroy = false }) {
                confirmDestroy = false
                Task { await ChannelCreator.closeChannel(channelId); dismiss() }
            }
        }
        if confirmLeave {
            DeleteConfirmDialog(title: "Leave the room", confirmLabel: "Leave the room", onCancel: { confirmLeave = false }) {
                confirmLeave = false
                Task { await ChannelEngine.leave(channelId) }
                dismiss()
            }
        }
        if confirmClear {
            ChannelClearDialog(channelId: channelId, creator: isCreator) { confirmClear = false }
        }
        if deleting {
            let chosen = visible.filter { selected.contains($0.id) }
            MessageDeleteDialog(allMine: !chosen.isEmpty && chosen.allSatisfy { isCreator || author($0) == me },
                                onForMe: { deleteSelected(forEveryone: false) },
                                onForEveryone: { deleteSelected(forEveryone: true) },
                                onCancel: { deleting = false })
        }
        if let id = pinAsk {
            PinDurationDialog(onDismiss: { pinAsk = nil }) { dur in
                pinAsk = nil
                Task { await ChannelCreator.pinPost(channelId, postId: id, pinned: true, dur: dur) }
            }
        }
        if let pid = closePollAsk {
            DeleteConfirmDialog(title: "Close the poll?", message: "Nobody will be able to vote any more. The results stay visible.",
                                confirmLabel: "Close the poll", onCancel: { closePollAsk = nil }) {
                closePollAsk = nil
                Task { await ChannelCreator.closePoll(channelId, postId: pid) }
            }
        }
        if attaching {
            AttachSheet(onPick: { id in
                attaching = false
                switch id {
                case "gallery": picking = true
                case "files": pickingDocs = true
                case "camera": showCamera = true
                case "poll": newPoll = true
                default: break
                }
            }, onClose: { attaching = false })
        }
        if pickDate {
            ChatDatePicker(onPick: { d in pickDate = false; jumpDay = d }, onDismiss: { pickDate = false })
        }
    }

    private func refresh() async {
        if isCreator { await ChannelCreator.admit(channelId) }
        await ChannelEngine.sync(channelId)
        await ChannelSocial.sync(channelId)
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
    // An end chosen with "+" (seconds), between 1 hour and 30 days from now; nil: a duration above.
    @State private var customEnd: Int64?
    @State private var pickingEnd = false
    @State private var askMax = false
    @State private var maxDraft = ""
    private let durations: [(Int64, LocalizedStringKey)] = [(6 * 3600, "6 hours"), (86_400, "24 hours"), (7 * 86_400, "7 days"), (15 * 86_400, "15 days"), (30 * 86_400, "30 days")]

    var body: some View {
        let can = !name.trimmingCharacters(in: .whitespaces).isEmpty && !creating
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    Button { dismiss() } label: { Image(systemName: "xmark").font(.system(size: 18, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 32, height: 32) }
                    Text("New ephemeral room").font(roboto(17, .bold)).foregroundStyle(Palette.textWhite)
                    Spacer()
                    Button(action: create) {
                        HStack(spacing: 8) {
                            if creating { ProgressView().tint(.white).scaleEffect(0.7); Text("ctx.channel.creating") } else { Text("Create →") }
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
                        RoomUnderlinedField(text: $name, hint: "Room name", max: 64, size: 17, lines: 1...1)
                        RoomUnderlinedField(text: $about, hint: "Description (optional)", max: 512, size: 15, lines: 1...8)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                }
                InfoSectionTitle(text: "Room lifetime")
                InfoCard {
                    chips(durations.map { ($0.0, $0.1) }, selected: customEnd == nil ? duration : -1,
                          custom: customEnd.map { String(format: String(localized: "Until %@", bundle: AppLanguage.bundle), endLabel($0)) },
                          onCustom: { pickingEnd = true }) { duration = $0; customEnd = nil }
                    .padding(14)
                }
                InfoSectionTitle(text: "Participants")
                InfoCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Maximum number").font(roboto(15)).foregroundStyle(Palette.textWhite)
                        chips([(0, "No limit"), (5, "5"), (10, "10"), (20, "20"), (50, "50")].map { (Int64($0.0), LocalizedStringKey($0.1)) },
                              selected: Int64(maxMembers), custom: [0, 5, 10, 20, 50].contains(maxMembers) ? nil : String(maxMembers),
                              onCustom: { maxDraft = maxMembers > 0 ? String(maxMembers) : ""; askMax = true }) { maxMembers = Int($0) }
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
        .sheet(isPresented: $pickingEnd) {
            RoomEndPicker(initial: customEnd.map { Date(timeIntervalSince1970: TimeInterval($0)) } ?? Date().addingTimeInterval(2 * 86_400)) { d in
                pickingEnd = false
                guard let d else { return }
                let end = Int64(d.timeIntervalSince1970), now = Int64(TrustedClock.now)
                if end - now < 3600 || end - now > 30 * 86_400 { Toast.shared.show(String(localized: "Choose an end between 1 hour and 30 days from now.", bundle: AppLanguage.bundle)) }
                else { customEnd = end }
            }
            .presentationDetents([.medium])
        }
        // A number of one's own: the creator counts, so at least 2 (Android).
        .alert(String(localized: "Maximum number", bundle: AppLanguage.bundle), isPresented: $askMax) {
            TextField(String(localized: "E.g. 8", bundle: AppLanguage.bundle), text: Binding(get: { maxDraft }, set: { maxDraft = String($0.filter(\.isNumber).prefix(7)) }))
                .keyboardType(.numberPad)
            Button(String(localized: "Cancel", bundle: AppLanguage.bundle), role: .cancel) {}
            Button(String(localized: "OK", bundle: AppLanguage.bundle)) { if let n = Int(maxDraft), n >= 2 { maxMembers = n } }
        }
    }

    private func endLabel(_ secs: Int64) -> String {
        let f = DateFormatter()
        f.locale = AppLanguage.locale
        f.setLocalizedDateFormatFromTemplate("dMMMjjmm")
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(secs)))
    }


    // The choices, then "+" (Android RoomChoiceChips): the custom value shown on it once chosen.
    private func chips(_ options: [(Int64, LocalizedStringKey)], selected: Int64, custom: String? = nil, onCustom: (() -> Void)? = nil,
                       _ pick: @escaping (Int64) -> Void) -> some View {
        FlowLayout(spacing: 8) {
            ForEach(options, id: \.0) { value, label in
                chip(Text(label), on: custom == nil && selected == value) { pick(value) }
            }
            if let onCustom {
                chip(Text(verbatim: custom ?? "+"), on: custom != nil, action: onCustom)
            }
        }
    }

    private func chip(_ label: Text, on: Bool, action: @escaping () -> Void) -> some View {
        label.font(roboto(14)).foregroundStyle(on ? .white : Palette.textWhite).lineLimit(1)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 18).fill(on ? Palette.appAccent : .clear))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(on ? Palette.appAccent : Palette.border, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 18))
            .onTapGesture(perform: action)
    }

    private func switchRow(_ label: LocalizedStringKey, _ note: LocalizedStringKey?, _ on: Binding<Bool>) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 0) {
                Text(label).font(roboto(15)).foregroundStyle(Palette.textWhite)
                if let note { Text(note).font(roboto(12)).foregroundStyle(Palette.textMuted).lineSpacing(2) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            CouraSwitch(isOn: on)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .contentShape(Rectangle())
        .onTapGesture { on.wrappedValue.toggle() }
    }

    private func create() {
        guard let sk = account.privateKey() else { return }
        creating = true
        Task {
            if let _ = await ChannelCreator.create(name: name.trimmingCharacters(in: .whitespaces), about: about.trimmingCharacters(in: .whitespacesAndNewlines),
                                                  retention: 5, comments: false, accountSk: sk,
                                                  roomSecs: customEnd.map { max(3600, $0 - Int64(TrustedClock.now)) } ?? duration, maxMembers: maxMembers,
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

// Date then time, between 1 hour and 30 days from now (Android's date then time dialogs).
private struct RoomEndPicker: View {
    let initial: Date
    let onDone: (Date?) -> Void
    @State private var date = Date()
    var body: some View {
        VStack(spacing: 12) {
            DatePicker("", selection: $date, in: Date().addingTimeInterval(3600)...Date().addingTimeInterval(30 * 86_400),
                       displayedComponents: [.date, .hourAndMinute])
                .datePickerStyle(.wheel).labelsHidden()
            HStack {
                Button { onDone(nil) } label: { Text("Cancel").font(roboto(15, .bold)).foregroundStyle(Palette.accentBlue) }
                Spacer()
                Button { onDone(date) } label: { Text("OK").font(roboto(15, .bold)).foregroundStyle(Palette.accentBlue) }
            }
            .padding(.horizontal, 24)
        }
        .padding(.vertical, 16)
        .onAppear { date = initial }
    }
}

// A member's pseudonym as Android names it (pseudonymName): "Subscriber-1234" in a channel,
// "Participant-1234" in a room.
@MainActor
// The creator's own nickname for a member wins (Android rememberMemberNicknames).
func channelPseudonym(_ pk: String, channelId: String) -> String {
    if let nick = ChannelNicknames.all(channelId)[pk] { return nick }
    return channelPseudonymRaw(pk, channelId: channelId)
}

@MainActor
func channelPseudonymRaw(_ pk: String, channelId: String) -> String {
    if ChannelStore.shared.channel(channelId)?.isRoom == true { return roomPseudonym(pk) }
    let n = (UInt64(pk.prefix(8), radix: 16) ?? 0) % 10000
    return String(format: String(localized: "Subscriber-%@", bundle: AppLanguage.bundle), String(format: "%04d", n))
}

// Creator: its own names for this channel's members (Android setMemberNickname), on this phone
// only: never sent. Blank removes one.
enum ChannelNicknames {
    private static func key(_ channelId: String) -> String { "coura.channelNick." + channelId }
    static func all(_ channelId: String) -> [String: String] {
        AccountSpace.current.defaults.dictionary(forKey: key(channelId)) as? [String: String] ?? [:]
    }
    static func set(_ channelId: String, member: String, name: String) {
        var d = all(channelId)
        let nick = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(32))
        if nick.isEmpty { d[member] = nil } else { d[member] = nick }
        AccountSpace.current.defaults.set(d, forKey: key(channelId))
    }
}

// Android UnderlinedField (accent off): the text, then a line that turns blue and thicker on focus.
struct RoomUnderlinedField: View {
    @Binding var text: String
    let hint: LocalizedStringKey
    let max: Int
    let size: CGFloat
    let lines: ClosedRange<Int>
    @FocusState private var focused: Bool
    var body: some View {
        VStack(spacing: 0) {
            TextField("", text: Binding(get: { text }, set: { text = String($0.prefix(max)) }),
                      prompt: Text(hint).foregroundColor(Palette.textMuted), axis: lines.upperBound > 1 ? .vertical : .horizontal)
                .font(roboto(size)).foregroundStyle(Palette.textWhite).tint(Palette.appAccent).lineLimit(lines)
                .focused($focused)
                .padding(.vertical, 6)
            Rectangle().fill(focused ? Palette.appAccent : Palette.textMuted.opacity(0.6)).frame(height: focused ? 2 : 1)
        }
    }
}

// Android FlowRow: items side by side at their own width, wrapping to the next line.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0 && x + s.width > width { y += row + spacing; x = 0; row = 0 }
            x += s.width + spacing
            row = Swift.max(row, s.height)
            widest = Swift.max(widest, x - spacing)
        }
        return CGSize(width: proposal.width ?? widest, height: y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX && x + s.width > bounds.maxX { y += row + spacing; x = bounds.minX; row = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing
            row = Swift.max(row, s.height)
        }
    }
}
