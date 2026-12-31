import SwiftUI

// The selection bar Android shows in place of a header while items are selected (long press): a
// back arrow that clears the selection, the count, then the actions, on the surface color.
struct SelectionHeader<Actions: View>: View {
    let count: Int
    let onClose: () -> Void
    @ViewBuilder let actions: Actions
    var body: some View {
        HStack(spacing: 0) {
            Button(action: onClose) {
                Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
            }
            .accessibilityIdentifier("sel-close")
            Text("\(count)").font(roboto(18, .semibold)).foregroundStyle(Palette.textWhite)
                .padding(.leading, 4)
                .accessibilityIdentifier("sel-count")
            Spacer()
            actions
        }
        .padding(.horizontal, 4).padding(.vertical, 6)
        .background(Palette.surfaceBg)
    }
}

// Material's 48 pt icon button with a 24 pt template icon from the assets.
struct BarIcon: View {
    let asset: String
    var id: String = ""
    var tint: Color = Palette.textWhite
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(asset).renderingMode(.template).resizable().frame(width: 24, height: 24)
                .foregroundStyle(tint).frame(width: 48, height: 48)
        }
        .accessibilityIdentifier(id)
    }
}

// Android's delete confirmation (MainActivity showConvDeleteDialog / showCallDeleteDialog): a
// centered title, an optional explanation, then Cancel and the red action side by side.
struct DeleteConfirmDialog: View {
    let title: LocalizedStringKey
    var message: LocalizedStringKey? = nil
    var confirmLabel: LocalizedStringKey = "Delete"
    let onCancel: () -> Void
    let onConfirm: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let secondary = scheme == .dark ? Color.white.opacity(0.08) : Color(hex: 0xF1F3F6)
        ZStack {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture(perform: onCancel)
            VStack(spacing: 0) {
                Text(title).font(roboto(15, .semibold)).foregroundStyle(Palette.textWhite)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, message == nil ? 20 : 8)
                if let message {
                    Text(message).font(roboto(13)).foregroundStyle(Palette.textMuted)
                        .multilineTextAlignment(.center).padding(.bottom, 20)
                }
                HStack(spacing: 8) {
                    Button(action: onCancel) {
                        Text("Cancel").font(roboto(13)).foregroundStyle(Palette.textMuted)
                            .frame(maxWidth: .infinity).frame(height: 40)
                            .background(RoundedRectangle(cornerRadius: 12).fill(secondary))
                    }
                    .accessibilityIdentifier("deleteCancel")
                    Button(action: onConfirm) {
                        Text(confirmLabel).font(roboto(13, .semibold)).foregroundStyle(Color(hex: 0xff5555))
                            .frame(maxWidth: .infinity).frame(height: 40)
                            .background(RoundedRectangle(cornerRadius: 12).fill(secondary))
                    }
                    .accessibilityIdentifier("deleteConfirm")
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 18).fill(Palette.dialogBg))
            .padding(.horizontal, 24)
        }
    }
}

// A Material dropdown under the top-right corner (the ⋮ menus).
struct DropdownMenuView: View {
    let items: [(id: String, label: String)]
    var top: CGFloat = 56
    var corner: CGFloat = 4
    // Items drawn in red (Leave…).
    var danger: Set<String> = []
    let onClose: () -> Void
    let onSelect: (String) -> Void
    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.clear.contentShape(Rectangle()).onTapGesture(perform: onClose)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(items, id: \.id) { item in
                    Button { onSelect(item.id) } label: {
                        Text(LocalizedStringKey(item.label)).font(roboto(15)).foregroundStyle(danger.contains(item.id) ? Color(hex: 0xff5555) : Palette.textWhite)
                            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading).padding(.horizontal, 12)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("menu-" + item.id)
                }
            }
            .padding(.vertical, 8)
            .fixedSize()
            .background(RoundedRectangle(cornerRadius: corner).fill(Palette.dialogBg)
                .shadow(color: .black.opacity(0.2), radius: corner > 4 ? 8 : 4, y: 2))
            .padding(.top, top).padding(.trailing, 8)
        }
    }
}

// "Locked chats", as Android's LockedChatsScreen: opened by the secret code typed in the search.
// The ⋮ menu changes the code; a selection unlocks.
struct LockedChatsView: View {
    let onOpen: (String) -> Void
    let onOpenGroup: (String) -> Void
    var onOpenChannel: (String) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<String> = []
    @State private var menu = false
    @State private var changeCode = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { if selected.isEmpty { dismiss() } else { selected = [] } } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                if selected.isEmpty {
                    Text("Locked chats").font(roboto(18, .semibold)).foregroundStyle(Palette.textWhite).padding(.leading, 4)
                    Spacer()
                    Button { menu = true } label: {
                        Image(systemName: "ellipsis").font(roboto(20, .medium)).rotationEffect(.degrees(90))
                            .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                    }
                    .accessibilityIdentifier("lockedMenu")
                } else {
                    Text("\(selected.count)").font(roboto(18, .semibold)).foregroundStyle(Palette.textWhite).padding(.leading, 4)
                    Spacer()
                    BarIcon(asset: "mo_lock_open", id: "sel-unlock") {
                        ChatLock.shared.setLocked(Array(selected), false)
                        selected = []
                        Toast.shared.show("Unlocked")
                    }
                }
            }
            .padding(.horizontal, 4).padding(.vertical, 6)
            .background(selected.isEmpty ? Palette.bgDark2 : Palette.surfaceBg)
            ConversationList(onOpen: onOpen, onOpenGroup: onOpenGroup, onOpenChannel: onOpenChannel, selected: $selected, lockedView: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .overlay {
            if menu {
                DropdownMenuView(items: [("change", "Change the secret code")], onClose: { menu = false }) { _ in
                    menu = false; changeCode = true
                }
            }
            if changeCode { ChatLockCodeDialog(onDismiss: { changeCode = false }) }
        }
        .toolbar(.hidden, for: .navigationBar)
    }
}

// "Clear the chat?" of a group (Android GroupChatScreen): its administrator clears it for everyone
// or for themselves; a member only for themselves, after a warning.
struct GroupClearDialog: View {
    let amIAdmin: Bool
    let onForEveryone: () -> Void
    let onForMe: () -> Void
    let onCancel: () -> Void
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let secondary = scheme == .dark ? Color.white.opacity(0.08) : Color(hex: 0xF1F3F6)
        ZStack {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture(perform: onCancel)
            VStack(spacing: 0) {
                Text("Clear the chat?").font(roboto(15, .semibold)).foregroundStyle(Palette.textWhite).padding(.bottom, 20)
                if amIAdmin {
                    VStack(spacing: 8) {
                        Button(action: onForEveryone) {
                            Text("Clear for everyone").font(roboto(13, .semibold)).foregroundStyle(Palette.textWhite)
                                .frame(maxWidth: .infinity).frame(height: 40).background(RoundedRectangle(cornerRadius: 12).fill(secondary))
                        }
                        Button(action: onForMe) {
                            Text("Clear for me").font(roboto(13)).foregroundStyle(Palette.textWhite)
                                .frame(maxWidth: .infinity).frame(height: 40).background(RoundedRectangle(cornerRadius: 12).fill(secondary))
                        }
                        .accessibilityIdentifier("clearForMe")
                        Button(action: onCancel) {
                            Text("Cancel").font(roboto(13)).foregroundStyle(Palette.textMuted).frame(maxWidth: .infinity).frame(height: 40)
                        }
                    }
                } else {
                    Text("Clear the whole chat? This cannot be undone.").font(roboto(12)).foregroundStyle(Palette.textMuted)
                        .multilineTextAlignment(.center).padding(.bottom, 20)
                    HStack(spacing: 8) {
                        Button(action: onCancel) {
                            Text("Cancel").font(roboto(13)).foregroundStyle(Palette.textMuted)
                                .frame(maxWidth: .infinity).frame(height: 40).background(RoundedRectangle(cornerRadius: 12).fill(secondary))
                        }
                        Button(action: onForMe) {
                            Text("Clear").font(roboto(13, .semibold)).foregroundStyle(Color(hex: 0xff5555))
                                .frame(maxWidth: .infinity).frame(height: 40).background(RoundedRectangle(cornerRadius: 12).fill(secondary))
                        }
                        .accessibilityIdentifier("clearForMe")
                    }
                    .padding(.bottom, 12)
                }
            }
            .padding(.horizontal, 24).padding(.top, 24).padding(.bottom, 12)
            .background(RoundedRectangle(cornerRadius: 18).fill(Palette.dialogBg))
            .padding(.horizontal, 24)
        }
    }
}

// Which actions the message selection bar offers (Android SelectionBar): Copy for texts only, Save
// for files only, Forward and Share never for a voice message or a poll, none of them for a
// view-once; Pin for one message or a whole album (through its first item).
enum SelectionRules {
    struct Item { let text: String; let file: Attachment?; let poll: String?; let gridId: String?; let gridIndex: Int }
    static func copy(_ l: [Item]) -> Bool {
        !l.isEmpty && !l.contains { $0.file?.viewOnce == true || PollSpec.parse(json: $0.poll) != nil }
            && l.allSatisfy { $0.file == nil && !$0.text.isEmpty }
    }
    static func save(_ l: [Item]) -> Bool {
        !l.isEmpty && !l.contains { $0.file?.viewOnce == true } && l.allSatisfy { $0.file != nil && $0.file?.isVoice != true }
    }
    static func forward(_ l: [Item]) -> Bool {
        !l.contains { $0.file?.viewOnce == true || PollSpec.parse(json: $0.poll) != nil || $0.file?.isVoice == true }
            && l.contains { $0.file != nil || !$0.text.isEmpty }
    }
    static func pinTarget(_ l: [Item]) -> Int? {
        if l.count == 1 { return 0 }
        guard l.count > 1, let g = l.first?.gridId, l.allSatisfy({ $0.gridId == g }) else { return nil }
        return l.indices.min { l[$0].gridIndex < l[$1].gridIndex }
    }
}

// "Clear content" of a channel or room (Android): its creator chooses for everyone or for itself; a
// reader confirms clearing this device.
struct ChannelClearDialog: View {
    let channelId: String
    let creator: Bool
    let onClose: () -> Void
    @Environment(\.colorScheme) private var scheme

    static func clearHere(_ channelId: String) {
        let store = ChannelStore.shared
        if var ch = store.channel(channelId) { ch.posts = []; ch.unread = 0; ch.clearedBefore = ChannelEngine.now(); store.upsert(ch) }
        ChannelSocialStore.shared.forget(channelId)
    }

    var body: some View {
        if creator {
            let fill = scheme == .dark ? Color.white.opacity(0.08) : Color(hex: 0xF1F3F6)
            ZStack {
                Color.black.opacity(0.5).ignoresSafeArea().onTapGesture(perform: onClose)
                VStack(spacing: 8) {
                    Text("Clear content").font(roboto(15, .semibold)).foregroundStyle(Palette.textWhite).padding(.bottom, 12)
                    Button {
                        onClose()
                        // Detached: one delete per post, it must not stop when the screen closes.
                        let id = channelId
                        Task.detached { await ChannelCreator.deleteAllPosts(id) }
                    } label: {
                        Text("Clear for everyone").font(roboto(13, .semibold)).foregroundStyle(Palette.textWhite)
                            .frame(maxWidth: .infinity).frame(height: 40).background(RoundedRectangle(cornerRadius: 12).fill(fill))
                    }
                    .accessibilityIdentifier("clearForEveryone")
                    Button { Self.clearHere(channelId); onClose() } label: {
                        Text("Clear for me").font(roboto(13)).foregroundStyle(Palette.textWhite)
                            .frame(maxWidth: .infinity).frame(height: 40).background(RoundedRectangle(cornerRadius: 12).fill(fill))
                    }
                    .accessibilityIdentifier("clearForMe")
                    Button(action: onClose) {
                        Text("Cancel").font(roboto(13)).foregroundStyle(Palette.textMuted).frame(maxWidth: .infinity).frame(height: 40)
                    }
                }
                .padding(.horizontal, 24).padding(.top, 24).padding(.bottom, 12)
                .background(RoundedRectangle(cornerRadius: 18).fill(Palette.dialogBg))
                .padding(.horizontal, 24)
            }
        } else {
            DeleteConfirmDialog(title: "Clear content", message: "Posts will be cleared from this device. New posts will keep arriving.",
                                confirmLabel: "Confirm", onCancel: onClose) {
                Self.clearHere(channelId); onClose()
            }
        }
    }
}
