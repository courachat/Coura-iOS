import SwiftUI

// The main screen, as on Android: the header (AppHeader.kt), the filter chips and the conversation
// rows (ConversationsScreen.kt), the new-conversation button and the floating bottom bar
// (BottomNav.kt). Same sizes, paddings, colors and icons.
struct MainView: View {
    @EnvironmentObject var account: Account
    @EnvironmentObject var chats: ChatStore
    @EnvironmentObject var groups: GroupStore
    @EnvironmentObject var settings: AppSettings
    @Environment(\.colorScheme) private var scheme
    @State private var tab = "chats"
    @ObservedObject private var callLog = CallLog.shared
    @State private var showMenu = false
    @State private var showAddContact = false
    @State private var searching = false
    @State private var query = ""
    @State private var convSelected: Set<String> = []
    @State private var contactSelected: Set<String> = []
    @State private var callSelected: Set<String> = []
    @State private var showCallDelete = false
    // Call link selection (Android callLinkSelectedIds) and what its bar opens.
    @State private var linkSelected: Set<String> = []
    @State private var showLinkDelete = false
    @State private var openCallLink: String?
    @State private var forwardLink: String?
    @State private var shareLink: String?
    @State private var confirmContactDelete = false
    @ObservedObject private var calls = CallSession.shared
    @ObservedObject private var linkSignals = CallLinkSignals.shared
    @State private var showConvDelete = false
    @State private var lockAfterSetup: [String]? = nil
    @ObservedObject private var lock = ChatLock.shared
    @Environment(\.scenePhase) private var scenePhase
    // Screens on top of the main one, as Android's navigation back stack.
    enum Route: Hashable { case chat(String), newConversation, profile, settings, appearance, notifications, privacy, chatSettings, network, invite, help, contactInfo(String), contactCard(String), group(String), newGroup, groupInfo(String), encryptFile, encryptFolder, decryptFile, lockedChats, recoveryHub, recoveryCode, backup, accounts, channel(String), newChannel, newRoom }
    @State private var path: [Route] = []

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                if tab == "chats" && !convSelected.isEmpty {
                    convSelectionBar
                } else if tab == "calls" && !linkSelected.isEmpty {
                    callLinkSelectionBar
                } else if tab == "calls" && !callSelected.isEmpty {
                    // Only "Delete" makes sense for calls (Android SelectionBar: ✕, the chat bar's background).
                    MessageSelectionBar(count: callSelected.count, actions: [
                        .init(id: "delete", label: "Delete", icon: "ic_delete_trash", rank: 0) { showCallDelete = true }
                    ], onClose: { callSelected = [] })
                } else if tab == "contacts" && !contactSelected.isEmpty {
                    SelectionHeader(count: contactSelected.count, onClose: { contactSelected = [] }) {
                        BarIcon(asset: "ic_delete_trash", id: "sel-delete") {
                            // A link contact goes with its conversation and session, for good: asked
                            // first. An ID contact goes at once (Android).
                            if contactSelected.contains(where: { LinkEngine.isLink($0) }) { confirmContactDelete = true }
                            else { for id in contactSelected { chats.deleteContact(id) }; contactSelected = [] }
                        }
                    }
                } else {
                    AppHeader(showSearch: tab != "coura", onSearch: { searching.toggle(); if !searching { query = "" } }, onMenu: { showMenu = true }, onProfile: { path.append(.profile) },
                              onOpenTor: { path.append(.network) })
                }
                if searching && tab == "chats" { SearchPill(text: $query) }
                if searching && tab == "contacts" { SearchPill(text: $query, placeholder: "Search contacts…") }
                if searching && tab == "calls" && callSelected.isEmpty { SearchPill(text: $query, placeholder: "Search calls…") }
                ZStack(alignment: .bottomTrailing) {
                    switch tab {
                    case "calls": CallsTab(selected: $callSelected, linkSelected: $linkSelected, openLink: $openCallLink,
                                           query: query, searching: searching,
                                           onStartCall: { id, type in
                                               // A group or a call link: the group call; else a one-to-one call.
                                               if id.hasPrefix("LINK-") { GroupCallEngine.shared.join(id, type: type, title: String(localized: "Call via link", bundle: AppLanguage.bundle)) }
                                               else if let g = groups.group(id) { GroupCallEngine.shared.join(id, type: type, title: g.name) }
                                               else { calls.start(peer: id, type: type) }
                                           },
                                           // A group call opens its group; a call link has no chat.
                                           onOpenChat: { id in
                                               if id.hasPrefix("GRP-") { path.append(.group(id)) }
                                               else if !id.hasPrefix("LINK-") { path.append(.chat(id)) }
                                           },
                                           onNewConversation: { path.append(.newConversation) })
                    case "contacts": ContactsTab(onOpen: { path.append(.contactCard($0)) }, onAdd: { showAddContact = true },
                                                 selected: $contactSelected, query: query)
                    case "coura": FilesTab(onOpen: { path.append($0 == "encrypt" ? .encryptFile : $0 == "folder" ? .encryptFolder : .decryptFile) })
                    default:
                        ConversationList(onOpen: { path.append(.chat($0)) }, onOpenGroup: { path.append(.group($0)) },
                                         onOpenChannel: { path.append(.channel($0)) }, query: query,
                                         selected: $convSelected, onSecretCode: {
                            query = ""; searching = false
                            lock.revealed = true
                            path.append(.lockedChats)
                        })
                        // FAB: dark navy in dark mode, accent blue with a light shadow in light mode.
                        FabButton { path.append(.newConversation) }
                            .padding(16)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // Locked chats never count in the badge.
                BottomNav(active: tab, unread: chats.conversations.filter { $0.unread > 0 && !lock.isLocked($0.id) }.count
                          + groups.groups.filter { $0.unread > 0 && !lock.isLocked($0.id) }.count
                          + ChannelStore.shared.channels.filter { ($0.unread + ChannelDms.unread($0.id)) > 0 && !lock.isLocked($0.id) }.count,
                          missed: callLog.entries.filter { $0.missed && !$0.outgoing && $0.seen != true && !lock.isLocked($0.peerId) }.count) {
                    tab = $0
                    // Opening the Calls tab clears its badge (Android markAllMissedCallsSeen).
                    if $0 == "calls" { callLog.markMissedSeen() }
                    convSelected = []; contactSelected = []; callSelected = []; linkSelected = []
                    // A new tab starts without the search (Android).
                    searching = false; query = ""
                }
            }
            .background(Palette.bgDark.ignoresSafeArea())
            // The keyboard covers the bottom bar, as on Android, instead of pushing it up.
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .overlay {
                if showMenu {
                    OverflowMenu(tab: tab, onClose: { showMenu = false }, onSelect: menuAction)
                }
                if showAddContact { ContactDialog(onClose: { showAddContact = false }) }
                if showConvDelete {
                    let chosen = convSelected.compactMap { ChannelStore.shared.channel($0) }
                    let anyMine = chosen.contains { ChannelCreator.isMine($0.id) }
                    let single = convSelected.count == 1 && chosen.count == 1
                    DeleteConfirmDialog(title: single ? (anyMine ? "Delete channel" : "Leave channel")
                                            : convSelected.count > 1 ? "Delete \(convSelected.count) chats?" : "Delete this chat?",
                                        message: anyMine ? "The channel and its posts will disappear for all subscribers too. This cannot be undone." : nil,
                                        confirmLabel: single && !anyMine ? "Confirm" : "Delete",
                                        onCancel: { showConvDelete = false }) {
                        for id in convSelected {
                            if ChannelStore.shared.channel(id) != nil {
                                if ChannelCreator.isMine(id) { Task { await ChannelCreator.closeChannel(id) } }
                                else { Task { await ChannelEngine.leave(id) }; ChannelSocialStore.shared.forget(id) }
                            } else if id.hasPrefix("GRP-") { groups.delete(id) } else { chats.delete(id) }
                        }
                        convSelected = []
                        showConvDelete = false
                    }
                }
                if confirmContactDelete {
                    DeleteConfirmDialog(title: "Delete?", message: "Also erases the secure session: you will need a new link to reconnect.",
                                        confirmLabel: "Delete the contact", onCancel: { confirmContactDelete = false }) {
                        for id in contactSelected { if LinkEngine.isLink(id) { chats.deleteLinkContact(id) } else { chats.deleteContact(id) } }
                        contactSelected = []
                        confirmContactDelete = false
                        Toast.shared.show("Contact deleted")
                    }
                }
                if showCallDelete {
                    DeleteConfirmDialog(title: callSelected.count > 1 ? "Delete \(callSelected.count) calls?" : "Delete this call?",
                                        onCancel: { showCallDelete = false }) {
                        CallLog.shared.delete(callSelected)
                        callSelected = []
                        showCallDelete = false
                    }
                }
                if showLinkDelete {
                    DeleteConfirmDialog(title: linkSelected.count > 1 ? "Delete \(linkSelected.count) links?" : "Delete this link?",
                                        message: "Links already shared will stop working.",
                                        onCancel: { showLinkDelete = false }) {
                        for id in linkSelected { CallLinks.shared.cancel(id) }
                        linkSelected = []
                        showLinkDelete = false
                    }
                }
                if let ids = lockAfterSetup {
                    ChatLockSetupDialog(onDismiss: { lockAfterSetup = nil }, onDone: { lockAfterSetup = nil; lockChats(ids) })
                }
            }
            // A selected call link forwarded as its bare link (the rich call card) or shared.
            .fullScreenCover(isPresented: Binding(get: { forwardLink != nil }, set: { if !$0 { forwardLink = nil } })) {
                ForwardView(items: [ForwardItem(text: forwardLink ?? "")], onDismiss: { forwardLink = nil })
            }
            .sheet(isPresented: Binding(get: { shareLink != nil }, set: { if !$0 { shareLink = nil } })) {
                ActivityView(items: [shareLink ?? ""]).presentationDetents([.medium, .large])
            }
            // Leaving the locked chats screen (or the app) hides them again.
            .onChange(of: path) { _, p in if !p.contains(.lockedChats) { lock.revealed = false } }
            // An "add" link opens that ID's conversation.
            // "Write to the team" from the website: the private conversation with the official channel.
            .fullScreenCover(isPresented: $linkSignals.openTeam) {
                NavigationStack { TeamChatView() }
            }
            // A channel link: its join screen first (CHANNELS §6), then the channel.
            .fullScreenCover(isPresented: Binding(get: { linkSignals.pendingChannel != nil }, set: { if !$0 { linkSignals.pendingChannel = nil } })) {
                if let link = linkSignals.pendingChannel {
                    JoinChannelView(link: link) { id in
                        linkSignals.pendingChannel = nil
                        if let id { path = [.channel(id)] }
                    }
                }
            }
            .onChange(of: linkSignals.openChat) { _, id in
                guard let id else { return }
                linkSignals.openChat = nil
                // A group (from its notification) or a person.
                if groups.group(id) != nil { path = [.group(id)] }
                else if ChannelStore.shared.channel(id) != nil { path = [.channel(id)] }
                else if id != account.couraId { path = [.chat(id)] }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background && lock.revealed { lock.revealed = false; path.removeAll() }
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .chat(let id): ChatView(peerId: id, onContactInfo: { path.append(.contactInfo(id)) })
                // Deleting the conversation goes back to the list.
                case .contactInfo(let id): ContactInfoView(peerId: id, onMessage: openChatFromInfo, onDeleted: { path = [] })
                case .contactCard(let id): ContactInfoView(peerId: id, fromContacts: true, onMessage: openChatFromInfo, onDeleted: { path = [] })
                // The chat replaces "New conversation", as on Android: back goes to the list.
                case .newConversation: NewConversationView(onOpen: { id in path = [.chat(id)] }, onNewGroup: { path = [.newGroup] },
                                                            onNewChannel: { path = [.newChannel] }, onNewRoom: { path = [.newRoom] })
                case .newChannel: NewChannelView(onCreated: { id in path = [.channel(id)] })
                case .group(let id): GroupChatView(groupId: id, onInfo: { path.append(.groupInfo(id)) }, onLeft: { path = [] })
                // Leaving the group goes back to the list.
                case .encryptFile: EncryptFileView()
                case .encryptFolder: EncryptFolderView()
                case .decryptFile: DecryptFileView()
                case .groupInfo(let id): GroupInfoView(groupId: id, onLeft: { path = [] })
                // The new group replaces its creation screen: back goes to the list.
                case .newGroup: NewGroupView(onCreated: { gid in path = [.group(gid)] })
                case .profile: MyProfileView()
                case .settings: SettingsView(onOpen: { id in
                    if id == "profile" { path.append(.profile) }
                    switch id {
                    case "appearance": path.append(.appearance)
                    case "notifications": path.append(.notifications)
                    case "privacy": path.append(.privacy)
                    case "chats": path.append(.chatSettings)
                    case "network": path.append(.network)
                    case "invite": path.append(.invite)
                    case "help": path.append(.help)
                    case "recovery": path.append(.recoveryHub)
                    case "account": path.append(.accounts)
                    default: break
                    }
                })
                case .appearance: AppearanceView()
                case .notifications: NotificationsView()
                case .privacy: PrivacyView()
                case .chatSettings: ChatSettingsView()
                case .network: NetworkView()
                case .invite: InviteFriendView()
                case .help: HelpView()
                case .backup: BackupView()
                case .accounts: AccountsView()
                case .recoveryHub: RecoveryHubView(onOpenCode: { path.append(.recoveryCode) }, onOpenBackup: { path.append(.backup) })
                case .recoveryCode: RecoveryCodeView()
                case .channel(let id):
                    if ChannelStore.shared.channel(id)?.isRoom == true { RoomView(channelId: id) } else { ChannelView(channelId: id) }
                case .newRoom: NewRoomView(onCreated: { id in path = [.channel(id)] })
                case .lockedChats: LockedChatsView(onOpen: { path.append(.chat($0)) }, onOpenGroup: { path.append(.group($0)) }, onOpenChannel: { path.append(.channel($0)) })
                }
            }
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    // "Message" in a contact's info: back to its chat when the info was opened from it, otherwise
    // the chat takes the info's place.
    private func openChatFromInfo(_ id: String) {
        if path.count >= 2, path[path.count - 2] == .chat(id) { path.removeLast() }
        else { if !path.isEmpty { path.removeLast() }; path.append(.chat(id)) }
    }

    private func lockChats(_ ids: [String]) {
        lock.setLocked(ids, true)
        Toast.shared.show("Locked")
    }

    // Android's conversation selection bar: back, the count, then Info (one chat only), Mute,
    // Pin, Lock and Delete.
    private var convSelectionBar: some View {
        let channels = ChannelStore.shared
        let allMuted = convSelected.allSatisfy { id in channels.channel(id).map { $0.muted } ?? (id.hasPrefix("GRP-") ? groups.group(id)?.isMuted == true : chats.conversation(id)?.isMuted == true) }
        let allPinned = convSelected.allSatisfy { id in channels.channel(id).map { $0.listPinned ?? false } ?? (id.hasPrefix("GRP-") ? groups.group(id)?.isPinned == true : chats.conversation(id)?.isPinned == true) }
        return SelectionHeader(count: convSelected.count, onClose: { convSelected = [] }) {
            if convSelected.count == 1, let id = convSelected.first {
                BarIcon(asset: "mo_info", id: "sel-info") {
                    convSelected = []
                    // A channel opens on its info (Android ChannelUi.openInfoFor).
                    if ChannelStore.shared.channel(id) != nil { ChannelOpen.infoFor = id; path.append(.channel(id)) }
                    else { path.append(id.hasPrefix("GRP-") ? .groupInfo(id) : .contactInfo(id)) }
                }
            }
            BarIcon(asset: allMuted ? "ic_bell" : "ic_bell_off", id: "sel-mute") {
                for id in convSelected {
                    if var c = channels.channel(id) { c.muted = !allMuted; channels.upsert(c) }
                    else if id.hasPrefix("GRP-") { groups.setMuted(!allMuted, group: id) } else { chats.setMuted(!allMuted, peer: id) }
                }
                convSelected = []
            }
            BarIcon(asset: "coura_pin", id: "sel-pin") {
                for id in convSelected {
                    if var c = channels.channel(id) { c.listPinned = !allPinned ? true : nil; channels.upsert(c) }
                    else if id.hasPrefix("GRP-") { groups.setPinned(!allPinned, group: id) } else { chats.setPinned(!allPinned, peer: id) }
                }
                convSelected = []
            }
            // Lock: the secret code is chosen at the first one.
            BarIcon(asset: "mo_lock", id: "sel-lock") {
                let ids = Array(convSelected)
                convSelected = []
                if lock.hasCode { lockChats(ids) } else { lockAfterSetup = ids }
            }
            BarIcon(asset: "ic_delete_trash", id: "sel-delete") { showConvDelete = true }
        }
    }

    // Android's call link selection bar: Info, Copy, Share and Forward with a single link, Delete always.
    private var callLinkSelectionBar: some View {
        let one = linkSelected.count == 1 ? linkSelected.first.flatMap { CallLinks.shared.link($0) } : nil
        let full: String? = one.flatMap { r in account.couraId.map { CallLinks.fullLink(CallLinks.code(host: $0, r)) } }
        var actions: [MessageSelectionBar.Action] = []
        if let one, let full {
            actions.append(.init(id: "info", label: "Info", icon: "mo_info", rank: -1) {
                linkSelected = []; openCallLink = one.roomId
            })
            actions.append(.init(id: "copy", label: "Copy", icon: "coura_copy", rank: 1) {
                UIPasteboard.general.string = full
                Toast.shared.show("Link copied!")
                linkSelected = []
            })
            actions.append(.init(id: "share", label: "Share", icon: "ic_share_circles", rank: 5) {
                linkSelected = []
                shareLink = String(format: String(localized: "Join my Coura call: %@", bundle: AppLanguage.bundle), full)
            })
            actions.append(.init(id: "forward", label: "Forward", icon: "ic_forward", rank: 6) {
                linkSelected = []; forwardLink = full
            })
        }
        actions.append(.init(id: "delete", label: "Delete", icon: "ic_delete_trash", rank: 0) { showLinkDelete = true })
        return MessageSelectionBar(count: linkSelected.count, actions: actions, onClose: { linkSelected = [] })
    }

    private func menuAction(_ id: String) {
        switch id {
        case "profile": path.append(.profile)
        case "settings": path.append(.settings)
        case "new_group": path.append(.newGroup)
        case "new_channel": path.append(.newChannel)
        case "new_room": path.append(.newRoom)
        // Android clearCallLog: the whole history at once.
        case "clear_calls": callLog.reset()
        case "add_contact": showAddContact = true
        // Set by hand: leaves "System".
        case "theme": settings.themeMode = scheme == .dark ? .light : .dark
        case "airplane": settings.airplane.toggle()
        default: break
        }
    }
}

struct AppHeader: View {
    var showSearch = true
    var onSearch: () -> Void = {}
    var onMenu: () -> Void = {}
    var onProfile: () -> Void = {}
    var onOpenTor: () -> Void = {}
    @EnvironmentObject var account: Account
    @Environment(\.colorScheme) private var scheme
    // Display mode (Appearance): compact puts my photo on the left instead of "COURA".
    @AppStorage(DisplayMode.key) private var compact = false
    @ObservedObject private var photos = ProfilePhotos.shared
    // Three taps on "COURA" within 0.8 s each, or a long press on my photo in compact mode: back to
    // the disguise screen when the disguise is on (Android onEnterDisguise).
    @State private var taps = 0
    @State private var lastTap = Date.distantPast

    private func enterDisguise() {
        guard Disguise.shared.kind != nil else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        Disguise.shared.backToCover()
    }

    var body: some View {
        HStack(spacing: 0) {
            if compact {
                ProfileAvatar(id: account.couraId ?? "", name: account.displayName, size: 36, photoKey: ProfilePhotos.myKey)
                    .padding(.leading, 4)
                    .onTapGesture(perform: onProfile)
                    .onLongPressGesture(minimumDuration: 0.5) { UIImpactFeedbackGenerator(style: .medium).impactOccurred(); enterDisguise() }
                    .accessibilityIdentifier("headerAvatar")
            } else {
                Text("COURA")
                    .font(roboto(23, .heavy))
                    .foregroundStyle(scheme == .dark ? Palette.textWhite : Palette.appAccent)
                    .padding(.leading, 5)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard Disguise.shared.kind != nil else { return }
                        let now = Date()
                        taps = now.timeIntervalSince(lastTap) < 0.8 ? taps + 1 : 1
                        lastTap = now
                        if taps >= 3 { taps = 0; enterDisguise() }
                    }
            }
            TorBadge(onTap: onOpenTor)
            Spacer()
            if showSearch { IconButton(systemName: "magnifyingglass", action: onSearch).accessibilityIdentifier("search") }
            // My avatar in normal display mode: initials in a thin ring; a tap opens My profile.
            if !compact {
                ZStack {
                    if let img = photos.image(ProfilePhotos.myKey) {
                        Image(uiImage: img).resizable().scaledToFill().frame(width: 28, height: 28).clipShape(Circle())
                    } else {
                        Circle().stroke(Palette.textWhite.opacity(0.55), lineWidth: 1.5)
                        // Same visual weight as the icons beside it (Android MyHeaderAvatar subtle).
                        Text(profileInitials(name: account.displayName, id: account.couraId ?? ""))
                            .font(roboto(28 * 0.36, .semibold))
                            .foregroundStyle(Palette.textWhite.opacity(0.85))
                    }
                }
                .frame(width: 28, height: 28)
                .frame(width: 48, height: 48)
                .contentShape(Rectangle())
                .onTapGesture(perform: onProfile)
                .accessibilityIdentifier("headerAvatar")
            }
            IconButton(systemName: "ellipsis", action: onMenu)
                .rotationEffect(.degrees(90))
                .accessibilityIdentifier("menu")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Palette.bgDark)
    }
}

// Tor's state next to the app's name, only while Tor is chosen (Android TorBadge): connected
// (normal), starting (pulsing), failed (red: nothing goes out then). A tap opens Network & servers.
struct TorBadge: View {
    let onTap: () -> Void
    @ObservedObject private var tor = TorService.shared
    @State private var dim = false
    var body: some View {
        if TorService.enabled {
            let failed: Bool = { if case .failed = tor.status { return true }; return false }()
            let starting: Bool = { if case .starting = tor.status { return true }; return false }()
            Image("coura_tor").renderingMode(.template).resizable().scaledToFit()
                .frame(width: 22, height: 22)
                .foregroundStyle(failed ? Palette.danger : Palette.textMuted)
                .opacity(starting && dim ? 0.35 : 1)
                .frame(width: 34, height: 34)
                .contentShape(Circle())
                .onTapGesture(perform: onTap)
                .padding(.leading, 6)
                .onAppear { withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { dim = true } }
                .accessibilityLabel(Text(tor.label))
                .accessibilityIdentifier("torBadge")
        }
    }
}

// Material's 48 dp icon button with a 24 dp icon.
struct IconButton: View {
    let systemName: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(roboto(20, .medium))
                .foregroundStyle(Palette.textWhite)
                .frame(width: 48, height: 48)
        }
    }
}

struct ConversationList: View {
    @EnvironmentObject var chats: ChatStore
    @EnvironmentObject var groups: GroupStore
    @ObservedObject var lock = ChatLock.shared
    let onOpen: (String) -> Void
    var onOpenGroup: (String) -> Void = { _ in }
    var onOpenChannel: (String) -> Void = { _ in }
    @ObservedObject private var channelStore = ChannelStore.shared
    @ObservedObject private var drafts = Drafts.shared
    var query = ""
    // Long press selects (Android selectedIds); while something is selected a tap selects too.
    @Binding var selected: Set<String>
    // The locked chats screen: only the locked ones. Otherwise they never show.
    var lockedView = false
    // The exact secret code typed in the search.
    var onSecretCode: () -> Void = {}
    @State private var filter = "all"
    @Environment(\.colorScheme) private var scheme

    // Search, as Android's list does: the name, the ID, or the last message shown in the row.
    private func matches(_ item: Item) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return true }
        let d = drafts.text(item.id)
        if item.id.localizedCaseInsensitiveContains(q) || (!d.isEmpty && d.localizedCaseInsensitiveContains(q)) { return true }
        switch item {
        case .chat(let c):
            return c.shownName.localizedCaseInsensitiveContains(q) || (d.isEmpty && c.lastText.localizedCaseInsensitiveContains(q))
        case .group(let g):
            return g.name.localizedCaseInsensitiveContains(q) || (d.isEmpty && preview(g).localizedCaseInsensitiveContains(q))
        case .channel(let c):
            return c.name.localizedCaseInsensitiveContains(q) || (d.isEmpty && channelPreview(c).localizedCaseInsensitiveContains(q))
        }
    }

    private enum Item: Identifiable {
        case chat(ChatStore.Conversation), group(GroupStore.Group), channel(ChannelRec)
        var id: String { switch self { case .chat(let c): return c.id; case .group(let g): return g.id; case .channel(let c): return c.id } }
        var ts: Int64 { switch self { case .chat(let c): return c.listTs; case .group(let g): return g.listTs; case .channel(let c): return c.lastActivity * 1000 } }
        var pinned: Bool { switch self { case .chat(let c): return c.isPinned; case .group(let g): return g.isPinned; case .channel(let c): return c.listPinned ?? false } }
        var isChannel: Bool { if case .channel = self { return true } else { return false } }
        // An ephemeral room: its own chip, out of "Channels" (Android FILTER_ROOMS).
        var isRoom: Bool { if case .channel(let c) = self { return c.isRoom } else { return false } }
    }

    private func toggle(_ id: String) {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    private func tap(_ id: String, open: () -> Void) {
        if selected.isEmpty { open() } else if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    // A channel without a post yet reads "Channel", "Official COURA channel" or "Ephemeral room" (Android).
    private func channelPreview(_ c: ChannelRec) -> String {
        let p = c.lastPreview
        if !p.isEmpty { return p }
        if c.isRoom { return String(localized: "Ephemeral room", bundle: AppLanguage.bundle) }
        if isOfficialChannel(c.id) { return String(localized: "ctx.channel.official", bundle: AppLanguage.bundle) }
        return String(localized: "Channel", bundle: AppLanguage.bundle)
    }

    private func preview(_ g: GroupStore.Group) -> String {
        guard let m = g.messages.last(where: { $0.noPreview != true }) else { return "" }
        // A poll or a file shows as such (Android buildMessagePreview).
        if m.trace == true { return String(localized: "This message was deleted", bundle: AppLanguage.bundle) }
        let body = PollSpec.parse(json: m.poll).map { "📊 " + $0.question } ?? m.file.map { $0.preview } ?? m.text
        if m.senderId.isEmpty && !m.sent { return body }
        let c = chats.conversation(m.senderId)
        let who = m.sent ? String(localized: "You", bundle: AppLanguage.bundle) : ((c?.name).flatMap { $0 != m.senderId ? $0 : nil } ?? m.senderId)
        return String(format: String(localized: "ctx.preview.sender", bundle: AppLanguage.bundle), who, body)
    }

    var body: some View {
        // Pinned first, then the most recent (Android: pinned desc, then rawTs desc).
        let all: [Item] = (chats.conversations.filter { $0.inList }.map { Item.chat($0) } + groups.groups.map { Item.group($0) }
                              + channelStore.channels.map { Item.channel($0) })
            .filter { lock.isLocked($0.id) == lockedView }
            .sorted { a, b in
                let ta = max(a.ts, drafts.at(a.id) ?? 0), tb = max(b.ts, drafts.at(b.id) ?? 0)
                return a.pinned != b.pinned ? a.pinned : ta > tb
            }
        let groupCount = all.filter { if case .group = $0 { return true } else { return false } }.count
        let channelCount = all.filter { $0.isChannel && !$0.isRoom }.count
        let roomCount = all.filter(\.isRoom).count
        let shown = (filter == "groups" ? all.filter { if case .group = $0 { return true } else { return false } }
                     : filter == "channels" ? all.filter { $0.isChannel && !$0.isRoom }
                     : filter == "rooms" ? all.filter(\.isRoom) : all).filter(matches)
        content(all: all, shown: shown, groupCount: groupCount, channelCount: channelCount, roomCount: roomCount)
            .task(id: query) {
                // The secret code in the search opens the locked chats; nothing shows while it is typed.
                let q = query.trimmingCharacters(in: .whitespaces)
                guard !lockedView, q.count >= ChatLock.minCodeLength, lock.hasCode else { return }
                try? await Task.sleep(nanoseconds: 300_000_000)
                if Task.isCancelled { return }
                if await lock.matches(q) { onSecretCode() }
            }
    }

    @ViewBuilder
    private func content(all: [Item], shown: [Item], groupCount: Int, channelCount: Int = 0, roomCount: Int = 0) -> some View {
        VStack(spacing: 0) {
            // The chips only once there is a group, a channel or a room; a chosen chip stays even when
            // its list empties, so the screen does not jump back to "All" on its own (Android).
            if groupCount > 0 || channelCount > 0 || roomCount > 0 || filter != "all" {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        FilterChip(label: "ctx.chats.all", count: all.count, selected: filter == "all").onTapGesture { filter = "all" }
                        if groupCount > 0 || filter == "groups" {
                            FilterChip(label: "Groups", count: groupCount, selected: filter == "groups")
                                .onTapGesture { filter = "groups" }
                                .accessibilityIdentifier("chip-groups")
                        }
                        if channelCount > 0 || filter == "channels" {
                            FilterChip(label: "Channels", count: channelCount, selected: filter == "channels")
                                .onTapGesture { filter = "channels" }
                        }
                        if roomCount > 0 || filter == "rooms" {
                            FilterChip(label: "Rooms", count: roomCount, selected: filter == "rooms")
                                .onTapGesture { filter = "rooms" }
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 6)
                }
            }
            if shown.isEmpty && lockedView {
                // Android locked_chats_empty.
                Text("No locked chats.").font(roboto(14)).foregroundStyle(Palette.textMuted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if shown.isEmpty && filter != "all" {
                Text("No results").font(roboto(14)).foregroundStyle(Palette.textMuted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if shown.isEmpty {
                VStack(spacing: 0) {
                    // Same empty-state icon colour as the Calls and Contacts tabs (Android).
                    Image("ic_chats").renderingMode(.template)
                        .resizable().frame(width: 52, height: 52)
                        .foregroundStyle(scheme == .dark ? Color(hex: 0x4a5568) : Color(hex: 0xD1D5DB))
                    Text("No chats")
                        .font(roboto(18, .semibold)).foregroundStyle(Color(hex: 0x8b949e))
                        .padding(.top, 16)
                    Text("Tap + to start\na secure conversation")
                        .font(roboto(14)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center).lineSpacing(8)
                        .padding(.horizontal, 32)
                        .padding(.top, 8)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(shown) { item in
                            switch item {
                            case .chat(let c):
                                ConversationRow(conv: c, kind: c.lastKind, ts: c.listTs, muted: c.isMuted, pinned: c.isPinned, isSelected: selected.contains(c.id), selectionMode: !selected.isEmpty)
                                    .onTapGesture { tap(c.id) { onOpen(c.id) } }
                                    .onLongPressGesture(minimumDuration: 0.4) { toggle(c.id) }
                                    .accessibilityElement(children: .combine)
                                    .accessibilityAddTraits(.isButton)
                                    .accessibilityIdentifier("conv-\(c.id)")
                            case .group(let g):
                                ConversationRow(conv: .init(id: g.id, name: g.name, messages: [], unread: g.unread),
                                                isGroup: true, preview: preview(g), kind: g.messages.last(where: { $0.noPreview != true }).flatMap { previewKind(file: $0.file, poll: $0.poll, trace: $0.trace) },
                                                ts: g.listTs, muted: g.isMuted,
                                                pinned: g.isPinned, isSelected: selected.contains(g.id), selectionMode: !selected.isEmpty)
                                    .onTapGesture { tap(g.id) { onOpenGroup(g.id) } }
                                    .onLongPressGesture(minimumDuration: 0.4) { toggle(g.id) }
                                    .accessibilityElement(children: .combine)
                                    .accessibilityAddTraits(.isButton)
                                    .accessibilityIdentifier("group-\(g.name)")
                            case .channel(let ch):
                                ConversationRow(conv: .init(id: ch.id, name: ch.name, messages: [], unread: ch.unread + ChannelDms.unread(ch.id)),
                                                preview: channelPreview(ch), ts: ch.lastActivity * 1000, muted: ch.muted,
                                                pinned: ch.listPinned ?? false, isSelected: selected.contains(ch.id), selectionMode: !selected.isEmpty,
                                                unofficial: isCouraImitation(channelId: ch.id, name: ch.name), certified: isCertifiedChannel(ch.id), roomEndsAt: ch.endsAt,
                                                channel: ch)
                                    .onTapGesture { tap(ch.id) { onOpenChannel(ch.id) } }
                                    .onLongPressGesture(minimumDuration: 0.4) { toggle(ch.id) }
                                    .accessibilityIdentifier("channel-\(ch.name)")
                            }
                        }
                    }
                }
            }
        }
    }
}

struct FilterChip: View {
    let label: String
    let count: Int
    let selected: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        (Text(LocalizedStringKey(label)) + Text("  \(count)"))
            .font(roboto(13, .medium))
            .foregroundStyle(selected && scheme != .dark ? Palette.appAccent : Palette.textWhite)
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .fill(selected ? (scheme == .dark ? Palette.fabDarkNavy : Palette.appAccent.opacity(0.30)) : .clear)
            )
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(selected ? .clear : Palette.border, lineWidth: 1))
    }
}

struct ConversationRow: View {
    let conv: ChatStore.Conversation
    var isGroup = false
    var preview: String? = nil
    var kind: String? = nil
    var ts: Int64? = nil
    var muted = false
    var pinned = false
    var isSelected = false
    // Something is selected: a tap on the photo selects like the rest of the row.
    var selectionMode = false
    @ObservedObject private var drafts = Drafts.shared
    @ObservedObject private var mentionFlags = MentionFlags.shared
    // A channel whose name imitates COURA (not the official one).
    var unofficial = false
    // A certified channel: the blue badge after its name.
    var certified = false
    // An ephemeral room: when it ends (its time left shows next to the name).
    var roomEndsAt: Int64? = nil
    // A channel or a room: its own picture.
    var channel: ChannelRec? = nil
    @ObservedObject private var calls = GroupCallEngine.shared
    @State private var fullPhoto: UIImage?
    // Settings → Chats → "Show message previews": off, the row keeps only the name and time.
    @AppStorage("coura.pref.chatPreviews") private var showPreviews = true

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            ZStack(alignment: .bottomTrailing) {
                avatar
                // Selected: a blue check on the avatar.
                if isSelected {
                    Image(systemName: "checkmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 18, height: 18).background(Circle().fill(Palette.accentBlue))
                }
            }
            .frame(width: 52, height: 52)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(conv.shownName)
                        .font(roboto(17, .bold))
                        .foregroundStyle(Palette.textWhite)
                        .lineLimit(1)
                    if certified { OfficialBadge(size: 17).padding(.leading, 1) }
                    else if unofficial { UnofficialLabel(text: "Unofficial", size: 11).padding(.leading, 2) }
                    if muted {
                        Image("ic_bell_off").renderingMode(.template).resizable().frame(width: 14, height: 14)
                            .foregroundStyle(Palette.textMuted)
                    }
                    if let end = roomEndsAt, end > 0 {
                        TimelineView(.periodic(from: .now, by: 60)) { ctx in
                            HStack(spacing: 2) {
                                Image(systemName: "timer").font(.system(size: 12)).foregroundStyle(Palette.textMuted)
                                Text(roomTimeLeft(end, now: ctx.date)).font(roboto(12)).foregroundStyle(Palette.textMuted).lineLimit(1)
                            }
                        }
                        .padding(.leading, 2).fixedSize()
                    }
                    if pinned {
                        Image("coura_pin").renderingMode(.template).resizable().frame(width: 14, height: 14)
                            .foregroundStyle(Palette.textMuted)
                    }
                }
                // A group call going on that I am not in: the green badge, as in the group (Android).
                if isGroup && calls.activeCalls[conv.id] != nil && calls.roomId != conv.id {
                    HStack(spacing: 4) {
                        Image("ic_calls").renderingMode(.template).resizable().frame(width: 12, height: 12)
                        Text("Call in progress").font(roboto(12, .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color(hex: 0x00a884)))
                } else if showPreviews {
                    // Only the "Draft:" prefix in blue, not the draft itself.
                    let d = drafts.text(conv.id)
                    if !d.isEmpty {
                        (Text("Draft:").foregroundColor(Palette.accentBlue) + Text(" " + d.replacingOccurrences(of: "\n", with: " ")).foregroundColor(Palette.textWhite.opacity(0.65)))
                            .font(roboto(14)).lineLimit(1)
                    } else {
                        HStack(spacing: 4) {
                            // The type's icon, grey as the text (a poll's 📊 too).
                            if let icon = kindIcon {
                                Image(systemName: icon).font(.system(size: kind == "poll" ? 15 : 12))
                                    .foregroundStyle(Palette.textWhite.opacity(0.65))
                            }
                            pinAwareText(shownPreview, size: 13)
                                .font(roboto(14))
                                .foregroundStyle(Palette.textWhite.opacity(0.65))
                                .lineLimit(1)
                        }
                    }
                }
            }
            .padding(.leading, 14)
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                Text(formatTimestamp(max(ts ?? conv.lastTs, drafts.at(conv.id) ?? 0)))
                    .font(roboto(12))
                    .foregroundStyle(conv.unread > 0 ? Palette.accentBlue : Palette.textMuted)
                if mentionFlags.groups.contains(conv.id) || conv.unread > 0 {
                HStack(spacing: 4) {
                if mentionFlags.groups.contains(conv.id) {
                    Text("@").font(roboto(12, .bold)).foregroundStyle(.white)
                        .frame(width: 20, height: 20).background(Circle().fill(Palette.accentBlue))
                }
                if conv.unread > 0 {
                    Text("\(conv.unread)")
                        .font(roboto(11, .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Palette.accentBlue))
                }
                }
                }
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
        .background(isSelected ? Palette.accentBlue.opacity(0.2) : .clear)
        .contentShape(Rectangle())
        .fullScreenCover(isPresented: Binding(get: { fullPhoto != nil }, set: { if !$0 { fullPhoto = nil } })) {
            if let img = fullPhoto { ProfilePhotoFullscreen(image: img, onDismiss: { fullPhoto = nil }) }
        }
    }

    private var photo: UIImage? { channel != nil ? ChannelPictures.image(channel) : ProfilePhotos.shared.image(conv.id) }

    // A tap on a photo shows it full screen (Android onPhotoClick); without a photo, or while
    // selecting, the tap is the row's.
    @ViewBuilder private var avatar: some View {
        Group {
            if let channel { ChannelAvatarView(channel: channel, name: conv.name, size: 52) }
            else { ProfileAvatar(id: conv.id, name: conv.name, size: 52, fontSize: 18, isGroup: isGroup) }
        }
        .overlay { if !selectionMode, let p = photo { Color.clear.contentShape(Circle()).onTapGesture { fullPhoto = p } } }
    }

    private var kindIcon: String? {
        guard drafts.text(conv.id).isEmpty else { return nil }
        switch kind {
        case "audio": return "mic.fill"
        case "image": return "photo.fill"
        case "video": return "video.fill"
        case "audiofile": return "headphones"
        case "file": return "doc.text.fill"
        case "poll": return "chart.bar.fill"
        default: return nil
        }
    }

    // A poll's "📊 " gives way to its icon.
    private var shownPreview: String {
        let p = preview ?? conv.lastText
        return kind == "poll" && p.hasPrefix("📊 ") ? String(p.dropFirst(3)) : p
    }
}

struct FabButton: View {
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Button(action: action) {
            Image("ic_fab_chat").resizable().frame(width: 26, height: 26)
                .frame(width: 56, height: 56)
                .background(RoundedRectangle(cornerRadius: 16).fill(scheme == .dark ? Palette.fabDarkNavy : Palette.appAccent))
                .shadow(color: .black.opacity(scheme == .dark ? 0 : 0.25), radius: 6, y: 3)
        }
        .accessibilityIdentifier("newConversation")
    }
}

struct BottomNav: View {
    let active: String
    var unread: Int = 0
    var missed: Int = 0
    let onTab: (String) -> Void
    @Environment(\.colorScheme) private var scheme
    @AppStorage(DisplayMode.key) private var compact = false

    private let tabs: [(id: String, label: String)] = [
        ("chats", "Chats"), ("calls", "Calls"), ("contacts", "Contacts"), ("coura", "Files"),
    ]

    var body: some View {
        let isDark = scheme == .dark
        HStack(spacing: 0) {
            ForEach(tabs, id: \.id) { t in
                let isActive = active == t.id
                let tint = isActive && !isDark ? Palette.appAccent : Palette.textWhite
                VStack(spacing: 3) {
                    ZStack(alignment: .topTrailing) {
                        TabIcon(tab: t.id, tint: tint)
                            .padding(.horizontal, 16).padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 20)
                                .fill(isActive ? (isDark ? Palette.fabDarkNavy : Palette.appAccent.opacity(0.30)) : .clear))
                        let count = t.id == "chats" ? unread : t.id == "calls" ? missed : 0
                        if count > 0 {
                            Text(count > 99 ? "99+" : "\(count)")
                                .font(roboto(10, .bold)).foregroundStyle(.white)
                                .padding(.horizontal, count > 9 ? 4 : 5).padding(.vertical, 1)
                                .background(Capsule().fill(t.id == "calls" ? Color(hex: 0xef4444) : Palette.accentBlue))
                                .offset(x: 6, y: -4)
                        }
                    }
                    // Compact display mode: the icons only.
                    if !compact {
                        Text(LocalizedStringKey(t.label))
                            .font(roboto(13, .medium))
                            .foregroundStyle(tint)
                    }
                }
                .padding(.vertical, compact ? 4 : 5)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { onTab(t.id) }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("tab-" + t.id)
            }
        }
        .padding(.vertical, 6).padding(.horizontal, 4)
        .background(RoundedRectangle(cornerRadius: 20).fill(isDark ? Palette.bgDark2 : Palette.bgDark))
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        .padding(.horizontal, 12).padding(.bottom, 10)
    }
}

struct TabIcon: View {
    let tab: String
    let tint: Color
    var body: some View {
        if tab == "coura" {
            // Folder with a ".coura" label, as Android's TabSvgIcon.
            ZStack(alignment: .bottom) {
                Image("ic_files").renderingMode(.template).resizable()
                    .frame(width: 28, height: 28).foregroundStyle(tint)
                Text(".coura")
                    .font(roboto(5, .heavy))
                    .foregroundStyle(Palette.bgDark2)
                    .padding(.horizontal, 2).padding(.vertical, 0.5)
                    .background(RoundedRectangle(cornerRadius: 2).fill(Palette.textWhite))
                    .offset(y: 2)
            }
            .frame(width: 24, height: 24)
        } else {
            Image(tab == "calls" ? "ic_calls" : tab == "contacts" ? "ic_contacts" : "ic_chats")
                .renderingMode(.template).resizable()
                .frame(width: 24, height: 24).foregroundStyle(tint)
        }
    }
}

// The search pill of Android (SearchBarPill): a rounded field under the header, the search icon in
// blue-grey, 13 pt text.
struct SearchPill: View {
    @Binding var text: String
    var placeholder: LocalizedStringKey = "Search…"
    @FocusState private var focused: Bool
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 15)).foregroundStyle(Color(hex: 0x6b8aaa))
            TextField("", text: $text, prompt: Text(placeholder).foregroundColor(Palette.textMuted.opacity(0.6)))
                .font(roboto(13)).foregroundStyle(Palette.textWhite).tint(Palette.textWhite).focused($focused)
                .accessibilityIdentifier("searchField")
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 22).fill(scheme == .dark ? Palette.surfaceBg2 : Palette.surfaceBg))
        .padding(.horizontal, 14).padding(.vertical, 8)
        .onAppear { focused = true }
    }
}
