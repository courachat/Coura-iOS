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
    @State private var showMenu = false
    @State private var showAddContact = false
    @State private var searching = false
    @State private var query = ""
    // Screens on top of the main one, as Android's navigation back stack.
    enum Route: Hashable { case chat(String), newConversation, profile, settings, appearance, notifications, privacy, chatSettings, network, invite, help, contactInfo(String), group(String), newGroup, groupInfo(String), encryptFile, decryptFile }
    @State private var path: [Route] = []

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                AppHeader(showSearch: tab != "coura", onSearch: { searching.toggle(); if !searching { query = "" } }, onMenu: { showMenu = true })
                if searching && tab == "chats" { SearchPill(text: $query) }
                ZStack(alignment: .bottomTrailing) {
                    switch tab {
                    case "calls": CallsTab()
                    case "contacts": ContactsTab(onOpen: { path.append(.chat($0)) }, onAdd: { showAddContact = true })
                    case "coura": FilesTab(onOpen: { path.append($0 == "encrypt" ? .encryptFile : .decryptFile) })
                    default:
                        ConversationList(onOpen: { path.append(.chat($0)) }, onOpenGroup: { path.append(.group($0)) }, query: query)
                        // FAB: dark navy in dark mode, accent blue with a light shadow in light mode.
                        FabButton { path.append(.newConversation) }
                            .padding(16)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                BottomNav(active: tab, unread: chats.conversations.filter { $0.unread > 0 }.count + groups.groups.filter { $0.unread > 0 }.count) { tab = $0 }
            }
            .background(Palette.bgDark.ignoresSafeArea())
            // The keyboard covers the bottom bar, as on Android, instead of pushing it up.
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .overlay {
                if showMenu {
                    OverflowMenu(tab: tab, onClose: { showMenu = false }, onSelect: menuAction)
                }
                if showAddContact { ContactDialog(onClose: { showAddContact = false }) }
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .chat(let id): ChatView(peerId: id, onContactInfo: { path.append(.contactInfo(id)) })
                // Deleting the conversation goes back to the list.
                case .contactInfo(let id): ContactInfoView(peerId: id, onDeleted: { path = [] })
                // The chat replaces "New conversation", as on Android: back goes to the list.
                case .newConversation: NewConversationView(onOpen: { id in path = [.chat(id)] }, onNewGroup: { path = [.newGroup] })
                case .group(let id): GroupChatView(groupId: id, onInfo: { path.append(.groupInfo(id)) })
                // Leaving the group goes back to the list.
                case .encryptFile: EncryptFileView()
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
                    // Android asks for the security code first; with none set, it says where to set one.
                    case "recovery":
                        Toast.shared.show("⚠ First set a code in Privacy → App lock")
                        path.append(.privacy)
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
                }
            }
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    private func menuAction(_ id: String) {
        switch id {
        case "profile": path.append(.profile)
        case "settings": path.append(.settings)
        case "new_group": path.append(.newGroup)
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
    @EnvironmentObject var account: Account
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 0) {
            Text("COURA")
                .font(roboto(23, .heavy))
                .foregroundStyle(scheme == .dark ? Palette.textWhite : Palette.appAccent)
                .padding(.leading, 5)
            Spacer()
            if showSearch { IconButton(systemName: "magnifyingglass", action: onSearch).accessibilityIdentifier("search") }
            // My avatar in normal display mode: initials in a thin ring, same weight as the icons.
            ZStack {
                Circle().stroke(Palette.textWhite.opacity(0.55), lineWidth: 1.5)
                Text(profileInitials(name: account.displayName, id: account.couraId ?? ""))
                    .font(roboto(28 / 2.4, .bold))
                    .foregroundStyle(Palette.textWhite)
            }
            .frame(width: 28, height: 28)
            .frame(width: 48, height: 48)
            IconButton(systemName: "ellipsis", action: onMenu)
                .rotationEffect(.degrees(90))
                .accessibilityIdentifier("menu")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Palette.bgDark)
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
    let onOpen: (String) -> Void
    var onOpenGroup: (String) -> Void = { _ in }
    var query = ""
    @State private var filter = "all"

    // Search, as Android's list does: the name, the ID, or the last message shown in the row.
    private func matches(_ item: Item) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return true }
        switch item {
        case .chat(let c):
            return c.name.localizedCaseInsensitiveContains(q) || c.id.localizedCaseInsensitiveContains(q)
                || c.lastText.localizedCaseInsensitiveContains(q)
        case .group(let g):
            return g.name.localizedCaseInsensitiveContains(q) || preview(g).localizedCaseInsensitiveContains(q)
        }
    }

    private enum Item: Identifiable {
        case chat(ChatStore.Conversation), group(GroupStore.Group)
        var id: String { switch self { case .chat(let c): return c.id; case .group(let g): return g.id } }
        var ts: Int64 { switch self { case .chat(let c): return c.lastTs; case .group(let g): return g.lastTs } }
    }

    private func preview(_ g: GroupStore.Group) -> String {
        guard let m = g.messages.last else { return "" }
        if m.sent { return "You: " + m.text }
        if m.senderId.isEmpty { return m.text }
        let c = chats.conversation(m.senderId)
        return ((c?.name).flatMap { $0 != m.senderId ? $0 : nil } ?? m.senderId) + ": " + m.text
    }

    var body: some View {
        let all: [Item] = (chats.conversations.filter { $0.inList }.map { Item.chat($0) } + groups.groups.map { Item.group($0) }).sorted { $0.ts > $1.ts }
        let shown = (filter == "groups" ? all.filter { if case .group = $0 { return true } else { return false } } : all).filter(matches)
        if all.isEmpty {
            VStack(spacing: 0) {
                Image("ic_chats").renderingMode(.template)
                    .resizable().frame(width: 52, height: 52)
                    .foregroundStyle(Color(hex: 0xD1D5DB))
                Text("No conversations yet")
                    .font(roboto(18, .semibold)).foregroundStyle(Color(hex: 0x8b949e))
                    .padding(.top, 16)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                // The chips only once there is something to sort: a group (Android hides the row otherwise).
                if !groups.groups.isEmpty {
                    HStack(spacing: 8) {
                        FilterChip(label: "All", count: all.count, selected: filter == "all").onTapGesture { filter = "all" }
                        FilterChip(label: "Groups", count: groups.groups.count, selected: filter == "groups")
                            .onTapGesture { filter = "groups" }
                            .accessibilityIdentifier("chip-groups")
                        Spacer()
                    }
                    .padding(.horizontal, 16).padding(.vertical, 6)
                }
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(shown) { item in
                            switch item {
                            case .chat(let c):
                                Button { onOpen(c.id) } label: { ConversationRow(conv: c, muted: c.isMuted) }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("conv-\(c.id)")
                            case .group(let g):
                                Button { onOpenGroup(g.id) } label: {
                                    ConversationRow(conv: .init(id: g.id, name: g.name, messages: [], unread: g.unread),
                                                    isGroup: true, preview: preview(g), ts: g.lastTs, muted: g.isMuted)
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("group-\(g.name)")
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
    var ts: Int64? = nil
    var muted = false
    // Settings → Chats → "Show message previews": off, the row keeps only the name and time.
    @AppStorage("coura.pref.chatPreviews") private var showPreviews = true

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            ProfileAvatar(id: conv.id, name: conv.name, size: 52, fontSize: 18, isGroup: isGroup)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(conv.name)
                        .font(roboto(17, .bold))
                        .foregroundStyle(Palette.textWhite)
                        .lineLimit(1)
                    if muted {
                        Image("ic_bell_off").renderingMode(.template).resizable().frame(width: 14, height: 14)
                            .foregroundStyle(Palette.textMuted)
                    }
                }
                if showPreviews {
                    Text(preview ?? conv.lastText)
                        .font(roboto(14))
                        .foregroundStyle(Palette.textWhite.opacity(0.65))
                        .lineLimit(1)
                }
            }
            .padding(.leading, 14)
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                Text(formatTimestamp(ts ?? conv.lastTs))
                    .font(roboto(12))
                    .foregroundStyle(conv.unread > 0 ? Palette.accentBlue : Palette.textMuted)
                if conv.unread > 0 {
                    Text("\(conv.unread)")
                        .font(roboto(11, .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Palette.accentBlue))
                }
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
        .contentShape(Rectangle())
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
    let onTab: (String) -> Void
    @Environment(\.colorScheme) private var scheme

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
                        if t.id == "chats" && unread > 0 {
                            Text(unread > 99 ? "99+" : "\(unread)")
                                .font(roboto(10, .bold)).foregroundStyle(.white)
                                .padding(.horizontal, unread > 9 ? 4 : 5).padding(.vertical, 1)
                                .background(Capsule().fill(Palette.accentBlue))
                                .offset(x: 6, y: -4)
                        }
                    }
                    Text(LocalizedStringKey(t.label))
                        .font(roboto(13, .medium))
                        .foregroundStyle(tint)
                }
                .padding(.vertical, 5)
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
    @FocusState private var focused: Bool
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 14)).foregroundStyle(Color(hex: 0x6b8aaa))
            TextField("", text: $text, prompt: Text("Search…").foregroundColor(Palette.textMuted.opacity(0.6)))
                .font(roboto(13)).foregroundStyle(Palette.textWhite).focused($focused)
                .accessibilityIdentifier("searchField")
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 22).fill(scheme == .dark ? Palette.surfaceBg2 : Palette.surfaceBg))
        .padding(.horizontal, 14).padding(.vertical, 8)
        .onAppear { focused = true }
    }
}
