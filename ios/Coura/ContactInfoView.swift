import SwiftUI

// "Contact info", as Android's ContactInfoScreen for an open conversation: the avatar, name and ID,
// the three quick actions, then the chat, security and sensitive-actions cards.
struct ContactInfoView: View {
    let peerId: String
    let onDeleted: () -> Void
    @EnvironmentObject var chats: ChatStore
    @State private var showClear = false

    var body: some View {
        let conv = chats.conversation(peerId)
        let name = conv?.name ?? peerId
        let muted = conv?.isMuted ?? false
        VStack(spacing: 0) {
            PageHeader(title: "Contact info")
            ScrollView {
                VStack(spacing: 0) {
                    ProfileAvatar(id: peerId, name: name, size: 96, fontSize: 32).padding(.top, 32)
                    Text(name).font(roboto(20, .bold)).foregroundStyle(Palette.textWhite).padding(.top, 12)
                    Text(peerId).font(mono(13)).foregroundStyle(Palette.textMuted).padding(.top, 4)
                    HStack(spacing: 24) {
                        QuickAction(icon: "ic_chats", label: "Message")
                        QuickAction(icon: "ic_calls", label: "Audio")
                        QuickAction(icon: "ic_videocam", label: "Video")
                    }
                    .padding(.top, 28)
                    Spacer().frame(height: 12)

                    InfoSectionTitle(text: "Chat")
                    InfoCard {
                        ActionRow(icon: muted ? "ic_bell_off" : "ic_bell", label: muted ? "Unmute" : "Mute") {
                            chats.setMuted(!muted, peer: peerId)
                        }
                        InfoRowDivider()
                        ValueActionRow(icon: "mo_timer", label: "Disappearing messages", value: "Off", labelSize: 16, valueSize: 13,
                                       valueColor: Palette.textMuted)
                        ValueActionRow(icon: "mo_record_voice_over", label: "Disguise my voice", value: "Off", labelSize: 17, valueSize: 15,
                                       valueColor: Palette.settingsSubText)
                        InfoRowDivider()
                        ActionRow(icon: "mo_palette", label: "Bubble color and wallpaper") {}
                    }
                    InfoSectionTitle(text: "Security")
                    InfoCard {
                        ActionRow(icon: "mo_gpp_good", label: "Verify security code") {}
                    }
                    InfoSectionTitle(text: "Sensitive actions")
                    InfoCard {
                        ActionRow(icon: "coura_trash_sweep", label: "Clear content", danger: true) { showClear = true }
                        InfoRowDivider()
                        ActionRow(icon: "mo_block", label: "Block", danger: true) {}
                        InfoRowDivider()
                        // From an open chat, only the conversation goes, never a saved contact.
                        ActionRow(icon: "ic_delete_trash", label: "Delete", danger: true) {
                            chats.delete(peerId)
                            onDeleted()
                        }
                    }
                }
                .padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .overlay { if showClear { ClearContentDialog(peerId: peerId, onClose: { showClear = false }) } }
    }
}

private struct QuickAction: View {
    let icon: String
    let label: String
    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 16).fill(Palette.accentBlue.opacity(0.15))
                Image(icon).renderingMode(.template).resizable().frame(width: 24, height: 24).foregroundStyle(Palette.accentBlue)
            }
            .frame(width: 52, height: 52)
            Text(LocalizedStringKey(label)).font(roboto(12)).foregroundStyle(Palette.textMuted)
        }
    }
}

private struct ActionRow: View {
    let icon: String
    let label: String
    var danger = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 18) {
                Image(icon).renderingMode(.template).resizable().frame(width: 22, height: 22)
                    .foregroundStyle(danger ? Palette.danger : Palette.textMuted)
                Text(LocalizedStringKey(label)).font(roboto(16)).foregroundStyle(danger ? Palette.danger : Palette.textWhite).fixedSize(horizontal: false, vertical: true)
                Spacer()
            }
            .padding(.horizontal, 18).padding(.vertical, 16).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct ValueActionRow: View {
    let icon: String
    let label: String
    let value: String
    let labelSize: CGFloat
    let valueSize: CGFloat
    let valueColor: Color
    var body: some View {
        HStack(spacing: 18) {
            Image(icon).renderingMode(.template).resizable().frame(width: 22, height: 22).foregroundStyle(Palette.textMuted)
            VStack(alignment: .leading, spacing: 0) {
                Text(LocalizedStringKey(label)).font(roboto(labelSize)).foregroundStyle(Palette.textWhite)
                Text(LocalizedStringKey(value)).font(roboto(valueSize)).foregroundStyle(valueColor)
            }
            Spacer()
        }
        .padding(.horizontal, 18).padding(.vertical, 16).contentShape(Rectangle())
    }
}

private struct InfoRowDivider: View {
    var body: some View {
        Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 58)
    }
}

// "Clear content?" as in Android's chat: clear for me, clear for everyone, cancel. Clearing for
// everyone needs the clear_conv control message, which iOS does not send yet, so only "for me" is
// offered for now.
struct ClearContentDialog: View {
    let peerId: String
    let onClose: () -> Void
    @EnvironmentObject var chats: ChatStore
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        ZStack {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture(perform: onClose)
            VStack(spacing: 8) {
                Text("Clear content?").font(roboto(15, .semibold)).foregroundStyle(Palette.textWhite).padding(.bottom, 12)
                Button {
                    chats.clear(peerId)
                    onClose()
                } label: {
                    Text("Clear for me").font(roboto(13, .semibold)).foregroundStyle(Palette.textWhite)
                        .frame(maxWidth: .infinity).frame(height: 40)
                        .background(RoundedRectangle(cornerRadius: 12)
                            .fill(scheme == .dark ? Color.white.opacity(0.08) : Color(hex: 0xF1F3F6)))
                }
                .accessibilityIdentifier("clearForMe")
                Button(action: onClose) {
                    Text("Cancel").font(roboto(13)).foregroundStyle(Palette.textMuted).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity).frame(height: 40)
                }
            }
            .padding(.horizontal, 24).padding(.top, 24).padding(.bottom, 12)
            .background(RoundedRectangle(cornerRadius: 18).fill(Palette.dialogBg))
            .padding(.horizontal, 24)
        }
    }
}
