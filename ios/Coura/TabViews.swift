import SwiftUI

// The Calls, Contacts and Files tabs, as on Android (CallsScreen.kt, ContactsScreen.kt,
// FilesScreen.kt): same rows, empty states, cards and floating buttons. Their actions come with the
// features themselves (calls, contacts, .coura files).

struct ContactsTab: View {
    @EnvironmentObject var chats: ChatStore
    @ObservedObject var lock = ChatLock.shared
    // A tap opens the contact's info (Android onContactClick).
    let onOpen: (String) -> Void
    var onAdd: () -> Void = {}
    @Binding var selected: Set<String>
    var query = ""

    var body: some View {
        // Saved contacts: the ones given a nickname. A locked chat's contact is hidden too.
        let q = query.trimmingCharacters(in: .whitespaces)
        let contacts = chats.conversations
            // Link contacts too, named or not (Android ContactRow.Link).
            .filter { (LinkEngine.isLink($0.id) ? LinkEngine.shared.isConfirmedContact($0.id) : $0.name != $0.id) && !lock.isLocked($0.id) }
            .filter { q.isEmpty || $0.shownName.localizedCaseInsensitiveContains(q) || (!LinkEngine.isLink($0.id) && $0.id.localizedCaseInsensitiveContains(q)) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        ZStack(alignment: .bottomTrailing) {
            if contacts.isEmpty {
                EmptyState(asset: "ic_contacts", title: "No contacts", message: "Tap + to add\na secure contact")
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(contacts) { c in
                            let isSelected = selected.contains(c.id)
                            HStack(spacing: 0) {
                                ZStack(alignment: .bottomTrailing) {
                                    ProfileAvatar(id: c.id, name: c.shownName, size: 48, fontSize: 16)
                                    if isSelected {
                                        Image(systemName: "checkmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                                            .frame(width: 16, height: 16).background(Circle().fill(Palette.accentBlue))
                                    }
                                }
                                .frame(width: 48, height: 48)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(c.shownName).font(roboto(16, .semibold)).foregroundStyle(Palette.textWhite).lineLimit(1)
                                    // A contact met through a link has no ID to show (Android contact_via_link).
                                    if LinkEngine.isLink(c.id) {
                                        Text("Link contact").font(roboto(12)).foregroundStyle(Palette.textMuted)
                                    } else {
                                        Text(c.id).font(mono(12)).foregroundStyle(Palette.textMuted)
                                    }
                                }
                                .padding(.leading, 14)
                                Spacer()
                            }
                            .padding(.horizontal, 18).padding(.vertical, 12)
                            .background(isSelected ? Palette.accentBlue.opacity(0.2) : .clear)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if selected.isEmpty { onOpen(c.id) }
                                else if isSelected { selected.remove(c.id) } else { selected.insert(c.id) }
                            }
                            .onLongPressGesture(minimumDuration: 0.4) {
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                if isSelected { selected.remove(c.id) } else { selected.insert(c.id) }
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(.isButton)
                            .accessibilityIdentifier("contact-\(c.id)")
                        }
                    }
                }
            }
            // No "+" while selecting.
            if selected.isEmpty {
                SquareFab(systemName: "plus", action: onAdd)
                    .padding(16)
            }
        }
    }
}

struct FilesTab: View {
    var onOpen: (String) -> Void = { _ in }
    @Environment(\.colorScheme) private var scheme
    private let decryptGreen = Color(hex: 0x16A34A)

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ZStack {
                    RoundedRectangle(cornerRadius: 18).fill(Palette.appAccent)
                    Image("ic_file_lock").renderingMode(.template).resizable().frame(width: 32, height: 32)
                        .foregroundStyle(.white)
                }
                .frame(width: 64, height: 64)
                .padding(.top, 8)
                Text("Your protected files").font(roboto(20, .bold)).foregroundStyle(Palette.textWhite).padding(.top, 14)
                Text("Open a .coura file with its key, or encrypt any file or folder on your phone.")
                    .font(roboto(14)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center)
                    .lineSpacing(3).padding(.horizontal, 12).padding(.top, 6)
                Text("COURA keeps no trace of your files.")
                    .font(roboto(14)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center).padding(.top, 4)
                HomeCard {
                    HomeRow(title: "Decrypt a .coura", desc: "A file or a folder, recognized automatically.", action: { onOpen("decrypt") }) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 14).fill(decryptGreen.opacity(0.12))
                            Image(systemName: "lock.open").font(.system(size: 22)).foregroundStyle(decryptGreen)
                        }
                    }
                }
                .padding(.top, 24)
                HomeCard {
                    HomeRow(title: "Encrypt a file", desc: "Protect a photo, video or document with a key. Without it, nobody can open it.", action: { onOpen("encrypt") }) {
                        LockedIcon(systemName: "doc.text")
                    }
                    Rectangle().fill(scheme == .dark ? Palette.border : Color(hex: 0xEDEFF2)).frame(height: 0.8)
                        .padding(.horizontal, 72)
                    HomeRow(title: "Encrypt a folder", desc: "The whole folder, sub-folders included, in a single .coura file.", action: { onOpen("folder") }) {
                        LockedIcon(systemName: "folder")
                    }
                    .accessibilityIdentifier("homeFolder")
                }
                .padding(.top, 14)
            }
            .padding(20)
        }
    }

    private struct HomeCard<Content: View>: View {
        @ViewBuilder let content: Content
        @Environment(\.colorScheme) private var scheme
        var body: some View {
            VStack(spacing: 0) { content }
                .background(RoundedRectangle(cornerRadius: 16).fill(Palette.bgDark)
                    .shadow(color: .black.opacity(scheme == .dark ? 0 : 0.08), radius: 2, y: 1))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(scheme == .dark ? Palette.border : Color(hex: 0xE5E7EB), lineWidth: 1))
        }
    }

    private struct HomeRow<Icon: View>: View {
        let title: String
        let desc: String
        var action: () -> Void = {}
        @ViewBuilder let icon: Icon
        var body: some View {
            HStack(spacing: 14) {
                icon.frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(LocalizedStringKey(title)).font(roboto(16, .semibold)).foregroundStyle(Palette.textWhite)
                    Text(LocalizedStringKey(desc)).font(roboto(13)).foregroundStyle(Palette.textMuted).lineSpacing(2)
                }
                Spacer(minLength: 0)
            }
            .padding(16)
            .contentShape(Rectangle())
            .onTapGesture(perform: action)
        }
    }

    private struct LockedIcon: View {
        let systemName: String
        var body: some View {
            ZStack(alignment: .bottomTrailing) {
                RoundedRectangle(cornerRadius: 14).fill(Palette.appAccent.opacity(0.12))
                Image(systemName: systemName).font(.system(size: 22)).foregroundStyle(Palette.appAccent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                ZStack {
                    Circle().fill(Palette.bgDark).frame(width: 18, height: 18)
                    Image(systemName: "lock").font(.system(size: 10, weight: .semibold)).foregroundStyle(Palette.appAccent)
                }
                .offset(x: -6, y: -6)
            }
        }
    }
}

// Empty tab: grey icon, title and explanation, centered (same colors as the Chats empty state).
struct EmptyState: View {
    let asset: String
    let title: String
    let message: String
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        VStack(spacing: 0) {
            Image(asset).renderingMode(.template).resizable().frame(width: 52, height: 52)
                .foregroundStyle(scheme == .dark ? Color(hex: 0x4a5568) : Color(hex: 0xD1D5DB))
            Text(LocalizedStringKey(title)).font(roboto(18, .semibold)).foregroundStyle(Color(hex: 0x8b949e)).padding(.top, 16)
            Text(LocalizedStringKey(message)).font(roboto(14)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center)
                .lineSpacing(6).padding(.horizontal, 32).padding(.top, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// The 56 dp square floating button with 16 dp corners (navy in dark mode, accent blue otherwise).
struct SquareFab: View {
    var asset: String? = nil
    var original = true
    var systemName: String? = nil
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Button(action: action) {
            Group {
                if let asset {
                    Image(asset).renderingMode(original ? .original : .template).resizable().frame(width: 22, height: 22)
                } else if let systemName {
                    if systemName == "plus" { Text("+").font(roboto(28, .light)) } else { Image(systemName: systemName).font(.system(size: 24, weight: .regular)) }
                }
            }
            .foregroundStyle(.white)
            .frame(width: 56, height: 56)
            .background(RoundedRectangle(cornerRadius: 16).fill(scheme == .dark ? Palette.fabDarkNavy : Palette.appAccent))
            .shadow(color: .black.opacity(scheme == .dark ? 0 : 0.25), radius: 6, y: 3)
        }
    }
}
