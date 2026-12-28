import SwiftUI

// Blocked contacts, as Android's blocked_contacts table: kept apart from the contacts, so a block
// survives deleting the contact or the conversation. Everything from a blocked ID is ignored by the
// inbox before any routing (CouraInitializer).
@MainActor
final class BlockList: ObservableObject {
    // This account's own (AccountSpace).
    static var shared: BlockList { AccountSpace.current.object(BlockList.self) { BlockList() } }
    let space = AccountSpace.current
    // id → the name it had when blocked.
    @Published private(set) var contacts: [String: String] = [:]
    private let url: URL

    private init() {
        let dir = AccountSpace.current.dir
        url = dir.appendingPathComponent("blocked.json")
        if let data = try? Data(contentsOf: url), let s = try? JSONDecoder().decode([String: String].self, from: data) { contacts = s }
    }

    func isBlocked(_ id: String) -> Bool { contacts[id] != nil }
    func block(_ id: String, name: String) { contacts[id] = name; save() }
    func unblock(_ id: String) { contacts.removeValue(forKey: id); save() }
    // A backup's list added (the list only grows).
    func merge(_ other: [String: String]) { for (k, v) in other where contacts[k] == nil { contacts[k] = v }; save() }
    func eraseAll() { contacts = [:]; try? FileManager.default.removeItem(at: url) }

    private func save() {
        guard let data = try? JSONEncoder().encode(contacts) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

// "Block X?" / "Unblock X?", as Android's ContactInfoScreen dialog: title, note, Cancel and the
// red action.
struct BlockDialog: View {
    let peerId: String
    let name: String
    let onClose: () -> Void
    @ObservedObject private var list = BlockList.shared
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let blocked = list.isBlocked(peerId)
        let secondary = scheme == .dark ? Color.white.opacity(0.08) : Color(hex: 0xF1F3F6)
        ZStack {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture(perform: onClose)
            VStack(spacing: 0) {
                (blocked ? Text("Unblock \(name)?") : Text("Block \(name)?")).font(roboto(15, .semibold)).foregroundStyle(Palette.textWhite)
                    .multilineTextAlignment(.center).padding(.bottom, 6)
                (blocked ? Text("You'll receive their messages again.") : Text("You'll no longer receive their messages, calls or profile updates."))
                    .font(roboto(12)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center).padding(.bottom, 20)
                HStack(spacing: 8) {
                    Button(action: onClose) {
                        Text("Cancel").font(roboto(13)).foregroundStyle(Palette.textMuted)
                            .frame(maxWidth: .infinity).frame(height: 40)
                            .background(RoundedRectangle(cornerRadius: 12).fill(secondary))
                    }
                    Button {
                        if blocked { list.unblock(peerId) } else { list.block(peerId, name: name) }
                        onClose()
                    } label: {
                        (blocked ? Text("Unblock") : Text("Block")).font(roboto(13, .semibold)).foregroundStyle(Color(hex: 0xff5555))
                            .frame(maxWidth: .infinity).frame(height: 40)
                            .background(RoundedRectangle(cornerRadius: 12).fill(secondary))
                    }
                    .accessibilityIdentifier("blockConfirm")
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 18).fill(Palette.dialogBg))
            .padding(.horizontal, 24)
        }
    }
}

// Settings → Privacy → Blocked contacts (Android BlockedContactsScreen).
struct BlockedContactsView: View {
    @ObservedObject private var list = BlockList.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                Text("Blocked contacts").font(roboto(18, .bold)).foregroundStyle(Palette.textWhite)
                Spacer()
            }
            .padding(.horizontal, 8).padding(.vertical, 12)
            .background(Palette.bgDark2)
            if scheme != .dark { Rectangle().fill(Palette.border.opacity(0.3)).frame(height: 1) }
            if list.contacts.isEmpty {
                VStack(spacing: 12) {
                    Image("mi_block").renderingMode(.template).resizable().frame(width: 48, height: 48).foregroundStyle(Palette.textMuted)
                    Text("No blocked contacts").font(roboto(15)).foregroundStyle(Palette.settingsSubText)
                }
                .padding(32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(list.contacts.sorted { $0.key < $1.key }, id: \.key) { id, stored in
                            let name = stored.isEmpty ? id : stored
                            HStack(spacing: 0) {
                                ProfileAvatar(id: id, name: name, size: 44, fontSize: 15)
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(name).font(roboto(15, .medium)).foregroundStyle(Palette.textWhite)
                                    Text(id).font(mono(13)).foregroundStyle(Palette.textMuted)
                                }
                                .padding(.leading, 14)
                                Spacer()
                                Button { list.unblock(id) } label: {
                                    Text("Unblock").font(roboto(13, .semibold)).foregroundStyle(Palette.accentBlue)
                                        .padding(.horizontal, 12).frame(height: 40)
                                }
                            }
                            .padding(.horizontal, 20).padding(.vertical, 12)
                        }
                    }
                }
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }
}
