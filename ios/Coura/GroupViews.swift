import SwiftUI
import PhotosUI

// A group conversation, as Android's GroupChatScreen: the header (group avatar, name, member count),
// COURA's wallpaper, the bubbles with the sender's name in their color, the writing bar.
struct GroupChatView: View {
    let groupId: String
    var onInfo: () -> Void = {}
    @EnvironmentObject var account: Account
    @EnvironmentObject var groups: GroupStore
    @EnvironmentObject var chats: ChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var selected: Set<String> = []
    @State private var deleting = false
    @State private var replyTarget: GroupStore.Message?
    @State private var editTarget: GroupStore.Message?
    @State private var forwardTexts: [ForwardItem]?
    @State private var savingFiles: [Attachment]?
    @State private var shareText: String?
    @State private var shareItems: [Any]?
    @State private var highlight: String?
    @State private var showMenu = false
    // The menu's "Add a member" (administrator): the adding screen over the chat (Android AddGroupMemberScreen).
    @State private var addingMembers = false
    // Picked files waiting above the writing field (Android attachedUris).
    @State private var pending: [PendingFile] = []
    @State private var callPulse = false
    @State private var showClear = false
    @State private var showLeave = false
    @State private var searching = false
    @State private var query = ""
    @State private var searchPos = 0
    @State private var pickDate = false
    @State private var showCallMenu = false
    @State private var atBottom = true
    @State private var showAttach = false
    @State private var showGallery = false
    @State private var showFiles = false
    @State private var showCamera = false
    @State private var newPoll = false
    @State private var editingPoll: GroupStore.Message?
    @State private var pollCloseAsk: GroupStore.Message?
    @State private var pendingPreview: LinkPreview?
    @State private var pendingImage: Data?
    @State private var previewLoading = false
    @State private var dismissedPreviewUrl: String?
    @State private var galleryItems: [PhotosPickerItem] = []
    @State private var viewer: ViewerState?
    @State private var viewOnceOpen: (GroupStore.Message, URL)?
    @State private var viewOnceMode = false
    @State private var sharingFile: URL?
    @State private var decrypting: URL?
    @State private var choosing = false
    @ObservedObject private var calls = GroupCallEngine.shared
    @ObservedObject private var polls = PollStore.shared
    @ObservedObject private var downloads = MediaDownloads.shared
    var onLeft: () -> Void = {}

    // A member shows under the name this phone gave them, else their ID.
    // Mentions: the members with the name this phone gives them (their id otherwise).
    private var mentionMembers: [(id: String, name: String)] {
        (groups.group(groupId)?.members ?? []).filter { $0 != account.couraId }.map { ($0, displayName($0)) }
    }
    // A received text with each "@Name" as this phone names that member.
    private func shownText(_ m: GroupStore.Message) -> String {
        guard !m.sent, let list = m.mentions, !list.isEmpty else { return m.text }
        return localizeMentions(m.text, list, myId: account.couraId ?? "", myName: account.displayName,
                                everyone: String(localized: "everyone", bundle: AppLanguage.bundle)) { id in
            mentionMembers.first { $0.id == id }?.name
        }
    }

    private func setMentionTargets() {
        var t: [String: String] = [:]
        for m in mentionMembers { t[m.name] = m.id }
        if !account.displayName.isEmpty, let me = account.couraId { t[account.displayName] = me }
        t[String(localized: "everyone", bundle: AppLanguage.bundle)] = mentionEveryoneId
        MentionHighlight.targets = t
        MentionHighlight.selfId = account.couraId
        MentionFlags.shared.clear(groupId)
    }

    private func displayName(_ id: String) -> String {
        if let c = chats.conversation(id), c.name != id { return c.name }
        return id
    }

    var body: some View {
        let group = groups.group(groupId)
        let selectedMsgs = (group?.messages ?? []).filter { selected.contains($0.id) }
        VStack(spacing: 0) {
            if !selected.isEmpty {
                MessageSelectionBar(count: selected.count, actions: barActions(selectedMsgs), onClose: { selected = [] })
            } else if searching {
                ChatSearchBar(query: $query, count: matches.count, pos: searchPos,
                              onOlder: { if searchPos < matches.count - 1 { searchPos += 1 } }, onNewer: { if searchPos > 0 { searchPos -= 1 } }, onPickDate: { pickDate = true },
                              onClose: { searching = false; query = ""; highlight = nil })
            } else {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                // Avatar, name and size open the group info, as on Android.
                HStack(spacing: 0) {
                    ProfileAvatar(id: groupId, name: group?.name ?? "", size: 36, fontSize: 13, isGroup: true)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(group?.name ?? "").font(roboto(16, .bold)).foregroundStyle(Palette.textWhite).lineLimit(1)
                        let n = group?.members.count ?? 0
                        if calls.activeCalls[groupId] != nil && calls.roomId != groupId {
                            // A call going on here that I am not in: the green badge (Android), not the member count.
                            HStack(spacing: 4) {
                                Image("ic_calls").renderingMode(.template).resizable().frame(width: 12, height: 12)
                                Text("Call in progress").font(roboto(12, .semibold))
                            }
                            .foregroundStyle(.white).padding(.horizontal, 8).padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color(hex: 0x00a884)))
                        } else {
                        // Members, then the group's disappearing delay when it has one ("· ⏱ 1 hour").
                        HStack(spacing: 0) {
                            (n == 1 ? Text("1 member") : Text("\(n) members")).font(roboto(12)).foregroundStyle(Palette.textMuted)
                            if let ttl = group?.ttl, ttl > 0, ttl < ChatPrefs.ttlNever {
                                Text("  ·  ⏱ " + String(localized: String.LocalizationValue(ChatPrefs.ttlLabel(ttl)), bundle: AppLanguage.bundle))
                                    .font(roboto(12)).foregroundStyle(Palette.textMuted).lineLimit(1)
                            }
                        }
                        }
                    }
                    .padding(.leading, 10)
                    Spacer()
                }
                .contentShape(Rectangle())
                .onTapGesture(perform: onInfo)
                .accessibilityIdentifier("groupTitle")
                // A call going on here that I am not in: the green icon joins it directly.
                let ongoing = calls.activeCalls[groupId].flatMap { calls.roomId == groupId ? nil : $0 }
                let adminsOnly = group?.onlyAdmins == true && !(group?.isAdmin(account.couraId ?? "") ?? false)
                Button {
                    if TorService.enabled { Toast.shared.show("🧅 Calls unavailable with Tor, to keep your IP hidden") }
                    else if let ongoing { calls.join(groupId, type: ongoing.callType, title: group?.name ?? "") }
                    // Only admins write here: only they start a call (Android group_call_admins_only).
                    else if adminsOnly { Toast.shared.show("Only admins can start a call in this group") }
                    else { showCallMenu = true }
                } label: {
                    Image("ic_calls").renderingMode(.template).resizable().frame(width: 24, height: 24)
                        .foregroundStyle(ongoing != nil ? Color(hex: 0x00a884)
                                         : Palette.textWhite.opacity(TorService.enabled || adminsOnly ? 0.3 : 1))
                        .scaleEffect(ongoing != nil && callPulse ? 1.25 : 1)
                        .animation(ongoing != nil ? .easeInOut(duration: 0.7).repeatForever(autoreverses: true) : .default, value: callPulse)
                        .onAppear { callPulse = true }
                        .frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("groupCall")
                Button { showMenu = true } label: {
                    Image(systemName: "ellipsis").rotationEffect(.degrees(90)).font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("groupMenu")
            }
            .padding(.horizontal, 4).padding(.vertical, 8)
            .background(Palette.bgDark2.ignoresSafeArea(edges: .top))
            }
            // A thin line under the header, whichever it is (Android HorizontalDivider).
            Divider().overlay(Palette.border)
            if let call = calls.activeCalls[groupId], calls.roomId != groupId, !calls.dismissed.contains(groupId), let me = account.couraId {
                GroupActiveCallBanner(groupName: group?.name ?? "", call: call, myId: me, nameOf: displayName,
                                      onJoin: { calls.join(groupId, type: call.callType, title: group?.name ?? "") },
                                      onDecline: { calls.dismissBanner(groupId) })
            }
            let pinned = group?.pinnedIds() ?? []
            if !pinned.isEmpty {
                PinnedBanner(items: pinned.compactMap { id in group?.messages.first { $0.id == id }.map { PinnedEntry(id: id, text: $0.text, file: $0.file) } }) { jumpTo = $0 }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        EncryptionBanner(wallpaper: ChatLooks.wallpaper(for: groupId))
                        // A voice or view-once message shows once its file is here, as in a chat.
                        let msgs = (group?.messages ?? []).filter { $0.sent || !downloads.hidesWhileArriving($0.id) }
                        ForEach(msgs.indices, id: \.self) { i in
                            // The day's name before its first message (Android DayLabel).
                            if i == 0 || !Calendar.current.isDate(Date(timeIntervalSince1970: TimeInterval(msgs[i].ts) / 1000),
                                                                   inSameDayAs: Date(timeIntervalSince1970: TimeInterval(msgs[i - 1].ts) / 1000)) {
                                DayLabel(text: dayLabelText(msgs[i].ts), wallpaper: ChatLooks.wallpaper(for: groupId))
                            }
                            row(msgs, i, proxy: proxy).id(msgs[i].id)
                        }
                        // Whether the end of the group is in view.
                        Color.clear.frame(height: 1)
                            .onAppear { atBottom = true }
                            .onDisappear { atBottom = false }
                    }
                    .padding(.bottom, 8)
                }
                // A new message is followed when the end was in view (or it is mine); someone reading
                // further up is left there (Android firstVisibleItemIndex <= 1).
                .onChange(of: group?.messages.count ?? 0) { _ in
                    if let last = groups.group(groupId)?.messages.last, atBottom || last.sent, selected.isEmpty {
                        withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
                // The keyboard coming up keeps the last message above the writing bar (Android imeVisible).
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                    if let last = groups.group(groupId)?.messages.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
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
                    guard let day, let m = (groups.group(groupId)?.messages ?? []).first(where: { $0.ts >= Int64(day.timeIntervalSince1970 * 1000) }) else { return }
                    withAnimation { proxy.scrollTo(m.id, anchor: .top) }
                }
            }
            .overlay(alignment: .top) {
                if selectedMsgs.count == 1, let target = selectedMsgs.first, let me = account.couraId {
                    ReactionBar(mine: target.reactions?[me]?.e.nilIfEmpty) { e in
                        selected = []
                        react(target.id, emoji: e)
                    }
                    .padding(.top, 6)
                }
            }
            if let t = replyTarget { ReplyComposerBar(author: author(t), preview: t.text, accent: t.sent ? Palette.accentBlue : AvatarColors.brightColor(t.senderId)) { replyTarget = nil } }
            if let t = editTarget { ReplyComposerBar(author: "Edit", preview: t.text) { editTarget = nil; draft = "" } }
            if editTarget == nil && (previewLoading || pendingPreview != nil) {
                PendingPreviewRow(loading: previewLoading, preview: pendingPreview, image: pendingImage) {
                    dismissedPreviewUrl = pendingPreview?.url; pendingPreview = nil; pendingImage = nil
                }
            }
            // Removed by an administrator: read-only, with a way to delete it. Only admins send: a
            // line in place of the input for the others (Android GroupChatScreen).
            if group?.removedMe == true {
                VStack(spacing: 4) {
                    Text("You are no longer part of this group.").font(roboto(13)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center)
                    Button { groups.delete(groupId); dismiss() } label: {
                        Text("Delete the group").font(roboto(14, .semibold)).foregroundStyle(Palette.danger)
                    }
                    .padding(.vertical, 6)
                }
                .frame(maxWidth: .infinity).padding(.horizontal, 16).padding(.vertical, 12)
                .background(Palette.bgDark2)
            } else if group?.onlyAdmins == true && !(group?.isAdmin(account.couraId ?? "") ?? false) {
                Text("Only admins can send messages").font(roboto(13)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity).padding(.horizontal, 16).padding(.vertical, 14)
            } else {
            MentionSuggestions(text: $draft, members: mentionMembers)
            if !pending.isEmpty { AttachmentTray(files: $pending, viewOnce: $viewOnceMode) }
            InputBar(text: $draft, onSend: { editTarget != nil ? submitEdit() : send() },
                     onAttach: { showAttach = true }, onCamera: { showCamera = true },
                     onVoice: { data, secs in sendFile(data, name: "voice.aac", mime: "audio/aac", voiceSeconds: secs) }, disguiseConv: groupId, hasAttachments: !pending.isEmpty,
                     viewOnce: $viewOnceMode, recordingHeight: 48)
            }
        }
        .background(ChatWallpaper(id: ChatLooks.wallpaper(for: groupId)).ignoresSafeArea())
        .environment(\.chatBubbleColor, ChatLooks.color(ChatLooks.bubble(for: groupId)))
        // Read receipts while the group is on screen (Android GroupChatScreen unreadIds).
        .modifier(SeenAndReceipts(conv: groupId, count: groups.group(groupId)?.messages.count ?? 0, send: sendGroupReadReceipts))
        .toolbar(.hidden, for: .navigationBar)
        .task(id: LinkPreview.firstUrl(draft)) {
            let url = LinkPreview.firstUrl(draft)
            guard let url, url != pendingPreview?.url, url != dismissedPreviewUrl, LinkPreview.enabled, editTarget == nil,
                  let sk = account.privateKey() else {
                if url == nil { pendingPreview = nil; pendingImage = nil; previewLoading = false }
                return
            }
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            previewLoading = true
            let r = await LinkPreview.fetch(url, accountSk: sk)
            guard !Task.isCancelled else { return }
            previewLoading = false
            pendingPreview = r?.0; pendingImage = r?.1
        }
        .onAppear { VoicePlayer.shared.sequence = { [groups, groupId] in (groups.group(groupId)?.messages ?? []).map { m in var x = ChatStore.Message(id: m.id, text: m.text, ts: m.ts, sent: m.sent, status: m.status, file: m.file); x.opened = m.opened; return x } }; GroupCallEngine.shared.viewingGroup = groupId; setMentionTargets(); groups.markRead(groupId); Notifier.shared.openConversation = groupId; Notifier.shared.clear(groupId); if draft.isEmpty { draft = Drafts.shared.text(groupId) } }
        .onDisappear { ExpandedTexts.shared.forget(); if GroupCallEngine.shared.viewingGroup == groupId { GroupCallEngine.shared.viewingGroup = nil }; MentionHighlight.targets = [:]; MentionHighlight.selfId = nil; MentionFlags.shared.clear(groupId); if editTarget == nil { Drafts.shared.set(draft, for: groupId) }; if Notifier.shared.openConversation == groupId { Notifier.shared.openConversation = nil } }
        .overlay {
            if let m = pollCloseAsk {
                DeleteConfirmDialog(title: "Close the poll?", message: "Nobody will be able to vote any more. The results stay visible.",
                                    confirmLabel: "Close the poll", onCancel: { pollCloseAsk = nil }) {
                    pollCloseAsk = nil
                    guard m.sent, var spec = PollSpec.parse(json: m.poll) else { return }
                    let at = Int64(TrustedClock.now * 1000)
                    spec.closedAt = at / 1000
                    groups.setPoll(spec.json, message: m.id, group: groupId)
                    sendToMembers(["type": "group_poll_close", "groupId": groupId, "id": m.id, "at": at])
                }
            }
            if showAttach {
                AttachSheet(onPick: { id in
                    showAttach = false
                    switch id {
                    case "gallery": showGallery = true
                    case "files": showFiles = true
                    case "camera": showCamera = true
                    case "poll": newPoll = true
                    default: break
                    }
                }, onClose: { showAttach = false })
            }
            if showCallMenu {
                GroupCallMenu(onClose: { showCallMenu = false }) { id in
                    showCallMenu = false
                    if id == "choose" { choosing = true } else { calls.join(groupId, type: id, title: group?.name ?? "") }
                }
            }
            if showMenu {
                let admin = group?.isAdmin(account.couraId ?? "") ?? false
                DropdownMenuView(items: [("info", "Group info")] + (admin ? [("add", "Add a member")] : []) +
                                 [("search", "Search"), ("clear", "Clear the chat"),
                                  ("mute", (group?.isMuted ?? false) ? "Unmute" : "Mute"),
                                  ("leave", "Leave the group")],
                                 top: 64, corner: 14, danger: ["leave"], onClose: { showMenu = false }) { id in
                    showMenu = false
                    switch id {
                    case "info": onInfo()
                    case "add": addingMembers = true
                    case "search": searching = true
                    case "clear": showClear = true
                    case "mute": groups.setMuted(!(group?.isMuted ?? false), group: groupId)
                    case "leave": showLeave = true
                    default: break
                    }
                }
            }
            if showClear {
                GroupClearDialog(amIAdmin: group?.isAdmin(account.couraId ?? "") ?? false,
                                 onForEveryone: { showClear = false; groups.clear(groupId); sendToMembers(["type": "group_clear_discussion", "groupId": groupId]) },
                                 onForMe: { showClear = false; groups.clear(groupId) },
                                 onCancel: { showClear = false })
            }
            if showLeave {
                DeleteConfirmDialog(title: "Leave this group?", confirmLabel: "Leave", onCancel: { showLeave = false }) {
                    showLeave = false
                    leaveGroup(groups: groups, account: account, groupId: groupId)
                    onLeft()
                }
            }
            if pickDate {
                ChatDatePicker(onPick: { d in pickDate = false; jumpDay = d }, onDismiss: { pickDate = false })
            }
            if deleting {
                MessageDeleteDialog(allMine: !selectedMsgs.isEmpty && selectedMsgs.allSatisfy(\.sent),
                                    onForMe: { deleteSelected(forEveryone: false) },
                                    onForEveryone: { deleteSelected(forEveryone: true) },
                                    onCancel: { deleting = false })
            }
            if let files = savingFiles { SaveFilesSheet(files: files) { savingFiles = nil } }
            if let id = pinAsk {
                PinDurationDialog(onDismiss: { pinAsk = nil }) { dur in pinAsk = nil; setPin(id, pinned: true, dur: dur) }
            }
        }
        .photosPicker(isPresented: $showGallery, selection: $galleryItems, maxSelectionCount: 20, matching: .any(of: [.images, .videos]))
        .onChange(of: galleryItems) { _, items in
            guard !items.isEmpty else { return }
            galleryItems = []
            Task {
                var loaded: [(Data, String, String)] = []
                for item in items { if let x = await loadPicked(item) { loaded.append(x) } }
                pending += loaded.map { PendingFile(data: $0.0, name: $0.1, mime: $0.2) }
            }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if FileLimit.fits(url), let d = try? Data(contentsOf: url) { pending.append(PendingFile(data: d, name: url.lastPathComponent, mime: FileSender.mime(for: url), original: true)) }
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker(onDone: { d, n, m in showCamera = false; pending.append(PendingFile(data: d, name: n, mime: m)) }, onCancel: { showCamera = false })
                .ignoresSafeArea()
        }
        // A .coura received here: its key asked in a dialog (Android FileViewer decrypt dialog).
        .overlay { if let u = decrypting { CouraKeyDialog(url: u) { decrypting = nil } } }
        .fullScreenCover(isPresented: $newPoll) {
            NewPollView(showHideNames: true, onDismiss: { newPoll = false }) { spec in newPoll = false; sendPoll(spec) }
        }
        .fullScreenCover(item: $editingPoll) { m in
            NewPollView(showHideNames: true, initial: PollSpec.parse(json: m.poll), onDismiss: { editingPoll = nil }) { spec in
                editingPoll = nil
                submitPollEdit(m, spec)
            }
        }
        .sheet(isPresented: Binding(get: { sharingFile != nil }, set: { if !$0 { sharingFile = nil } })) {
            if let sharingFile { ActivityView(items: [sharingFile]).presentationDetents([.medium, .large]) }
        }
        .fullScreenCover(isPresented: Binding(get: { viewOnceOpen != nil }, set: { if !$0 { discardViewOnce() } })) {
            if let o = viewOnceOpen { ViewOnceView(url: o.1, kind: o.0.file?.kind ?? "image", name: o.0.file?.name, senderId: o.0.senderId, senderName: chats.conversation(o.0.senderId)?.name ?? "") { discardViewOnce() } }
        }
        .sheet(isPresented: $addingMembers) {
            AddMembersView(exclude: Set(group?.members ?? []), onDone: { ids in
                addingMembers = false
                addGroupMembers(ids, groupId: groupId, groups: groups, chats: chats, account: account)
            })
            .presentationDetents([.large])
        }
        // The searched text marked in the bubbles while the search is open (Android ChatSearchHighlight).
        .onChange(of: query) { _, q in ChatSearchHighlight.shared.set(searching ? q.trimmingCharacters(in: .whitespaces) : "") }
        .onChange(of: searching) { _, on in ChatSearchHighlight.shared.set(on ? query.trimmingCharacters(in: .whitespaces) : "") }
        .onDisappear { ChatSearchHighlight.shared.set("") }
        .fullScreenCover(item: $viewer) { v in
            FileViewer(items: v.items, index: v.index, feed: v.feed, title: v.title,
                       onForward: { m in viewer = nil; DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { forwardTexts = [ForwardItem(text: m.text, file: m.file)] } },
                       onDelete: { m in viewer = nil; DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { selected = [m.id]; deleting = true } },
                       onClose: { viewer = nil })
        }
        .fullScreenCover(isPresented: $choosing) {
            GroupCallSelectView(members: (group?.members ?? []).filter { $0 != account.couraId }, nameOf: displayName,
                                onBack: { choosing = false }) { ids, type in
                choosing = false
                calls.join(groupId, type: type, title: group?.name ?? "", targets: ids)
            }
        }
        .fullScreenCover(isPresented: Binding(get: { forwardTexts != nil }, set: { if !$0 { forwardTexts = nil } })) {
            ForwardView(items: forwardTexts ?? [], onDismiss: { forwardTexts = nil })
        }
        .sheet(isPresented: Binding(get: { shareItems != nil }, set: { if !$0 { shareItems = nil } })) {
            if let shareItems { ActivityView(items: shareItems).presentationDetents([.medium, .large]) }
        }
        .sheet(isPresented: Binding(get: { shareText != nil }, set: { if !$0 { shareText = nil } })) {
            ActivityView(items: [shareText ?? ""]).presentationDetents([.medium, .large])
        }
    }

    @State private var jumpDay: Date?
    @State private var jumpTo: String?
    @State private var pinAsk: String?

    // Pinned for every member by an administrator (Android sendGroupPin).
    private func setPin(_ mid: String, pinned: Bool, dur: Int64) {
        let at = Int64(TrustedClock.now * 1000)
        if groups.applyPin(mid, group: groupId, pinned: pinned, at: at, durSec: dur) && pinned {
            groups.addNotice("📌 " + String(localized: "You pinned a message", bundle: AppLanguage.bundle), group: groupId, preview: false)
        }
        sendToMembers(["type": "group_pin", "groupId": groupId, "id": mid, "pin": pinned, "at": at, "dur": dur])
    }

    private var matches: [String] { searchMatches(groups.group(groupId)?.messages ?? [], query, text: { chatSearchText(text: $0.text, file: $0.file, poll: $0.poll, keyed: false) }, id: { $0.id }) }
    private func showMatch(_ proxy: ScrollViewProxy) {
        let list = matches
        guard searchPos >= 0, searchPos < list.count else { highlight = nil; return }
        highlight = list[searchPos]
        withAnimation { proxy.scrollTo(list[searchPos], anchor: .center) }
    }

    private func author(_ m: GroupStore.Message) -> String {
        m.sent ? String(localized: "You", bundle: AppLanguage.bundle) : displayName(m.senderId)
    }

    private func sendGroupReadReceipts() {
        guard UIApplication.shared.applicationState == .active, let g = groups.group(groupId), let id = account.couraId,
              let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        let ids = g.messages.filter { !$0.sent && $0.status == "delivered" && !$0.senderId.isEmpty && $0.trace != true }.map(\.id)
        guard !ids.isEmpty else { return }
        for mid in ids { groups.setStatus("read", message: mid, group: groupId) }
        let me = GroupMessenger.Identity(id: id, pubkeyHex: pub, privkey: sk, store: account.store)
        let gid = groupId, members = g.members
        Task { await GroupMessenger.sendReadReceipt(ids, groupId: gid, members: members, me: me) }
    }

    private func barActions(_ msgs: [GroupStore.Message]) -> [MessageSelectionBar.Action] {
        let texts = msgs.sorted { $0.ts < $1.ts }.map(\.text)
        var list: [MessageSelectionBar.Action] = [
            .init(id: "copy", label: "Copy", icon: "coura_copy", rank: 1) { UIPasteboard.general.string = texts.joined(separator: "\n"); selected = [] },
            // Save (downloaded files only): a plain copy or an encrypted .coura (Android SaveFileModal).
            .init(id: "save", label: "Save", icon: "coura_save", rank: 2) {
                let files = msgs.compactMap { $0.file }.filter { $0.viewOnce != true && $0.localURL != nil }
                if files.isEmpty { Toast.shared.show("No downloaded file to save") } else { savingFiles = files }
                selected = []
            },
            .init(id: "share", label: "Share", icon: "ic_share_circles", rank: 5) {
                shareItems = SelectionExport.shareable(msgs.sorted { $0.ts < $1.ts }.map { ($0.text, $0.file) }); selected = []
            },
            .init(id: "forward", label: "Forward", icon: "ic_forward", rank: 6) {
                forwardTexts = SelectionExport.forwardable(msgs.sorted { $0.ts < $1.ts }.map { ($0.text, $0.file) }); selected = []
            },
            .init(id: "delete", label: "Delete", icon: "ic_delete_trash", rank: 0) { deleting = true },
        ]
        // Administrators only (checked on every phone too): one message, or an album through its first.
        let ordered = msgs.sorted { $0.ts < $1.ts }
        let items = ordered.map { SelectionRules.Item(text: $0.text, file: $0.file, poll: $0.poll, gridId: $0.file?.gridId, gridIndex: $0.file?.gridIndex ?? 0) }
        if let k = SelectionRules.pinTarget(items), let g = groups.group(groupId), g.isAdmin(account.couraId ?? "") {
            let m = ordered[k]
            let isPinned = g.pinnedIds().contains(m.id)
            list.append(.init(id: "pin", label: isPinned ? "Unpin" : "Pin", icon: isPinned ? "coura_pin_filled" : "coura_pin", rank: 3) {
                selected = []
                if isPinned { setPin(m.id, pinned: false, dur: 0) } else { pinAsk = m.id }
            })
        }
        if msgs.count == 1, let m = msgs.first, (m.poll ?? "").isEmpty,
           Reactions.isEditable(ChatStore.Message(id: m.id, text: m.text, ts: m.ts, sent: m.sent, status: m.status)) {
            list.append(.init(id: "edit", label: "Edit", icon: "coura_edit", rank: 4) {
                selected = []; replyTarget = nil; editTarget = m; draft = m.text
            })
        }
        // A poll: take back my vote, or close it (its author).
        if msgs.count == 1, let m = msgs.first, let spec = PollSpec.parse(json: m.poll), let me = account.couraId {
            let open = spec.endTime.map { $0 > Int64(TrustedClock.now) } ?? true
            if open && spec.revote && polls.votes("g:" + groupId, m.id).contains(where: { $0.voter == me && (!$0.choices.isEmpty || $0.other) }) {
                list.append(.init(id: "retract", label: "Take back my vote", icon: "", rank: 8) {
                    selected = []
                    vote(m, choices: [], other: false, otherText: "")
                })
            }
            // Its author edits it as long as nobody voted, within the edit window of any message (Android).
            if open && m.sent && !polls.votes("g:" + groupId, m.id).contains(where: { !$0.choices.isEmpty || $0.other })
                && Int64(TrustedClock.now * 1000) - m.ts < Reactions.editWindowMs
                && ["sent", "delivered", "seen", "read"].contains(m.status) {
                list.append(.init(id: "editPoll", label: "Edit", icon: "coura_edit", rank: 4) {
                    selected = []
                    editingPoll = m
                })
            }
            if open && m.sent {
                list.append(.init(id: "closePoll", label: "Close the poll", icon: "", rank: 8) {
                    selected = []
                    pollCloseAsk = m
                })
            }
        }
        if !SelectionRules.copy(items) { list.removeAll { $0.id == "copy" } }
        if !SelectionRules.save(items) { list.removeAll { $0.id == "save" } }
        if !SelectionRules.forward(items) { list.removeAll { $0.id == "share" || $0.id == "forward" } }
        return list
    }

    // An instruction to every other member, each through their own session (Android).
    private func sendToMembers(_ body: [String: Any], done: @escaping (Bool) -> Void = { _ in }) {
        guard let g = groups.group(groupId), let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        let text = jsonString(body)
        let store = account.store
        let members = g.members.filter { $0 != id }
        Task {
            var any = false
            for member in members {
                if (try? await Messenger.sendText(text, to: member, myId: id, myPubkeyHex: pub, privkey: sk, store: store, relays: RelayPool())) != nil { any = true }
                else if body["type"] as? String != "group_msg_edited" { Outbox.queue(text, to: member) }
            }
            done(any)
        }
    }

    // My vote, to every member; the "Other" text only in the author's (Android sendGroupPollVote).
    private func vote(_ m: GroupStore.Message, choices: [Int], other: Bool, otherText: String) {
        guard let me = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey(),
              let spec = PollSpec.parse(json: m.poll), let g = groups.group(groupId) else { return }
        let at = Int64(TrustedClock.now * 1000)
        guard PollStore.shared.apply("g:" + groupId, msg: m.id, poll: spec, voter: me, choices: choices, other: other, otherText: otherText, at: at) else { return }
        let author = m.sent ? me : m.senderId
        let store = account.store, gid = groupId
        for member in g.members where member != me {
            var body: [String: Any] = ["type": "group_poll_vote", "groupId": gid, "id": m.id, "c": choices, "o": other, "at": at]
            if member == author && other && !otherText.isEmpty { body["x"] = otherText }
            let text = jsonString(body)
            Task { _ = try? await Messenger.sendText(text, to: member, myId: me, myPubkeyHex: pub, privkey: sk, store: store, relays: RelayPool()) }
        }
    }

    private func react(_ mid: String, emoji: String) {
        guard let me = account.couraId else { return }
        let at = Int64(TrustedClock.now * 1000)
        guard groups.applyReaction(mid, group: groupId, reactor: me, emoji: emoji, at: at) else { return }
        sendToMembers(["type": "group_react", "groupId": groupId, "id": mid, "e": emoji, "at": at])
    }

    private func deleteSelected(forEveryone: Bool) {
        let targets = (groups.group(groupId)?.messages ?? []).filter { selected.contains($0.id) }
        groups.deleteMessages(Set(targets.map(\.id)), group: groupId)
        selected = []
        deleting = false
        guard forEveryone else { return }
        for m in targets where m.sent {
            sendToMembers(["type": "group_msg_deleted", "groupId": groupId, "deletedMsgId": m.id, "trace": AccountSpace.current.defaults.bool(forKey: "coura.pref.deleteTrace")])
        }
    }

    // A poll of mine changed before any vote (Android sendGroupMessageEdit with its poll).
    private func submitPollEdit(_ t: GroupStore.Message, _ spec: PollSpec) {
        let at = Int64(TrustedClock.now * 1000)
        let text = spec.fallbackText
        guard groups.applyEdit(t.id, group: groupId, text: text, at: at, poll: spec.json) else {
            Toast.shared.show(String(localized: "Upload failed", bundle: AppLanguage.bundle)); return
        }
        sendToMembers(["type": "group_msg_edited", "groupId": groupId, "id": t.id, "text": text, "at": at, "poll": spec.dict]) { ok in
            if !ok { groups.revertEdit(t, group: groupId); Toast.shared.show(String(localized: "Upload failed", bundle: AppLanguage.bundle)) }
        }
    }

    private func submitEdit() {
        guard let t = editTarget else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        editTarget = nil
        draft = ""
        guard !text.isEmpty, text != t.text else { return }
        let at = Int64(TrustedClock.now * 1000)
        groups.applyEdit(t.id, group: groupId, text: text, at: at)
        sendToMembers(["type": "group_msg_edited", "groupId": groupId, "id": t.id, "text": text, "at": at]) { ok in
            if !ok { groups.revertEdit(t, group: groupId) }
        }
    }

    // One line of the group: a system line (small, centered, no bubble, as Android's group system
    // messages) or a bubble, the member's name and avatar once per run of their messages.
    // A group message as the bubble takes it.
    private func chatMessage(_ m: GroupStore.Message) -> ChatStore.Message {
        var x = ChatStore.Message(id: m.id, text: shownText(m), ts: m.ts, sent: m.sent, status: m.status, editedAt: m.editedAt, file: m.file, poll: m.poll, preview: m.preview)
        x.opened = m.opened; x.longRef = m.longRef
        return x
    }

    // An album (Android media grid): every message of it, in order, or [] when alone.
    private func album(_ m: GroupStore.Message, _ msgs: [GroupStore.Message]) -> [GroupStore.Message] {
        guard let g = m.file?.gridId else { return [] }
        // Same sender only: an album id comes from its sender, who must not slip a file into another's.
        let list = msgs.filter { $0.file?.gridId == g && $0.senderId == m.senderId }.sorted { ($0.file?.gridIndex ?? 0) < ($1.file?.gridIndex ?? 0) }
        return list.count > 1 ? list : []
    }

    @ViewBuilder private func row(_ msgs: [GroupStore.Message], _ i: Int, proxy: ScrollViewProxy) -> some View {
        let m = msgs[i]
        let albumMsgs = album(m, msgs)
        // An album shows once, at its first message.
        if !albumMsgs.isEmpty && albumMsgs.first?.id != m.id {
            EmptyView()
        } else if m.trace == true {
            DeletedTraceBubble(ts: m.ts, selected: selected.contains(m.id), selecting: !selected.isEmpty) {
                if selected.contains(m.id) { selected.remove(m.id) } else { selected.insert(m.id) }
            }
        } else if m.senderId.isEmpty {
            ChatNotice(text: m.text, wallpaper: ChatLooks.wallpaper(for: groupId))
        } else {
            let first: Bool = i == 0 || msgs[i - 1].senderId != m.senderId || msgs[i - 1].sent
            let isSelected = selected.contains(m.id)
            let ids = albumMsgs.isEmpty ? [m.id] : albumMsgs.map(\.id)
            let target = m.replyTo.flatMap { rid in msgs.first { $0.id == rid } }
            VStack(spacing: 0) {
                // Only those who may write here can reply (Android: !onlyAdminCanSend || amIAdmin).
                SwipeToReply(enabled: selected.isEmpty && !(groups.group(groupId)?.onlyAdmins == true && !(groups.group(groupId)?.isAdmin(account.couraId ?? "") ?? false)),
                             onReply: { editTarget = nil; replyTarget = m }) {
                    MessageBubble(message: chatMessage(m), lineFactor: 1.375,
                                  senderName: displayName(m.senderId), senderColor: AvatarColors.brightColor(m.senderId),
                                  avatarId: m.senderId, showSender: first,
                                  quote: m.replyTo == nil ? nil : (target.map(author), target?.text ?? String(localized: "Message unavailable", bundle: AppLanguage.bundle)),
                                  onQuoteTap: target == nil || !selected.isEmpty ? nil : {
                                      withAnimation { proxy.scrollTo(target!.id, anchor: .center) }
                                      highlight = target!.id
                                      DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { if highlight == target!.id { highlight = nil } }
                                  },
                                  quoteAccent: target.map { $0.sent ? Palette.accentBlue : AvatarColors.brightColor($0.senderId) } ?? Palette.accentBlue,
                                  pinnedMark: groups.group(groupId)?.pinnedIds().contains(m.id) == true,
                                  onFile: selected.isEmpty ? { openFile(m) } : nil,
                                  myId: account.couraId,
                                  pollVotes: m.poll == nil ? [] : PollStore.shared.votes("g:" + groupId, m.id),
                                  onPollVote: { c, o, t in vote(m, choices: c, other: o, otherText: t) },
                                  album: albumMsgs.map(chatMessage),
                                  onAlbumOpen: selected.isEmpty ? { cm in if let gm = albumMsgs.first(where: { $0.id == cm.id }) { openFile(gm) } } : nil,
                                  selected: isSelected)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier(m.sent ? "groupBubbleSent" : "groupBubbleReceived")
                }
                if let r = m.reactions, let me = account.couraId {
                    ReactionChips(reactions: r, myId: me, sent: m.sent, showCounts: true, nameOf: displayName,
                                  onRemoveMine: { react(m.id, emoji: "") })
                        .padding(.leading, m.sent ? 0 : 40)
                }
            }
            .padding(.vertical, 2)
            .background(isSelected ? Palette.accentBlue.opacity(0.2) : highlight == m.id ? Palette.accentBlue.opacity(0.16) : .clear)
            .contentShape(Rectangle())
            .onTapGesture {
                guard !selected.isEmpty else { return }
                if isSelected { selected.subtract(ids) } else { selected.formUnion(ids) }
            }
            .onLongPressGesture(minimumDuration: 0.4) {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                if selected.isEmpty { selected.formUnion(ids) }
            }
        }
    }

    // A file: fetched first; then shown here, inside COURA, whatever its type (FileViewer).
    private func openFile(_ m: GroupStore.Message) {
        guard let f = m.file else { return }
        // My file that could not go out: a tap sends it again.
        if m.sent && m.status == "error" { Outbox.retryFile(m, group: groupId, account: account, groups: groups); return }
        // View-once: never again for its sender; once for each member, then gone.
        if f.viewOnce == true {
            if m.sent { Toast.shared.show("You can't view this sent message again"); return }
            if m.opened == true { return }
            if let url = f.localURL, FileManager.default.fileExists(atPath: url.path) {
                groups.setOpened(m.id, group: groupId)
                if AccountSpace.current.defaults.bool(forKey: "coura.pref.readReceipts"), let g = groups.group(groupId), let id = account.couraId,
                   let pub = account.pubkeyHex, let sk = account.privateKey() {
                    let me = GroupMessenger.Identity(id: id, pubkeyHex: pub, privkey: sk, store: account.store)
                    let members = g.members, gid = groupId, mid = m.id
                    Task { _ = await GroupMessenger.sendViewOnceOpened(mid, groupId: gid, members: members, me: me) }
                }
                viewOnceOpen = (m, url)
            } else {
                let mid = m.id, gid = groupId
                MediaDownloads.shared.fetch(f, message: mid) { done in groups.setFile(done, message: mid, group: gid) }
            }
            return
        }
        guard let url = f.localURL, FileManager.default.fileExists(atPath: url.path) else {
            let mid = m.id, gid = groupId
            MediaDownloads.shared.fetch(f, message: mid) { done in groups.setFile(done, message: mid, group: gid) }
            return
        }
        if f.name.lowercased().hasSuffix(".coura") { decrypting = url; return }
        if f.kind == "audio" { return }
        // Photos and videos of an album are swiped through; anything else shows alone, inside COURA.
        let msgs = groups.group(groupId)?.messages ?? []
        let albumMsgs = f.kind == "image" || f.kind == "video" ? album(m, msgs).filter { $0.file?.viewOnce != true } : []
        if f.kind == "video" || albumMsgs.isEmpty { viewer = ViewerState(items: [chatMessage(m)], index: 0, title: author(m)); return }
        let list = albumMsgs.map(chatMessage)
        viewer = ViewerState(items: list, index: list.firstIndex { $0.id == m.id } ?? 0, feed: f.kind == "image", title: author(m))
    }

    private func discardViewOnce() {
        guard let o = viewOnceOpen, var f = o.0.file else { viewOnceOpen = nil; return }
        if let n = f.local { FileTransfer.remove(n) }
        f.local = nil; f.url = nil; f.key = nil; f.inline = nil
        groups.setFile(f, message: o.0.id, group: groupId)
        viewOnceOpen = nil
    }

    // A file or a voice message to the group: shown at once, then encrypted, uploaded and sent.
    private func sendFile(_ data: Data, name: String, mime: String, voiceSeconds: Int? = nil, grid: (String, Int, Int)? = nil, original: Bool = false,
                          caption: String = "") {
        guard let group = groups.group(groupId), let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        if let secs = voiceSeconds, !name.hasPrefix("disguised_"), case let mode = VoiceDisguise.sendMode(groupId), mode != VoiceDisguise.off {
            Task.detached {
                let out = VoiceDisguise.apply(data, mode: mode)
                await MainActor.run {
                    guard let out else { Toast.shared.show(String(localized: "Couldn't disguise the voice: the message was not sent.", bundle: AppLanguage.bundle)); return }
                    sendFile(out, name: "disguised_voice.aac", mime: mime, voiceSeconds: secs)
                }
            }
            return
        }
        let name = name.hasPrefix("disguised_") ? "voice.aac" : name
        let msgId = UUID().uuidString.lowercased()
        let ts = Int64(TrustedClock.now * 1000)
        let me = GroupMessenger.Identity(id: id, pubkeyHex: pub, privkey: sk, store: account.store)
        let members = group.members, gid = groupId
        let ttl = group.ttl
        let once = viewOnceMode
        viewOnceMode = false
        Task {
            guard var local = await FileSender.prepare(data, name: name, mime: mime, id: msgId, voiceSeconds: voiceSeconds, original: original) else { return }
            if let grid, local.kind == "image" || local.kind == "video" { local.gridId = grid.0; local.gridIndex = grid.1; local.gridTotal = grid.2 }
            if once && ViewOnce.kinds.contains(local.kind) { local.viewOnce = true }
            groups.add(.init(id: msgId, senderId: id, text: caption, ts: ts, sent: true, status: "sending", file: local,
                             expiresAt: ttl.map { ts + $0 * 1000 }), group: gid)
            guard let up = await FileSender.upload(local, accountSk: sk, progressId: msgId) else { groups.setStatus("error", message: msgId, group: gid); return }
            let ok = await GroupMessenger.sendFile(up, caption: caption, groupId: gid, members: members, messageId: msgId, ts: ts, me: me, relays: RelayPool(), ttl: ttl)
            groups.setFile(up, message: msgId, group: gid)
            groups.setStatus(ok ? "sent" : "error", message: msgId, group: gid)
        }
    }

    // A poll to the group (Android sendGroupPoll).
    private func sendPoll(_ spec: PollSpec) {
        guard let group = groups.group(groupId), let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        let msgId = UUID().uuidString.lowercased()
        let ts = Int64(TrustedClock.now * 1000)
        let text = spec.fallbackText
        let ttl = group.ttl
        groups.add(.init(id: msgId, senderId: id, text: text, ts: ts, sent: true, status: "sending", poll: spec.json,
                         expiresAt: ttl.map { ts + $0 * 1000 }), group: groupId)
        let me = GroupMessenger.Identity(id: id, pubkeyHex: pub, privkey: sk, store: account.store)
        let members = group.members, gid = groupId
        Task {
            let ok = await GroupMessenger.sendText(text, groupId: gid, members: members, messageId: msgId, ts: ts, me: me, relays: RelayPool(), poll: spec.dict, ttl: ttl)
            groups.setStatus(ok ? "sent" : "error", message: msgId, group: gid)
        }
    }

    private func send() {
        if !pending.isEmpty {
            let files = pending
            pending = []
            // The text typed: the caption of the last file sent, photos and videos first (Android).
            let caption = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            draft = ""
            replyTarget = nil
            // View-once for each of them when the switch is on (sendFile turns it off after one).
            let once = viewOnceMode
            var left = files.count
            AttachmentTray.dispatch(files) { f, grid in
                left -= 1
                viewOnceMode = once
                sendFile(f.data, name: f.name, mime: f.mime, grid: grid, original: f.original, caption: left == 0 ? caption : "")
            }
            return
        }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let group = groups.group(groupId), let id = account.couraId, let pub = account.pubkeyHex,
              let sk = account.privateKey() else { return }
        draft = ""
        let replyTo = replyTarget?.id
        replyTarget = nil
        let preview = pendingPreview.flatMap { text.contains($0.url) ? $0 : nil }
        pendingPreview = nil; pendingImage = nil; dismissedPreviewUrl = nil
        let msgId = UUID().uuidString.lowercased()
        let ts = Int64(TrustedClock.now * 1000)
        let ttl = group.ttl
        groups.add(.init(id: msgId, senderId: id, text: text, ts: ts, sent: true, status: "sending", replyTo: replyTo, preview: preview,
                         expiresAt: ttl.map { ts + $0 * 1000 }), group: groupId)
        let me = GroupMessenger.Identity(id: id, pubkeyHex: pub, privkey: sk, store: account.store)
        let members = group.members
        // Who the text mentions: "@" and the name this phone gives them; "@everyone" for all.
        let everyone = String(localized: "everyone", bundle: AppLanguage.bundle)
        let mentions: [(id: String, name: String)] = text.contains("@")
            ? (containsMention(text, everyone) ? [(mentionEveryoneId, everyone)] : []) + mentionMembers.filter { containsMention(text, $0.name) }
            : []
        Task {
            let ok = await GroupMessenger.sendText(text, groupId: groupId, members: members, messageId: msgId, ts: ts,
                                                   me: me, relays: RelayPool(), replyTo: replyTo, preview: preview, ttl: ttl, mentions: mentions)
            groups.setStatus(ok ? "sent" : "error", message: msgId, group: groupId)
            // Sent before its link's preview was ready: fetched now, then sent to each member on its
            // own (Android group_link_preview_update).
            if ok, preview == nil, LinkPreview.enabled, let url = LinkPreview.firstUrl(text),
               let p = await LinkPreview.fetch(url, accountSk: sk)?.0 {
                groups.setPreview(p, message: msgId, group: groupId)
                var body: [String: Any] = ["type": "group_link_preview_update", "targetMsgId": msgId]
                for (k, v) in p.fields { body[k] = v }
                for m in members where m != id {
                    _ = try? await Messenger.sendPayload(body, to: m, myPubkeyHex: pub, privkey: sk, relays: RelayPool())
                }
            }
        }
    }
}

// "New group", as Android's NewGroupScreen: close, title and Create; the group avatar and name
// (30 characters), the description, then the contacts to pick.
struct NewGroupView: View {
    let onCreated: (String) -> Void
    @EnvironmentObject var account: Account
    @EnvironmentObject var chats: ChatStore
    @EnvironmentObject var groups: GroupStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var name = ""
    @State private var description = ""
    @State private var search = ""
    @State private var selected: [String] = []
    @State private var creating = false
    @State private var creationError = false
    // The name field takes the focus as the screen opens (Android).
    @FocusState private var nameFocused: Bool

    private var canCreate: Bool { !name.trimmingCharacters(in: .whitespaces).isEmpty && !selected.isEmpty && !creating }

    var body: some View {
        VStack(spacing: 0) {
            Capsule().fill(Palette.border).frame(width: 36, height: 4).padding(.top, 10)
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 18, weight: .medium)).foregroundStyle(Palette.textWhite)
                        .frame(width: 32, height: 32)
                }
                Text("New group").font(roboto(17, .bold)).foregroundStyle(Palette.textWhite).padding(.leading, 4)
                Spacer()
                Button(action: create) {
                    (creating ? Text("...") : Text("Create →")).font(roboto(14, .semibold))
                        .foregroundStyle(canCreate ? .white : Palette.textMuted)
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 20).fill(canCreate ? Palette.appAccent : Palette.border))
                }
                .disabled(!canCreate)
                .accessibilityIdentifier("createGroup")
            }
            .padding(.horizontal, 20).padding(.vertical, 16)

            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(Palette.border)
                    Image("mo_group").renderingMode(.template).resizable().frame(width: 22, height: 22).foregroundStyle(Color.white.opacity(0.8))
                }
                .frame(width: 44, height: 44)
                TextField("", text: $name, prompt: Text("Group name").foregroundColor(Palette.textMuted))
                    .font(roboto(16)).foregroundStyle(Palette.textWhite).focused($nameFocused)
                    .onChange(of: name) { _, v in if v.count > 30 { name = String(v.prefix(30)) } }
                    .accessibilityIdentifier("groupName")
                Text("\(30 - name.count)").font(roboto(12)).foregroundStyle(Palette.textMuted)
            }
            .padding(.horizontal, 20).padding(.vertical, 8)

            VStack(alignment: .trailing, spacing: 4) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "text.alignleft").font(.system(size: 16)).foregroundStyle(Palette.textMuted).padding(.top, 2)
                    TextField("", text: $description, prompt: Text("Description (optional)").foregroundColor(Palette.textMuted), axis: .vertical)
                        .font(roboto(15)).foregroundStyle(Palette.textWhite).lineLimit(1...6).lineSpacing(3)
                        // 200 at most, as Group info edits it later (Android).
                        .onChange(of: description) { _, v in if v.count > 200 { description = String(v.prefix(200)) } }
                }
                .padding(.horizontal, 14).padding(.vertical, 12)
                .background(RoundedRectangle(cornerRadius: 12).fill(Palette.surfaceBg))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Palette.border, lineWidth: 1))
                // Only once something is written, as the name's own count.
                if !description.isEmpty {
                    Text(String(localized: "\(200 - description.count) left", bundle: AppLanguage.bundle)).font(roboto(11)).foregroundStyle(Palette.textMuted)
                }
            }
            .padding(.horizontal, 20).padding(.top, 4).padding(.bottom, 12)

            Rectangle().fill(Palette.border).frame(height: 1)
            if selected.isEmpty {
                Text("Add members…").font(roboto(13)).foregroundStyle(Palette.textMuted)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.vertical, 14)
            } else {
                // The chosen ones, each with ✕ to take it out again.
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(selected, id: \.self) { id in
                            let name = chats.conversation(id).map { $0.name } ?? id
                            HStack(spacing: 6) {
                                ProfileAvatar(id: id, name: name, size: 24, fontSize: 11)
                                Text(name).font(roboto(13)).foregroundStyle(Palette.textWhite).lineLimit(1)
                                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(Palette.textMuted)
                                    .frame(width: 16, height: 16).contentShape(Rectangle())
                                    .onTapGesture { selected.removeAll { $0 == id } }
                            }
                            .padding(.leading, 6).padding(.trailing, 10).padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 20).fill(Palette.surfaceBg2))
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                }
            }
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.system(size: 15)).foregroundStyle(Palette.textMuted)
                TextField("", text: $search, prompt: Text("Search contacts").foregroundColor(Palette.textMuted))
                    .font(roboto(14)).foregroundStyle(Palette.textWhite)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Palette.border, lineWidth: 1))
            .padding(.horizontal, 16).padding(.vertical, 4)

            ScrollView {
                LazyVStack(spacing: 0) {
                    let contacts = chats.conversations.filter { $0.name != $0.id && !LinkEngine.isLink($0.id) && !ChatLock.shared.isLocked($0.id) }
                        .filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.id.contains(search.uppercased()) }
                        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                    ForEach(contacts) { c in
                        let isOn = selected.contains(c.id)
                        Button {
                            if isOn { selected.removeAll { $0 == c.id } }
                            else if selected.count < 1000 { selected.append(c.id) }
                            else { Toast.shared.show("⚠ A COURA group can have at most 1,000 members") }
                        } label: {
                            HStack(spacing: 12) {
                                ProfileAvatar(id: c.id, name: c.name, size: 44, fontSize: 15)
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(c.name).font(roboto(15, .medium)).foregroundStyle(Palette.textWhite).lineLimit(1)
                                    Text(c.id).font(mono(12)).foregroundStyle(Palette.textMuted)
                                }
                                Spacer()
                                ZStack {
                                    Circle().fill(isOn ? Palette.appAccent : Palette.border)
                                    if isOn { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.white) }
                                }
                                .frame(width: 22, height: 22)
                            }
                            .padding(.horizontal, 20).padding(.vertical, 12).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("member-" + c.id)
                    }
                }
                .padding(.top, 4)
            }
        }
        .background(Palette.bgDark2.ignoresSafeArea())
        .onAppear { nameFocused = true }
        .overlay { if creationError { creationErrorDialog } }
        .toolbar(.hidden, for: .navigationBar)
    }

    // No connection: nothing is created, the choice to try again (Android NewGroupScreen).
    private var creationErrorDialog: some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea().onTapGesture { creationError = false }
            VStack(spacing: 0) {
                Text("Couldn't create the group").font(roboto(16, .semibold)).foregroundStyle(Palette.textWhite).padding(.bottom, 8)
                Text("Check your internet connection").font(roboto(14)).foregroundStyle(Palette.textWhite.opacity(0.7))
                    .multilineTextAlignment(.center).padding(.bottom, 20)
                HStack(spacing: 10) {
                    Button { creationError = false } label: {
                        Text("Cancel").font(roboto(14)).foregroundStyle(Palette.textMuted).frame(maxWidth: .infinity).frame(height: 44)
                            .background(RoundedRectangle(cornerRadius: 12).fill(scheme == .dark ? Color.white.opacity(0.08) : Color(hex: 0xF1F3F6)))
                    }
                    Button { creationError = false; create() } label: {
                        Text("Retry").font(roboto(14, .semibold)).foregroundStyle(.white).frame(maxWidth: .infinity).frame(height: 44)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Palette.appAccent))
                    }
                    .accessibilityIdentifier("groupCreateRetry")
                }
            }
            .padding(24)
            .background(RoundedRectangle(cornerRadius: 18).fill(Palette.bgDark2))
            .padding(.horizontal, 32)
        }
    }

    private func create() {
        guard canCreate, let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        creating = true
        Task {
            // A short wait for the network, as Android (3 tries, 700 ms apart).
            var online = NetworkStatus.shared.online
            for _ in 0..<2 where !online { try? await Task.sleep(nanoseconds: 700_000_000); online = NetworkStatus.shared.online }
            guard online else { creating = false; creationError = true; return }
            createNow(id: id, pub: pub, sk: sk)
        }
    }

    private func createNow(id: String, pub: String, sk: Data) {
        let gid = GroupMessenger.newGroupId()
        let groupName = name.trimmingCharacters(in: .whitespaces)
        let members = [id] + selected
        groups.upsert(id: gid, name: groupName, adminId: id, members: members, description: description)
        groups.setPending(selected, true, group: gid)
        // Its traffic on my relays (GROUPS.md §5): the COURA ones unless I turned them off.
        groups.setRelays(GroupStore.ownRelays, group: gid)
        let me = GroupMessenger.Identity(id: id, pubkeyHex: pub, privkey: sk, store: account.store)
        let desc = description
        Task {
            _ = await GroupMessenger.announce(groupId: gid, name: groupName, adminId: id, members: members,
                                              description: desc, me: me, relays: RelayPool())
            creating = false
            onCreated(gid)
        }
    }
}
