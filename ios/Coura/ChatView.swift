import SwiftUI
import PhotosUI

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
    @State private var forwardTexts: [ForwardItem]?
    @State private var savingFiles: [Attachment]?
    @State private var shareText: String?
    @State private var shareItems: [Any]?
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
    @State private var viewer: ViewerState?
    @State private var viewOnceMode = false
    @State private var viewOnceOpen: (ChatStore.Message, URL)?
    @State private var showCallMenu = false
    @State private var atBottom = true
    @State private var sharingFile: URL?
    @State private var decrypting: URL?
    // The "+" sheet and what it opens (Android attach sheet).
    @State private var showAttach = false
    @State private var showGallery = false
    @State private var showFiles = false
    @State private var showCamera = false
    // Picked files waiting above the writing field (Android attachedUris).
    @State private var pending: [PendingFile] = []
    @State private var galleryItems: [PhotosPickerItem] = []
    @State private var newPoll = false
    @State private var editingPoll: ChatStore.Message?
    @State private var pollCloseAsk: ChatStore.Message?
    // The link preview made while typing (Android pendingLinkPreview).
    @State private var pendingPreview: LinkPreview?
    @State private var pendingImage: Data?
    @State private var previewLoading = false
    @State private var dismissedPreviewUrl: String?
    @ObservedObject private var keyMode = KeyMode.shared
    @ObservedObject private var polls = PollStore.shared
    @ObservedObject private var keyedPre = KeyedPredownload.shared
    @ObservedObject private var downloads = MediaDownloads.shared

    var body: some View {
        let conv = chats.conversation(peerId)
        // A file received in key mode shows once downloaded (Android KeyedFilePreDownloadCache).
        let messages = (conv?.messages ?? []).filter { m in
            // A voice or view-once message shows once its file is here (a failure shows it, to retry).
            if !m.sent, downloads.hidesWhileArriving(m.id) { return false }
            guard !m.sent, let u = m.keyedFileUrl, !u.isEmpty, m.keyed != nil else { return true }
            if keyedPre.isReady(m.id) { return true }
            keyedPre.ensure(m.id, url: u)
            return false
        }
        let selectedMsgs = messages.filter { selected.contains($0.id) }
        VStack(spacing: 0) {
            if searching && selected.isEmpty {
                ChatSearchBar(query: $query, count: matches.count, pos: searchPos,
                              onOlder: { if searchPos < matches.count - 1 { searchPos += 1 } }, onNewer: { if searchPos > 0 { searchPos -= 1 } }, onPickDate: { pickDate = true },
                              onClose: { searching = false; query = ""; highlight = nil })
            } else if selected.isEmpty {
                ChatHeader(peerId: peerId, name: conv?.shownName ?? peerId, onBack: { dismiss() },
                           onContactInfo: onContactInfo, onMenu: { showMenu = true }, onCall: {
                    if TorService.enabled { Toast.shared.show("🧅 Calls unavailable with Tor, to keep your IP hidden") } else { showCallMenu = true }
                })
            } else {
                MessageSelectionBar(count: selected.count, actions: barActions(selectedMsgs), onClose: { selected = [] })
            }
            // A thin line under the header, whichever it is (Android HorizontalDivider).
            Divider().overlay(Palette.border)
            // Pinned messages (Android PinnedBanner): the current one, a mark per pinned message;
            // a tap goes to it and moves on to the next.
            let pinned = conv?.pinnedIds() ?? []
            if !pinned.isEmpty {
                PinnedBanner(items: pinned.compactMap { id in messages.first { $0.id == id }.map { PinnedEntry(id: id, text: $0.text, file: $0.file) } }) { id in
                    jumpTo = id
                }
            }
            // The writing bar floats on the chat background, as on Android.
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            // An account whose name imitates COURA: the team only writes from the
                            // official channel (Imitation.swift).
                            if imitatesCoura(chats.conversation(peerId)?.name ?? "") {
                                UnofficialNotice(text: "This account is not the COURA team. The team only contacts you through the official channel.")
                                    .padding(.horizontal, 16).padding(.vertical, 8)
                            }
                            EncryptionBanner(wallpaper: ChatLooks.wallpaper(for: peerId))
                            ForEach(Array(groupedByDay(messages).enumerated()), id: \.offset) { _, day in
                                DayLabel(text: day.label, wallpaper: ChatLooks.wallpaper(for: peerId))
                                ForEach(day.messages) { m in
                                    bubble(m, all: messages, proxy: proxy).id(m.id)
                                }
                            }
                            // Whether the end of the conversation is in view.
                            Color.clear.frame(height: 1)
                                .onAppear { atBottom = true }
                                .onDisappear { atBottom = false }
                        }
                        .padding(.bottom, 8)
                    }
                    .onAppear { if let last = conv?.messages.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                    // A new message is followed when the end was in view (or it is mine); someone
                    // reading further up is left there (Android firstVisibleItemIndex <= 1).
                    .onChange(of: conv?.messages.count ?? 0) { _ in
                        if let last = chats.conversation(peerId)?.messages.last, atBottom || last.sent, selected.isEmpty {
                            withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                    // The keyboard coming up keeps the last message above the writing bar (Android imeVisible).
                    .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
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
                if editTarget == nil && (previewLoading || pendingPreview != nil) {
                    PendingPreviewRow(loading: previewLoading, preview: pendingPreview, image: pendingImage) {
                        dismissedPreviewUrl = pendingPreview?.url; pendingPreview = nil; pendingImage = nil
                    }
                }
                if keyMode.enabled { KeyFieldRow() }
                if !pending.isEmpty { AttachmentTray(files: $pending, viewOnce: keyMode.enabled ? nil : $viewOnceMode) }
                InputBar(text: $draft, onSend: { editTarget != nil ? submitEdit() : send() },
                         onAttach: { showAttach = true }, onCamera: { showCamera = true },
                         onVoice: { data, secs in sendFile(data, name: "voice.aac", mime: "audio/aac", voiceSeconds: secs) }, disguiseConv: peerId, hasAttachments: !pending.isEmpty,
                         viewOnce: keyMode.enabled ? nil : $viewOnceMode,
                         voiceBlocked: {
                             guard keyMode.enabled && keyMode.key.isEmpty else { return false }
                             Toast.shared.show(String(localized: "Enter a key, or turn key mode off.", bundle: AppLanguage.bundle))
                             return true
                         })
            }
        }
        // The wallpaper under the whole screen, from its very top, as Android paints it; the header stays solid.
        .background(ChatWallpaper(id: ChatLooks.wallpaper(for: peerId)).ignoresSafeArea())
        .environment(\.chatBubbleColor, ChatLooks.color(ChatLooks.bubble(for: peerId)))
        // Read receipts while the conversation is on screen (Android ChatScreen unreadIds).
        .modifier(SeenAndReceipts(conv: peerId, count: chats.conversation(peerId)?.messages.count ?? 0, send: sendReadReceipts))
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { VoicePlayer.shared.sequence = { [chats, peerId] in chats.conversation(peerId)?.messages ?? [] }; chats.markRead(peerId); Notifier.shared.openConversation = peerId; Notifier.shared.clear(peerId); if draft.isEmpty { draft = Drafts.shared.text(peerId) } }
        // Keyed texts are read again only with the key, once the conversation is left.
        .onDisappear { ExpandedTexts.shared.forget(); if editTarget == nil { Drafts.shared.set(draft, for: peerId) }; keyMode.forgetDecrypted(); if Notifier.shared.openConversation == peerId { Notifier.shared.openConversation = nil } }
        // A link typed or pasted: its preview, once the text rests a moment.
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
        .overlay {
            if showMenu {
                ChatMenu(known: (conv?.name ?? peerId) != peerId, link: LinkEngine.isLink(peerId), muted: conv?.isMuted ?? false, keyMode: keyMode.enabled,
                         onClose: { showMenu = false }) { id in
                    showMenu = false
                    switch id {
                    case "contact":
                        if (conv?.name ?? peerId) != peerId || LinkEngine.isLink(peerId) { onContactInfo() } else { showAddContact = true }
                    case "clear": showClear = true
                    case "search": searching = true
                    case "verify": showFingerprint = true
                    case "mute": chats.setMuted(!(conv?.isMuted ?? false), peer: peerId)
                    case "keymode": keyMode.enabled.toggle()
                    default: break
                    }
                }
            }
            if let m = pollCloseAsk {
                DeleteConfirmDialog(title: "Close the poll?", message: "Nobody will be able to vote any more. The results stay visible.",
                                    confirmLabel: "Close the poll", onCancel: { pollCloseAsk = nil }) {
                    pollCloseAsk = nil
                    closePoll(m)
                }
            }
            if showCallMenu {
                CallTypeMenu(onClose: { showCallMenu = false }) { type in
                    showCallMenu = false
                    CallSession.shared.start(peer: peerId, type: type)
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
            if let files = savingFiles { SaveFilesSheet(files: files) { savingFiles = nil } }
            if let id = pinAsk {
                PinDurationDialog(onDismiss: { pinAsk = nil }) { dur in
                    pinAsk = nil
                    setPin(id, pinned: true, dur: dur)
                }
            }
        }
        .fullScreenCover(isPresented: Binding(get: { forwardTexts != nil }, set: { if !$0 { forwardTexts = nil } })) {
            ForwardView(items: forwardTexts ?? [], onDismiss: { forwardTexts = nil })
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
        // A .coura received here: its key asked in a dialog (Android FileViewer decrypt dialog).
        .overlay { if let u = decrypting { CouraKeyDialog(url: u) { decrypting = nil } } }
        .fullScreenCover(isPresented: $newPoll) {
            NewPollView(showHideNames: false, onDismiss: { newPoll = false }) { spec in newPoll = false; sendPoll(spec) }
        }
        .fullScreenCover(item: $editingPoll) { m in
            NewPollView(showHideNames: false, initial: PollSpec.parse(json: m.poll), onDismiss: { editingPoll = nil }) { spec in
                editingPoll = nil
                submitPollEdit(m, spec)
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker(onDone: { d, n, m in showCamera = false; pending.append(PendingFile(data: d, name: n, mime: m)) }, onCancel: { showCamera = false })
                .ignoresSafeArea()
        }
        .fullScreenCover(isPresented: $showFingerprint) { FingerprintView(peerId: peerId, onDismiss: { showFingerprint = false }) }
        .sheet(isPresented: Binding(get: { shareText != nil }, set: { if !$0 { shareText = nil } })) {
            ActivityView(items: [shareText ?? ""]).presentationDetents([.medium, .large])
        }
        .sheet(isPresented: Binding(get: { shareItems != nil }, set: { if !$0 { shareItems = nil } })) {
            if let shareItems { ActivityView(items: shareItems).presentationDetents([.medium, .large]) }
        }
        .sheet(isPresented: Binding(get: { sharingFile != nil }, set: { if !$0 { sharingFile = nil } })) {
            if let sharingFile { ActivityView(items: [sharingFile]).presentationDetents([.medium, .large]) }
        }
        .fullScreenCover(isPresented: Binding(get: { viewOnceOpen != nil }, set: { if !$0, let o = viewOnceOpen { ViewOnce.discard(o.0, peer: peerId, chats: chats); viewOnceOpen = nil } })) {
            if let o = viewOnceOpen {
                ViewOnceView(url: o.1, kind: o.0.file?.kind ?? "image", name: o.0.file?.name, senderId: peerId, senderName: chats.conversation(peerId)?.name ?? "") {
                    ViewOnce.discard(o.0, peer: peerId, chats: chats)
                    viewOnceOpen = nil
                }
            }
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
    }

    // One message: selectable, swipe right to reply, its quote, its reactions under it.
    @ViewBuilder
    private func bubble(_ m: ChatStore.Message, all: [ChatStore.Message], proxy: ScrollViewProxy) -> some View {
        if m.isSystem == true {
            // A neutral line: small, centered, no bubble (Android system messages).
            ChatNotice(text: m.text, wallpaper: ChatLooks.wallpaper(for: peerId))
        } else if m.trace == true {
            DeletedTraceBubble(ts: m.ts, selected: selected.contains(m.id), selecting: !selected.isEmpty) {
                if selected.contains(m.id) { selected.remove(m.id) } else { selected.insert(m.id) }
            }
        } else {
            messageRow(m, all: all, proxy: proxy)
        }
    }

    @ViewBuilder
    private func messageRow(_ m: ChatStore.Message, all: [ChatStore.Message], proxy: ScrollViewProxy) -> some View {
        let album = albumOf(m, in: all)
        if album.isEmpty || album.first?.id == m.id { messageRowShown(m, all: all, album: album, proxy: proxy) }
    }

    @ViewBuilder
    private func messageRowShown(_ m: ChatStore.Message, all: [ChatStore.Message], album: [ChatStore.Message], proxy: ScrollViewProxy) -> some View {
        let ids = album.isEmpty ? [m.id] : album.map(\.id)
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
                              myId: account.couraId, peerFallback: peerId,
                              pollVotes: m.poll == nil ? [] : polls.votes("c:" + peerId, m.id),
                              onPollVote: { c, o, t in vote(m, choices: c, other: o, otherText: t) },
                              album: album, onAlbumOpen: selected.isEmpty ? { openFile($0) } : nil, selected: isSelected)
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
            if isSelected { selected.subtract(ids) } else { selected.formUnion(ids) }
        }
        .onLongPressGesture(minimumDuration: 0.4) {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            if selected.isEmpty { selected.formUnion(ids) }
        }
    }

    // Both ways (Android): only when I allow read receipts, and only for messages whose sender
    // allows them; each message is acknowledged once ("read" here).
    private func sendReadReceipts() {
        guard AccountSpace.current.defaults.bool(forKey: "coura.pref.readReceipts"), UIApplication.shared.applicationState == .active,
              let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        let ids = (chats.conversation(peerId)?.messages ?? [])
            .filter { !$0.sent && $0.status == "delivered" && $0.allowReceipts == true && $0.isSystem != true && $0.trace != true }.map(\.id)
        guard !ids.isEmpty else { return }
        for mid in ids { chats.setStatus("read", message: mid, peer: peerId) }
        let receipt = jsonString(["isReadReceipt": true, "messageIds": ids])
        let store = account.store, peer = peerId
        // Offline: kept and sent at the next pass (Android queued receipts).
        Task {
            await ReceiptGate.shared.enter()
            let ok = (try? await Messenger.sendText(receipt, to: peer, myId: id, myPubkeyHex: pub, privkey: sk, store: store, relays: RelayPool())) != nil
            await ReceiptGate.shared.leave()
            if !ok { Outbox.queue(receipt, to: peer) }
        }
    }

    // A file: fetched first; then shown here, inside COURA, whatever its type (FileViewer).
    private func openFile(_ m: ChatStore.Message) {
        guard let f = m.file else { return }
        // My file that could not go out: a tap sends it again.
        if m.sent && m.status == "error" { Outbox.retryFile(m, peer: peerId, account: account, chats: chats); return }
        // View-once: the sender never opens it again; the recipient once, then it is gone.
        if f.viewOnce == true {
            if m.sent { Toast.shared.show("You can't view this sent message again"); return }
            if m.opened == true { return }
            if let url = f.localURL, FileManager.default.fileExists(atPath: url.path) {
                ViewOnce.markOpened(m, peer: peerId, chats: chats, account: account)
                viewOnceOpen = (m, url)
            } else {
                MediaDownloads.shared.fetch(f, message: m.id, peer: peerId, chats: chats)
            }
            return
        }
        guard let url = f.localURL, FileManager.default.fileExists(atPath: url.path) else {
            MediaDownloads.shared.fetch(f, message: m.id, peer: peerId, chats: chats); return
        }
        // A .coura: straight to its key, then shown here (Android).
        if f.name.lowercased().hasSuffix(".coura") { decrypting = url; return }
        if f.kind == "audio" { return }
        // Photos and videos of an album are swiped through; anything else shows alone, inside COURA.
        let album = f.kind == "image" || f.kind == "video" ? albumOf(m, in: chats.conversation(peerId)?.messages ?? []).filter { $0.file?.viewOnce != true } : []
        if f.kind == "video" || album.isEmpty { viewer = ViewerState(items: [m], index: 0, title: replyAuthor(m)); return }
        viewer = ViewerState(items: album, index: album.firstIndex { $0.id == m.id } ?? 0, feed: f.kind == "image", title: replyAuthor(m))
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
            // Save (downloaded files only): a plain copy or an encrypted .coura (Android SaveFileModal).
            .init(id: "save", label: "Save", icon: "coura_save", rank: 2) {
                let files = msgs.compactMap { $0.file }.filter { $0.viewOnce != true && $0.localURL != nil }
                if files.isEmpty { Toast.shared.show("No downloaded file to save") } else { savingFiles = files }
                selected = []
            },
            .init(id: "share", label: "Share", icon: "ic_share_circles", rank: 5) {
                shareItems = SelectionExport.shareable(sorted.map { ($0.text, $0.file) })
                selected = []
            },
            .init(id: "forward", label: "Forward", icon: "ic_forward", rank: 6) {
                forwardTexts = SelectionExport.forwardable(sorted.map { ($0.text, $0.file) })
                selected = []
            },
            .init(id: "delete", label: "Delete", icon: "ic_delete_trash", rank: 0) { deleting = true },
        ]
        // Pin / unpin for both sides (the banner at the top): one message, or an album through its first.
        let items = sorted.map { SelectionRules.Item(text: $0.text, file: $0.file, poll: $0.poll, gridId: $0.file?.gridId, gridIndex: $0.file?.gridIndex ?? 0) }
        if let k = SelectionRules.pinTarget(items) {
            let m = sorted[k]
            let isPinned = chats.conversation(peerId)?.pinnedIds().contains(m.id) == true
            list.append(.init(id: "pin", label: isPinned ? "Unpin" : "Pin", icon: isPinned ? "coura_pin_filled" : "coura_pin", rank: 3) {
                selected = []
                if isPinned { setPin(m.id, pinned: false, dur: 0) } else { pinAsk = m.id }
            })
        }
        // A poll: take back my vote, or close it (its author), in the ⋮ menu (Android).
        if msgs.count == 1, let m = msgs.first, let spec = PollSpec.parse(json: m.poll), let me = account.couraId {
            let open = spec.endTime.map { $0 > Int64(TrustedClock.now) } ?? true
            if open && spec.revote && polls.votes("c:" + peerId, m.id).contains(where: { $0.voter == me && (!$0.choices.isEmpty || $0.other) }) {
                list.append(.init(id: "retract", label: "Take back my vote", icon: "", rank: 8) {
                    selected = []
                    vote(m, choices: [], other: false, otherText: "")
                })
            }
            // Its author edits it as long as nobody voted, within the edit window of any message (Android).
            if open && m.sent && !polls.votes("c:" + peerId, m.id).contains(where: { !$0.choices.isEmpty || $0.other })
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
        if msgs.count == 1, let m = msgs.first, Reactions.isEditable(m) {
            list.append(.init(id: "edit", label: "Edit", icon: "coura_edit", rank: 4) {
                selected = []
                replyTarget = nil
                editTarget = m
                draft = m.text
            })
        }
        if !SelectionRules.copy(items) { list.removeAll { $0.id == "copy" } }
        if !SelectionRules.save(items) { list.removeAll { $0.id == "save" } }
        if !SelectionRules.forward(items) { list.removeAll { $0.id == "share" || $0.id == "forward" } }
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
        let at = Int64(TrustedClock.now * 1000)
        if chats.applyPin(id, peer: peerId, pinned: pinned, at: at, durSec: dur) && pinned {
            chats.addNotice("📌 " + String(localized: "You pinned a message", bundle: AppLanguage.bundle), peer: peerId)
        }
        sendControl(["type": "pin", "id": id, "pin": pinned, "at": at, "dur": dur])
    }

    private var matches: [String] { searchMatches(chats.conversation(peerId)?.messages ?? [], query, text: { chatSearchText(text: $0.text, file: $0.file, poll: $0.poll, keyed: $0.keyed != nil) }, id: { $0.id }) }
    private func showMatch(_ proxy: ScrollViewProxy) {
        let list = matches
        guard searchPos >= 0, searchPos < list.count else { highlight = nil; return }
        highlight = list[searchPos]
        withAnimation { proxy.scrollTo(list[searchPos], anchor: .center) }
    }

    private func replyAuthor(_ m: ChatStore.Message) -> String {
        m.sent ? String(localized: "You", bundle: AppLanguage.bundle) : (chats.conversation(peerId)?.shownName ?? peerId)
    }

    private func deleteSelected(forEveryone: Bool) {
        let targets = (chats.conversation(peerId)?.messages ?? []).filter { selected.contains($0.id) }
        chats.deleteMessages(Set(targets.map(\.id)), peer: peerId)
        selected = []
        deleting = false
        guard forEveryone else { return }
        // A "deleted" instruction per message of mine, through the session (Android sendDeletion).
        for m in targets where m.sent {
            sendControl(["type": "deleted", "id": m.id, "trace": AccountSpace.current.defaults.bool(forKey: "coura.pref.deleteTrace")])
        }
    }

    private func react(_ id: String, emoji: String) {
        guard let me = account.couraId else { return }
        let at = Int64(TrustedClock.now * 1000)
        guard chats.applyReaction(id, peer: peerId, reactor: me, emoji: emoji, at: at) else { return }
        sendControl(["type": "react", "id": id, "e": emoji, "at": at])
    }

    private func submitEdit() {
        guard let t = editTarget else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        editTarget = nil
        draft = ""
        guard !text.isEmpty, text != t.text else { return }
        let at = Int64(TrustedClock.now * 1000)
        chats.applyEdit(t.id, peer: peerId, text: text, at: at)
        sendControl(["type": "edited", "id": t.id, "text": text, "at": at]) { ok in
            // Not delivered: the old text comes back, so both phones keep showing the same.
            if !ok { chats.revertEdit(t, peer: peerId) }
        }
    }

    // A poll of mine changed before any vote: the same edit as a text, with the new poll (Android).
    private func submitPollEdit(_ t: ChatStore.Message, _ spec: PollSpec) {
        let at = Int64(TrustedClock.now * 1000)
        let text = spec.fallbackText
        guard chats.applyEdit(t.id, peer: peerId, text: text, at: at, poll: spec.json) else {
            Toast.shared.show(String(localized: "Upload failed", bundle: AppLanguage.bundle)); return
        }
        sendControl(["type": "edited", "id": t.id, "text": text, "at": at, "poll": spec.dict]) { ok in
            // Not delivered: the poll as it was comes back, so both sides keep showing the same.
            if !ok { chats.revertEdit(t, peer: peerId); Toast.shared.show(String(localized: "Upload failed", bundle: AppLanguage.bundle)) }
        }
    }

    // Cleared on both phones: the other side gets clear_conv on the plain channel (Android).
    private func clearForEveryone() {
        chats.clear(peerId)
        guard let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        let payload: [String: Any] = ["type": "clear_conv", "from": id, "to": peerId,
                                      "ts": Int64(TrustedClock.now * 1000), "id": UUID().uuidString.lowercased()]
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
            // Not gone (offline): kept and sent again at the next pass (Outbox).
            // An edit is undone instead (both phones keep the same text).
            if !ok && body["type"] as? String != "edited" { Outbox.queue(text, to: peer) }
            done(ok)
        }
    }

    // A file or a voice message: shown at once from its local copy, then encrypted, uploaded
    // and sent (Android sendMsg with attachments / sendVoiceMessage).
    private func sendFile(_ data: Data, name: String, mime: String, voiceSeconds: Int? = nil, grid: (String, Int, Int)? = nil, original: Bool = false,
                          caption: String = "") {
        guard let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        // A voice message: disguised first when asked; if that fails nothing is sent (Android sendDisguised).
        if let secs = voiceSeconds, !name.hasPrefix("disguised_"), case let mode = VoiceDisguise.sendMode(peerId), mode != VoiceDisguise.off {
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
        if keyMode.enabled {
            guard !keyMode.key.isEmpty else { Toast.shared.show("Enter a key, or turn key mode off."); return }
            sendKeyedFile(data, name: name, mime: mime, id: id, pub: pub, sk: sk, caption: caption)
            return
        }
        // A file never answers a message (Android: only a text carries replyToId).
        let replyTo: String? = nil
        let msgId = UUID().uuidString.lowercased()
        let ts = Int64(TrustedClock.now * 1000)
        let ttl = chats.effectiveTtl(peerId)
        ConversationTtl.shareFollowed(peerId, chats: chats, account: account)
        let peer = peerId
        let store = account.store
        ProfilePhotos.shared.sendTo(peer, account: account, chats: chats)
        let once = viewOnceMode
        viewOnceMode = false
        Task {
            guard var local = await FileSender.prepare(data, name: name, mime: mime, id: msgId, voiceSeconds: voiceSeconds, original: original) else { return }
            if once && ViewOnce.kinds.contains(local.kind) { local.viewOnce = true }
            if let grid, local.kind == "image" || local.kind == "video" { local.gridId = grid.0; local.gridIndex = grid.1; local.gridTotal = grid.2 }
            chats.add(.init(id: msgId, text: caption, ts: ts, sent: true, status: "sending", replyTo: replyTo,
                            expiresAt: ttl.map { ts + $0 * 1000 }, file: local), peer: peer)
            guard let up = await FileSender.upload(local, accountSk: sk, progressId: msgId) else {
                chats.setStatus("error", message: msgId, peer: peer); return
            }
            var fields = up.fields(caption: caption)
            if voiceSeconds != nil { fields["fileSize"] = nil }
            do {
                _ = try await Messenger.sendFile(fields, to: peer, myId: id, myPubkeyHex: pub, privkey: sk, store: store,
                                                 relays: RelayPool(), messageId: msgId, ts: ts, replyTo: replyTo, ttl: ttl)
                chats.setFile(up, message: msgId, peer: peer)
                chats.setStatus("sent", message: msgId, peer: peer)
            } catch {
                chats.setStatus("error", message: msgId, peer: peer)
            }
        }
    }

    // A poll: the text apps from before polls show, the poll beside it (Android sendChatPoll).
    private func sendPoll(_ spec: PollSpec) {
        guard let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        let msgId = UUID().uuidString.lowercased()
        let ts = Int64(TrustedClock.now * 1000)
        let ttl = chats.effectiveTtl(peerId)
        ConversationTtl.shareFollowed(peerId, chats: chats, account: account)
        let text = spec.fallbackText
        chats.add(.init(id: msgId, text: text, ts: ts, sent: true, status: "sending", expiresAt: ttl.map { ts + $0 * 1000 }, poll: spec.json), peer: peerId)
        let peer = peerId, store = account.store
        Task {
            let ok = (try? await Messenger.sendText(text, to: peer, myId: id, myPubkeyHex: pub, privkey: sk, store: store, relays: RelayPool(),
                                                    messageId: msgId, ts: ts, ttl: ttl, poll: spec.dict)) != nil
            chats.setStatus(ok ? "sent" : "error", message: msgId, peer: peer)
        }
    }

    // My vote: kept here, then sent; the "Other" text only to the poll's author (Android sendPollVote).
    private func vote(_ m: ChatStore.Message, choices: [Int], other: Bool, otherText: String) {
        guard let me = account.couraId, let spec = PollSpec.parse(json: m.poll) else { return }
        let at = Int64(TrustedClock.now * 1000)
        guard polls.apply("c:" + peerId, msg: m.id, poll: spec, voter: me, choices: choices, other: other, otherText: otherText, at: at) else { return }
        var body: [String: Any] = ["type": "poll_vote", "id": m.id, "c": choices, "o": other, "at": at]
        if !m.sent && other && !otherText.isEmpty { body["x"] = otherText }
        sendControl(body)
    }

    // My own poll closed for both sides (Android sendPollClose).
    private func closePoll(_ m: ChatStore.Message) {
        guard m.sent, var spec = PollSpec.parse(json: m.poll) else { return }
        let at = Int64(TrustedClock.now * 1000)
        spec.closedAt = at / 1000
        chats.setPoll(spec.json, message: m.id, peer: peerId)
        sendControl(["type": "poll_close", "id": m.id, "at": at])
    }

    // Key mode: the file encrypted and uploaded as usual, its key and name sent under the shared key
    // (Android uploadAndSendKeyedFile / sendKeyedFileMessage).
    private func sendKeyedFile(_ data: Data, name: String, mime: String, id: String, pub: String, sk: Data, caption: String = "") {
        let msgId = UUID().uuidString.lowercased()
        let ts = Int64(TrustedClock.now * 1000)
        let ttl = chats.effectiveTtl(peerId)
        ConversationTtl.shareFollowed(peerId, chats: chats, account: account)
        let key = keyMode.key, peer = peerId, store = account.store
        Task {
            // Same metadata removal as any photo sent.
            var data = data
            if mime.hasPrefix("image/"), mime != "image/gif", AccountSpace.current.defaults.object(forKey: "coura.pref.stripMetadata") as? Bool ?? true,
               let clean = FileSender.stripImage(data) { data = clean }
            guard let sealed = try? FileTransfer.seal(data) else { return }
            var descriptor: [String: Any] = ["k": sealed.key.base64EncodedString(), "iv": "", "fileName": name,
                                             "fileSize": data.count, "fileMime": mime]
            if !caption.isEmpty { descriptor["caption"] = caption }
            guard let blob = KeyMode.encrypt(jsonString(descriptor), key: key) else { return }
            chats.add(.init(id: msgId, text: "", ts: ts, sent: true, status: "sending", expiresAt: ttl.map { ts + $0 * 1000 },
                            keyed: blob, keyedFileUrl: ""), peer: peer)
            guard let url = await FileTransfer.upload(sealed.body, accountSk: sk) else { chats.setStatus("error", message: msgId, peer: peer); return }
            let ok = (try? await Messenger.sendText(blob, to: peer, myId: id, myPubkeyHex: pub, privkey: sk, store: store, relays: RelayPool(),
                                                    messageId: msgId, ts: ts, ttl: ttl, keyedFileUrl: url)) != nil
            chats.setStatus(ok ? "sent" : "error", message: msgId, peer: peer)
        }
    }

    private func send() {
        // Waiting files go now, the typed text as the caption (Android sendMsg with attachments).
        if !pending.isEmpty {
            let files = pending
            pending = []
            // The text typed: the caption of the last file sent, photos and videos going first (Android).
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
        guard !text.isEmpty, let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        // Key mode with no key: nothing leaves (it would go out without the key's protection).
        if keyMode.enabled && keyMode.key.isEmpty { Toast.shared.show("Enter a key, or turn key mode off."); return }
        let keyed = keyMode.enabled ? KeyMode.encrypt(text, key: keyMode.key) : nil
        if keyMode.enabled && keyed == nil { return }
        draft = ""
        let replyTo = replyTarget?.id
        replyTarget = nil
        // The preview goes with the message only while its link is still in the text.
        let preview = pendingPreview.flatMap { text.contains($0.url) ? $0 : nil }
        pendingPreview = nil; pendingImage = nil; dismissedPreviewUrl = nil
        let msgId = UUID().uuidString.lowercased()
        let ts = Int64(TrustedClock.now * 1000)
        // Settings → Chats → Disappearing messages: the delay travels with the message.
        let ttl = chats.effectiveTtl(peerId)
        ConversationTtl.shareFollowed(peerId, chats: chats, account: account)
        chats.add(.init(id: msgId, text: keyed == nil ? text : "", ts: ts, sent: true, status: "sending", replyTo: replyTo,
                        expiresAt: ttl.map { ts + $0 * 1000 }, preview: keyed == nil ? preview : nil, keyed: keyed), peer: peerId)
        // My profile photo goes along (or its removal), as the privacy setting says.
        ProfilePhotos.shared.sendTo(peerId, account: account, chats: chats)
        Task {
            do {
                _ = try await Messenger.sendText(keyed ?? text, to: peerId, myId: id, myPubkeyHex: pub, privkey: sk,
                                                 store: account.store, relays: RelayPool(), messageId: msgId, ts: ts, replyTo: replyTo, ttl: ttl,
                                                 preview: keyed == nil ? preview : nil, isKeyed: keyed != nil)
                chats.setStatus("sent", message: msgId, peer: peerId)
                // The text went without waiting for its link's preview: fetched now (only by me, the
                // sender), then sent on its own (Android link_preview_update).
                if keyed == nil, preview == nil, LinkPreview.enabled, let url = LinkPreview.firstUrl(text),
                   let p = await LinkPreview.fetch(url, accountSk: sk)?.0 {
                    chats.setPreview(p, message: msgId, peer: peerId)
                    var body: [String: Any] = ["type": "link_preview_update", "targetMsgId": msgId]
                    for (k, v) in p.fields { body[k] = v }
                    _ = try? await Messenger.sendPayload(body, to: peerId, myPubkeyHex: pub, privkey: sk, relays: RelayPool())
                }
            } catch {
                chats.setStatus("error", message: msgId, peer: peerId)
            }
        }
    }

    private struct Day { let label: String; var messages: [ChatStore.Message] }
    private func groupedByDay(_ messages: [ChatStore.Message]) -> [Day] {
        var days: [Day] = []
        let cal = Calendar.current
        var lastDate: Date?
        for m in messages {
            let date = Date(timeIntervalSince1970: TimeInterval(m.ts) / 1000)
            if let lastDate, cal.isDate(date, inSameDayAs: lastDate), !days.isEmpty {
                days[days.count - 1].messages.append(m)
            } else {
                // As Android dayLabelText: Today, Yesterday, the weekday within a week, then the date.
                days.append(Day(label: dayLabelText(m.ts), messages: [m]))
            }
            lastDate = date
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
    var onCall: () -> Void = {}
    @EnvironmentObject var chats: ChatStore
    var body: some View {
        HStack(spacing: 0) {
            Button(action: onBack) {
                Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
            }
            .accessibilityIdentifier("back")
            // Avatar and name open the contact info, as on Android.
            HStack(spacing: 0) {
                ProfileAvatar(id: peerId, name: name, size: 36, fontSize: 13)
                // The delay in force here, always in view while writing (Android DisappearingSubtitle).
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(roboto(16, .bold)).foregroundStyle(Palette.textWhite).lineLimit(1)
                    if let ttl = chats.effectiveTtl(peerId) {
                        Text("⏱ " + String(localized: String.LocalizationValue(ChatPrefs.ttlLabel(ttl)), bundle: AppLanguage.bundle))
                            .font(roboto(12)).foregroundStyle(Palette.textMuted).lineLimit(1)
                    }
                }
                .padding(.leading, 10)
                Spacer()
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onContactInfo)
            .accessibilityIdentifier("chatTitle")
            Button(action: onCall) {
                Image("ic_calls").renderingMode(.template).resizable().frame(width: 24, height: 24)
                    .foregroundStyle(Palette.textWhite.opacity(TorService.enabled ? 0.3 : 1)).frame(width: 48, height: 48)
            }
            .accessibilityIdentifier("chatCall")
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

// The pill behind the conversations' notices (Android chatNoticeTint / channelDayTint): the channels'
// blue on the COURA wallpaper (nil: a channel or room), a neutral veil on any other.
enum NoticeTint {
    static func color(_ scheme: ColorScheme, wallpaper: String?) -> Color {
        let dark = scheme == .dark
        if wallpaper == nil || wallpaper == ChatLooks.coura {
            return dark ? Color(hex: 0x5B8FD6).opacity(0.14) : Color(hex: 0x3F78B5).opacity(0.30)
        }
        return dark ? Color.white.opacity(0.12) : Color.black.opacity(0.20)
    }
}

// At the top of the history (Android EncryptionBanner): the lock inside the sentence, white on the pill.
struct EncryptionBanner: View {
    var text: LocalizedStringKey = "End-to-end encrypted conversation. Only the people in this conversation can read your messages."
    var wallpaper: String? = nil
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        (Text(Image(systemName: "lock.fill")).font(.system(size: 13)) + Text(" ") + Text(text))
            .font(roboto(12, .medium)).foregroundStyle(.white).multilineTextAlignment(.center)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 10).fill(NoticeTint.color(scheme, wallpaper: wallpaper)))
            .padding(.horizontal, 32).padding(.vertical, 10)
            .frame(maxWidth: .infinity)
    }
}

struct DayLabel: View {
    let text: String
    var wallpaper: String? = nil
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Text(LocalizedStringKey(text)).font(roboto(13, .semibold)).foregroundStyle(.white)
            .padding(.horizontal, 10).padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 12).fill(NoticeTint.color(scheme, wallpaper: wallpaper)))
            .padding(.vertical, 4)
    }
}

// A system notice in a conversation ("X left the group"…), with the day labels' look (Android ChatNotice).
struct ChatNotice: View {
    let text: String
    var wallpaper: String? = nil
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        pinAwareText(text, size: 12).font(roboto(12, .medium)).foregroundStyle(.white).multilineTextAlignment(.center)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 10).fill(NoticeTint.color(scheme, wallpaper: wallpaper)))
            .padding(.horizontal, 32).padding(.vertical, 6)
            .frame(maxWidth: .infinity)
    }
}

// "Classic" bubble: 8 dp corners, the bottom one on the sender's side nearly square (2 dp).
struct MessageBubble: View {
    let message: ChatStore.Message
    // The text's line height for its size: 1.6× in a conversation, 1.375× in a group or a room (Android).
    var lineFactor: CGFloat = 1.6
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
    // The quoted author's colour (a group member's bright colour; Android ReplyQuote accent).
    var quoteAccent: Color = Palette.accentBlue
    // "📌" before the time while the message is pinned.
    var pinnedMark = false
    // The first bubble of a run (same side, same day, under 10 minutes apart).
    var runStart = true
    // A tap on a file: download it, or open it once here.
    var onFile: (() -> Void)? = nil
    var myId: String? = nil
    var peerFallback = ""
    var pollVotes: [PollVote] = []
    var onPollVote: (([Int], Bool, String) -> Void)? = nil
    // An album: every message of it, shown as one grid; a cell's tap opens that one.
    var album: [ChatStore.Message] = []
    var onAlbumOpen: ((ChatStore.Message) -> Void)? = nil
    var selected = false
    @ObservedObject private var search = ChatSearchHighlight.shared
    @ObservedObject private var longTexts = LongTexts.shared
    @ObservedObject private var keyModeState = KeyMode.shared
    @EnvironmentObject var settings: AppSettings
    @AppStorage(BubbleShape.key) private var shapeId = "classic"
    @Environment(\.chatBubbleColor) private var bubbleColor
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
                    ReplyQuote(author: quote.0, preview: quote.1, mine: message.sent, onTap: onQuoteTap, accent: quoteAccent)
                        .padding(.horizontal, -8).padding(.top, -3).padding(.bottom, 2)
                }
                // A keyed text (key mode).
                if let blob = message.keyed {
                    KeyedContent(id: message.id, blob: blob, sent: message.sent, fileUrl: message.keyedFileUrl, ts: message.ts, peer: peerFallback)
                } else
                // A poll: its card in place of the text (Android PollMessageBubble).
                if let spec = PollSpec.parse(json: message.poll) {
                    PollCard(spec: spec, votes: pollVotes, myId: myId ?? "", isAuthor: message.sent, shuffleSeed: message.id + (myId ?? ""),
                             onBubble: message.sent, onVote: { c, o, t in onPollVote?(c, o, t) })
                        .padding(.horizontal, -12).frame(minWidth: 240)
                } else
                // A message that is only a COURA link: its card (Android standalone link cards).
                if let l = CouraLink.standalone(message.text), l.type == "call" {
                    CallLinkCard(link: l.link, sent: message.sent).padding(.vertical, 4)
                } else if let gp = GroupLinkCard.parts(message.text) {
                    GroupLinkCard(link: gp.2, sent: message.sent, groupId: gp.0, knownName: gp.1, invited: true).padding(.vertical, 4)
                } else if let l = CouraLink.standalone(message.text), l.type == "join" {
                    GroupLinkCard(link: l.link, sent: message.sent).padding(.vertical, 4)
                } else if let l = CouraLink.standalone(message.text), l.type == "invite" || l.type == "add" {
                    InviteLinkCard(link: l.link, sent: message.sent, senderName: senderName ?? peerFallback,
                                   showValidity: l.type == "invite").padding(.vertical, 4)
                } else {
                    // On my own (blue) bubble "See more" is white and bold: the blue would not show.
                    // Nothing readable: Android's encrypted_placeholder.
                    FoldedText(text: message.text.isEmpty ? AttributedString(String(localized: "🔒 Encrypted", bundle: AppLanguage.bundle)) : linkified(message.text, sent: message.sent), key: message.text,
                               font: roboto(MessageFontSize.size(settings.messageFontSize)),
                               color: message.sent ? .white : Palette.textWhite, moreColor: message.sent ? .white : Palette.accentBlue,
                               lineSpacing: MessageFontSize.size(settings.messageFontSize) * (lineFactor - 1.17),
                               maskColor: message.sent ? (bubbleColor ?? Palette.bubbleSent) : Palette.bubbleReceived)
                        // Android's line height also leaves room above the first line.
                        .padding(.vertical, MessageFontSize.size(settings.messageFontSize) * (lineFactor - 1.17) / 2)
                    // The rest of a long text, from a server the sender chose: on a tap.
                    if message.longRef != nil {
                        Button { LongTexts.shared.resolve(message.id, tapped: true) } label: {
                            HStack(spacing: 4) {
                                Image("coura_save").renderingMode(.template).resizable().frame(width: 16, height: 16)
                                Text(longTexts.inFlight.contains(message.id) ? "Starting…" : "Download").font(roboto(13, .semibold))
                            }
                            .foregroundStyle(message.sent ? .white : Palette.accentBlue)
                        }
                        .buttonStyle(.plain).padding(.top, 4)
                    }
                    if let p = message.preview { LinkPreviewCard(preview: p, sent: message.sent).padding(.horizontal, -2).padding(.top, 4) }
                }
                // "📌 edited  10:32" then the tick, close to the bubble's corner (Android time row).
                // A keyed file opened with its key shows its own time in its own bubble.
                if !(message.keyedFileUrl != nil && keyModeState.decryptedFiles[message.id] != nil) { HStack(spacing: 2) {
                    Group {
                        if pinnedMark { pinGlyph(11).padding(.trailing, 2) }
                        if message.editedAt != nil {
                            Text("edited").font(roboto(11)).padding(.trailing, 6)
                        }
                        Text(messageTime(message.ts)).font(roboto(11))
                    }
                    .foregroundStyle((message.sent ? Color.white : Palette.textWhite).opacity(0.55))
                    if message.sent { Tick(status: message.status) }
                }
                .padding(.trailing, -5).padding(.bottom, -4) }
            }
            .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 7)
            }
            }
            // Appearance > Bubble shape; the pointed style's tail only on the first bubble of a run.
            .background(BubbleShape.shape(shapeId, sent: message.sent, runStart: runStart)
                .fill(message.sent ? (bubbleColor ?? Palette.bubbleSent) : Palette.bubbleReceived))
            .background(alignment: .topLeading) {
                if shapeId == "tail" && runStart {
                    GeometryReader { g in
                        BubbleTail(sent: message.sent).fill(message.sent ? (bubbleColor ?? Palette.bubbleSent) : Palette.bubbleReceived)
                            .frame(width: g.size.width, height: g.size.height)
                    }
                }
            }
            // Selected: the blue check in the bubble's corner (Android).
            .overlay(alignment: .bottomTrailing) {
                if selected {
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 20, height: 20).background(Circle().fill(Color(hex: 0x2563eb))).padding(4)
                        .allowsHitTesting(false)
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
                ReplyQuote(author: quote.0, preview: quote.1, mine: message.sent, onTap: onQuoteTap, accent: quoteAccent).padding(.horizontal, 4).padding(.top, 4)
            }
            if f.viewOnce == true {
                ViewOnceBubble(message: message, file: f, onOpen: { onFile?() })
            } else {
            switch f.kind {
            case "audio":
                VoiceBubble(message: message, file: f, avatarId: message.sent ? (myId ?? "") : (avatarId ?? peerFallback),
                            avatarName: message.sent ? "" : (senderName ?? ""), onDownload: { onFile?() })
            case "image", "video":
                if album.count > 1 {
                    MediaGridBubble(msgs: album, onOpen: { m in onAlbumOpen?(m) }).padding(3)
                } else {
                    MediaBubble(message: message, file: f, onOpen: { onFile?() }, showTime: message.text.isEmpty).padding(3)
                    if !message.text.isEmpty {
                        CaptionLine(message: message, fg: message.sent ? .white : Palette.textWhite).frame(maxWidth: 256, alignment: .leading)
                    }
                }
            case "audiofile":
                AudioFileBubble(message: message, file: f, onDownload: { onFile?() })
            default:
                DocumentBubble(message: message, file: f, onOpen: { onFile?() })
            }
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
    @Environment(\.chatSeenTick) private var seenColor
    var body: some View {
        switch status {
        case "seen":
            Image("ic_ticks_double").renderingMode(.template).resizable().frame(width: 16, height: 11)
                .foregroundStyle(seenColor)
        // A message that never has receipts (an ephemeral room's).
        case "none":
            EmptyView()
        // Not out yet, or waiting for a channel member's admission: a clock, never a tick.
        case "sending", "error", "queued":
            Image(systemName: "clock").resizable().frame(width: 13, height: 13).foregroundStyle(Color.white.opacity(0.5))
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
    var onAttach: () -> Void = {}
    var onCamera: () -> Void = {}
    // A recorded voice message and its length in seconds.
    var onVoice: (Data, Int) -> Void = { _, _ in }
    // Where a voice is disguised (its conversation): the mask, to leave it off for this message.
    var disguiseConv: String? = nil
    // Files wait above: send instead of the microphone, the + in blue (Android).
    var hasAttachments = false
    @State private var disguiseOff = false
    @State private var dragUp: CGFloat = 0
    private var disguised: Bool { disguiseConv != nil && VoiceDisguise.mode(for: disguiseConv) != VoiceDisguise.off }
    // The view-once switch (Android ViewOnceToggleBadge), in a conversation only.
    var viewOnce: Binding<Bool>? = nil
    // A room whose creator turned voice messages off: the send button only (Android allowVoice).
    var allowVoice = true
    // Key mode without a key: said before recording, not after (Android keyMissing); true stops it.
    var voiceBlocked: () -> Bool = { false }
    // The recording bar's height: 56 in a conversation, 48 in a group (Android).
    var recordingHeight: CGFloat = 56
    // "Post…" in a channel.
    var placeholder = "Message…"
    // Settings → Chats → "Enter key sends": the return key sends instead of starting a new line.
    @AppStorage("coura.pref.enterSends") private var enterSends = false
    @Environment(\.colorScheme) private var scheme
    @StateObject private var recorder = VoiceRecorder()
    @State private var recording = false
    @State private var locked = false
    @State private var dragX: CGFloat = 0
    @State private var cancelAnim = false
    @State private var pressed = false

    var body: some View {
        let dark = scheme == .dark
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !hasAttachments
        HStack(alignment: .bottom, spacing: 6) {
            if recording || cancelAnim {
                recordingBar.frame(maxWidth: .infinity)
            } else {
                field(dark: dark, empty: empty)
            }
            // Mic (hold to record) or send: blue in the light theme; in the dark theme the mic is light grey.
            Group {
                if locked || !empty || !allowVoice {
                    SendGlyph().fill(.white).frame(width: 20, height: 20)
                } else {
                    Image("ic_mic").renderingMode(.template).resizable().frame(width: 20, height: 20)
                        .foregroundStyle(dark ? Color(hex: 0x0d1117) : .white)
                }
            }
            .frame(width: 48, height: 48)
            .background(Circle().fill(dark && empty && !locked && allowVoice ? Color(hex: 0xE8EAF0) : Palette.appAccent))
            .contentShape(Circle())
            // Recording, not locked yet: the padlock above, rising with the finger (Android).
            .overlay(alignment: .top) {
                if recording && !locked && !cancelAnim {
                    VStack(spacing: 4) {
                        Image("coura_lock").renderingMode(.template).resizable().frame(width: 18, height: 18)
                            .foregroundStyle(Color(hex: 0x3B5BF6))
                            .frame(width: 40, height: 40)
                            .background(Circle().fill(Palette.border))
                            .overlay(Circle().stroke(Color(hex: 0x3B5BF6), lineWidth: 1.5))
                        RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.15)).frame(width: 2, height: 30)
                    }
                    .offset(y: -86 - min(dragUp, 150))
                    .allowsHitTesting(false)
                }
            }
            .gesture(micGesture(empty: empty))
            .accessibilityElement().accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("sendMessage")
            .accessibilityAction { if !empty { onSend() } }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
    }

    // Android's gesture on the right button: a text is sent on press; with no text, holding
    // records, sliding left past 80 cancels, up past 150 locks, releasing sends (from 1 s).
    private func micGesture(empty: Bool) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                if !pressed {
                    pressed = true
                    if locked { return }
                    if !empty { onSend(); return }
                    guard allowVoice, !voiceBlocked() else { return }
                    Task {
                        guard await VoiceRecorder.permission() else { return }
                        if pressed, recorder.start() { recording = true; dragX = 0 }
                    }
                    return
                }
                guard recording, !locked, !cancelAnim else { return }
                dragX = min(0, v.translation.width)
                dragUp = max(0, -v.translation.height)
                if v.translation.height < -150 { locked = true; dragX = 0; dragUp = 0 }
                else if v.translation.width < -80 {
                    recorder.cancel(); recording = false; dragX = 0
                    cancelAnim = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { cancelAnim = false }
                }
            }
            .onEnded { _ in
                pressed = false
                dragUp = 0
                if locked {
                    // Locked: this press was on the send button.
                    if recording { finish() }
                    return
                }
                if recording { finish() }
            }
    }

    private func finish() {
        let out = recorder.stop()
        recording = false; locked = false; dragX = 0
        VoiceDisguise.skipNext = disguised && disguiseOff
        disguiseOff = false
        if let (data, secs) = out { onVoice(data, secs) } else { VoiceDisguise.skipNext = false }
    }

    private var recordingBar: some View {
        HStack(spacing: 10) {
            if cancelAnim {
                // The red bin pops up and hops, then the bar goes (Android VoiceCancelAnimation).
                VoiceCancelHop().frame(maxWidth: .infinity)
            } else if !locked {
                RecordingWave()
                Text(timeText).font(mono(14, .semibold)).foregroundStyle(Palette.textWhite)
                VoiceSlideHint(dragX: dragX)
            } else {
                Button { recorder.cancel(); recording = false; locked = false; disguiseOff = false } label: {
                    Image("ic_delete_trash").renderingMode(.template).resizable().frame(width: 18, height: 18)
                        .foregroundStyle(Palette.textMuted).frame(width: 32, height: 32)
                }
                RecordingWave(paused: recorder.paused)
                Text(timeText).font(mono(14, .semibold)).foregroundStyle(Palette.textWhite)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // Only when the voice is disguised here: it can be left off for this message.
                if disguised {
                    VoiceDisguiseToggleBadge(isOn: !disguiseOff) { disguiseOff.toggle() }
                }
                if let viewOnce {
                    ViewOnceToggleBadge(isOn: viewOnce.wrappedValue) { viewOnce.wrappedValue.toggle() }
                }
                Button { recorder.togglePause() } label: {
                    Image(recorder.paused ? "mi_play_arrow" : "mi_pause").renderingMode(.template).resizable()
                        .frame(width: 22, height: 22).foregroundStyle(Color(hex: 0xef4444)).frame(width: 32, height: 32)
                }
            }
        }
        .padding(.horizontal, recordingHeight < 56 ? 12 : 14).frame(height: recordingHeight)
        .background(RoundedRectangle(cornerRadius: 20).fill(scheme == .dark ? Palette.surfaceBg2 : Palette.bgDark))
        .accessibilityIdentifier("voiceRecordingBar")
    }

    private var timeText: String { "\(recorder.seconds / 60):" + String(format: "%02d", recorder.seconds % 60) }

    @ViewBuilder private func field(dark: Bool, empty: Bool) -> some View {
            // "Add" (attachments) at the start of the field, the camera at the end while it is empty.
            HStack(spacing: 4) {
                Button(action: onAttach) {
                    Image("ic_add_attach").renderingMode(.template).resizable().frame(width: 24, height: 24)
                        .foregroundStyle(hasAttachments ? Palette.accentBlue : Palette.textWhite).frame(width: 36, height: 36)
                }
                .accessibilityIdentifier("attachButton")
                TextField("", text: $text, prompt: Text(LocalizedStringKey(placeholder)).font(roboto(15)).foregroundColor(Palette.textMuted.opacity(0.5)),
                          axis: .vertical)
                    .font(roboto(16)).foregroundStyle(Palette.textWhite).lineLimit(1...5)
                    .submitLabel(enterSends ? .send : .return)
                    .onChange(of: text) { _, v in
                        // A vertical field puts the return key in the text: taken as "send" when asked.
                        if enterSends, v.hasSuffix("\n") { text = String(v.dropLast()); onSend() }
                    }
                    .accessibilityIdentifier("messageField")
                if empty {
                    Button(action: onCamera) {
                        Image("mo_photo_camera").renderingMode(.template).resizable().frame(width: 26, height: 26)
                            .foregroundStyle(Palette.textMuted.opacity(0.6)).frame(width: 36, height: 36)
                    }
                }
            }
            .padding(.leading, 4).padding(.trailing, 14).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 20).fill(dark ? Palette.surfaceBg2 : Palette.bgDark))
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
    var link = false
    let muted: Bool
    var keyMode = false
    let onClose: () -> Void
    let onSelect: (String) -> Void
    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.clear.contentShape(Rectangle()).onTapGesture(perform: onClose)
            VStack(alignment: .leading, spacing: 0) {
                item("contact", link ? "Contact info" : known ? "View contact" : "Add to contacts")
                item("search", "Search")
                item("clear", "Clear content")
                item("mute", muted ? "Unmute" : "Mute")
                Button { onSelect("keymode") } label: {
                    (Text("Key mode:") + Text(" ") + (keyMode ? Text("ON") : Text("OFF")).foregroundColor(keyMode ? Palette.accentBlue : Palette.textMuted).font(roboto(15, .semibold)))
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

// The call button's menu (Android DropdownMenu): Voice call, Video call, under the button.
struct CallTypeMenu: View {
    let onClose: () -> Void
    let onPick: (String) -> Void
    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.clear.contentShape(Rectangle()).onTapGesture(perform: onClose)
            VStack(alignment: .leading, spacing: 0) {
                item("audio", "ic_calls", "Voice call")
                item("video", "ic_videocam", "Video call")
            }
            .padding(.vertical, 8)
            .fixedSize()
            .background(RoundedRectangle(cornerRadius: 14).fill(Palette.dialogBg).shadow(color: .black.opacity(0.2), radius: 8, y: 2))
            .padding(.top, 64).padding(.trailing, 48)
        }
    }
    private func item(_ type: String, _ icon: String, _ label: LocalizedStringKey) -> some View {
        Button { onPick(type) } label: {
            HStack(spacing: 12) {
                Image(icon).renderingMode(.template).resizable().frame(width: 22, height: 22)
                Text(label).font(roboto(16))
            }
            .foregroundStyle(Palette.textWhite)
            .frame(minHeight: 48).padding(.horizontal, 12).padding(.trailing, 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("call-" + type)
    }
}

// Recording cancelled by sliding: a red bin pops up (springy) and hops twice (Android VoiceCancelAnimation).
struct VoiceCancelHop: View {
    @State private var scale: CGFloat = 0.4
    @State private var hop: CGFloat = 0
    var body: some View {
        Image("ic_delete_trash").renderingMode(.template).resizable().frame(width: 24, height: 24)
            .foregroundStyle(Color(hex: 0xef4444))
            .scaleEffect(scale).offset(y: hop)
            .onAppear {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.45)) { scale = 1 }
                withAnimation(.easeOut(duration: 0.16)) { hop = -14 }
                withAnimation(.easeIn(duration: 0.2).delay(0.16)) { hop = 0 }
                withAnimation(.easeOut(duration: 0.11).delay(0.36)) { hop = -5 }
                withAnimation(.easeIn(duration: 0.13).delay(0.47)) { hop = 0 }
            }
    }
}
