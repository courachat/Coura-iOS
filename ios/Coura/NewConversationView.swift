import SwiftUI

// "New conversation", as Android's NewConversationScreen: "To" and the ID field with its LINK button
// (the ID is checked on the relays before the conversation opens), then scan a QR code, new group,
// new channel, new ephemeral room, and the saved contacts.
struct NewConversationView: View {
    let onOpen: (String) -> Void
    var onNewGroup: () -> Void = {}
    @EnvironmentObject var chats: ChatStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var input = ""
    @State private var linking = false
    @State private var linked = false
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        let isDark = scheme == .dark
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                Text("To").font(roboto(18)).foregroundStyle(isDark ? .white : .black).padding(.trailing, 6)
                HStack(spacing: 0) {
                    ZStack(alignment: .leading) {
                        if input.isEmpty {
                            Text("ID, NAME OR LINK").font(roboto(13)).kerning(0.5)
                                .foregroundStyle(Palette.textMuted.opacity(0.5)).padding(.horizontal, 16)
                        }
                        TextField("", text: $input)
                            .font(mono(15, .medium)).kerning(1)
                            .textInputAutocapitalization(.characters).autocorrectionDisabled()
                            .foregroundStyle(Palette.textWhite)
                            .padding(.horizontal, 16)
                            .focused($focused)
                            .onSubmit(link)
                            .accessibilityIdentifier("newConvId")
                    }
                    .frame(minHeight: 56)
                    Button(action: link) {
                        Group {
                            if linking { ProgressView().tint(Palette.textWhite).scaleEffect(0.7) }
                            else {
                                Text(linked ? "✓" : "LINK").font(roboto(14, .semibold)).kerning(0.5)
                                    .foregroundStyle(linked ? Palette.teal : Palette.textWhite)
                            }
                        }
                        .padding(.horizontal, 22).frame(height: 40)
                        .background(RoundedRectangle(cornerRadius: 10).fill(
                            linked ? Color(hex: 0x06d6a0, alpha: 0.10) : isDark ? Color.white.opacity(0.10) : Palette.bgDark))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(
                            linked ? Palette.teal : isDark ? Color.white.opacity(0.25) : Color(hex: 0x9AA3AD),
                            lineWidth: isDark ? 1 : 1.5))
                    }
                    .disabled(input.count < 5 || linking)
                    .padding(.trailing, 8)
                    .accessibilityIdentifier("newConvOpen")
                }
                .background(RoundedRectangle(cornerRadius: 10).fill(Palette.surfaceBg))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Palette.border, lineWidth: 1))
            }
            .padding(.horizontal, 4).padding(.vertical, 8)
            if let error {
                Text(error).font(roboto(11)).foregroundStyle(Palette.danger)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18).padding(.vertical, 4).background(Palette.bgDark2)
            }
            ScrollView {
                VStack(spacing: 0) {
                    FeedRow(asset: "ic_scan_qr", iconSize: 18, label: "Scan a contact's QR code")
                    FeedRow(asset: "ic_group", iconSize: 20, label: "New group").contentShape(Rectangle())
                        .onTapGesture(perform: onNewGroup).accessibilityIdentifier("feed-newgroup")
                    FeedRow(asset: "ic_channel_megaphone", iconSize: 20, label: "New channel")
                    FeedRow(systemName: "timer", iconSize: 20, label: "New ephemeral room")
                    let contacts = chats.sorted.filter { !ChatLock.shared.isLocked($0.id) }.filter { input.isEmpty || $0.name.localizedCaseInsensitiveContains(input) || $0.id.contains(input) }
                    if contacts.isEmpty {
                        Text(chats.conversations.isEmpty ? "No saved contacts yet" : "No contact found")
                            .font(roboto(13)).foregroundStyle(Palette.textMuted).padding(.top, 24)
                    } else {
                        ForEach(contacts) { c in
                            Button { onOpen(c.id) } label: {
                                HStack(spacing: 12) {
                                    ProfileAvatar(id: c.id, name: c.name, size: 36, fontSize: 13)
                                    Text(c.name).font(roboto(14, .medium)).foregroundStyle(Palette.textWhite)
                                    Spacer()
                                }
                                .padding(.horizontal, 16).padding(.vertical, 10).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.vertical, 8)
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { focused = true }
    }

    // As triggerLink on Android: the ID must resolve and have keys before the conversation opens.
    private func link() {
        let id = input.trimmingCharacters(in: .whitespaces).uppercased()
        guard id.count >= 5, !linking else { return }
        linking = true
        error = nil
        Task {
            do {
                _ = try await Messenger.fetchPeer(id, relays: RelayPool())
                linked = true
                linking = false
                try? await Task.sleep(nanoseconds: 400_000_000)
                onOpen(id)
            } catch let e {
                linking = false
                error = "\(e)"
            }
        }
    }
}

private struct FeedRow: View {
    var asset: String? = nil
    var systemName: String? = nil
    let iconSize: CGFloat
    let label: String
    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(Palette.surfaceBg2)
                if let asset {
                    Image(asset).renderingMode(.template).resizable().frame(width: iconSize, height: iconSize)
                } else if let systemName {
                    Image(systemName: systemName).font(.system(size: iconSize - 2))
                }
            }
            .foregroundStyle(Palette.textWhite)
            .frame(width: 40, height: 40)
            Text(LocalizedStringKey(label)).font(roboto(14, .medium)).foregroundStyle(Palette.textWhite)
            Spacer()
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }
}
