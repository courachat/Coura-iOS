import SwiftUI

// "Contact info", as Android's ContactInfoScreen: the avatar, name (tap to rename) and ID, the three
// quick actions, then, from an open chat, the chat, security and sensitive-actions cards; from the
// Contacts tab, managing the contact (rename, share, forward) and its sensitive actions.
struct ContactInfoView: View {
    let peerId: String
    var fromContacts = false
    var onMessage: (String) -> Void = { _ in }
    let onDeleted: () -> Void
    @EnvironmentObject var chats: ChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var showClear = false
    @State private var showLinkDelete = false
    @State private var showLooks = false
    @State private var showVoice = false
    @State private var showTtl = false
    @State private var showMyProfile = false
    // The voice in force here: its own, else the general one.
    private var voiceLabel: String {
        switch VoiceDisguise.mode(for: peerId) { case VoiceDisguise.low: return "Low voice"; case VoiceDisguise.high: return "High voice"
                                                 case VoiceDisguise.whisper: return "Whispered voice"; default: return "Off" }
    }
    @State private var showBlock = false
    @State private var showRename = false
    @State private var showFingerprint = false
    @State private var forwardCard = false
    @ObservedObject private var blockList = BlockList.shared

    // "COURA contact — Name: ID", shared outside COURA or forwarded inside it.
    private var shareCardText: String {
        let name = chats.conversation(peerId)?.name ?? peerId
        return String(localized: "COURA contact — \(name): \(peerId)", bundle: AppLanguage.bundle)
    }

    var body: some View {
        let conv = chats.conversation(peerId)
        let name = conv?.name ?? peerId
        let blocked = blockList.isBlocked(peerId)
        VStack(spacing: 0) {
            PageHeader(title: "Contact info")
            ScrollView {
                VStack(spacing: 0) {
                    ProfileAvatar(id: peerId, name: name, size: 96, fontSize: 32).padding(.top, 32)
                    Text(name).font(roboto(20, .bold)).foregroundStyle(Palette.textWhite).padding(.top, 12)
                        .onTapGesture { showRename = true }
                    if !LinkEngine.isLink(peerId) {
                        Text(peerId).font(mono(13)).foregroundStyle(Palette.textMuted).padding(.top, 4)
                    }
                    HStack(spacing: 24) {
                        QuickAction(icon: "ic_chats", label: "Message") { onMessage(peerId) }
                            .accessibilityIdentifier("info-message")
                        QuickAction(icon: "ic_calls", label: "Audio") { CallSession.shared.start(peer: peerId, type: "audio") }
                        QuickAction(icon: "ic_videocam", label: "Video") { CallSession.shared.start(peer: peerId, type: "video") }
                    }
                    .padding(.top, 28)
                    Spacer().frame(height: 12)

                    // An ID contact from the Contacts tab: managing the contact. A link contact: its
                    // own cards, the conversation's only from an open chat (Android hasConversation).
                    if fromContacts && !LinkEngine.isLink(peerId) {
                        contactCards(name: name, blocked: blocked)
                    } else {
                        chatCards(conv: conv, blocked: blocked, hasConversation: !fromContacts)
                    }
                }
                .padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .navigationDestination(isPresented: $showLooks) { BubbleWallpaperView(convId: peerId) }
        .navigationDestination(isPresented: $showVoice) { VoiceDisguiseView(convId: peerId) }
        .navigationDestination(isPresented: $showTtl) { ConversationTtlView(peerId: peerId) }
        .navigationDestination(isPresented: $showMyProfile) { MyProfileForContactView(convId: peerId) }
        .toolbar(.hidden, for: .navigationBar)
        .fullScreenCover(isPresented: $forwardCard) {
            ForwardView(items: [ForwardItem(text: shareCardText)], onDismiss: { forwardCard = false })
        }
        .fullScreenCover(isPresented: $showFingerprint) { FingerprintView(peerId: peerId, onDismiss: { showFingerprint = false }) }
        .overlay {
            if showLinkDelete {
                LinkDeleteDialog(onConversation: {
                    showLinkDelete = false
                    chats.delete(peerId)
                    Toast.shared.show("Conversation deleted")
                    onDeleted()
                }, onContact: {
                    showLinkDelete = false
                    chats.deleteLinkContact(peerId)
                    Toast.shared.show("Contact deleted")
                    onDeleted()
                }, onCancel: { showLinkDelete = false })
            }
            if showClear { ClearContentDialog(peerId: peerId, onClose: { showClear = false }, forMeDeletes: true) }
            if showBlock { BlockDialog(peerId: peerId, name: name, onClose: { showBlock = false }) }
            if showRename { ContactDialog(prefillId: peerId, existingName: name, onClose: { showRename = false }) }
        }
    }

    // No conversation (opened from the Contacts tab): managing the contact.
    @ViewBuilder
    private func contactCards(name: String, blocked: Bool) -> some View {
        InfoSectionTitle(text: "Contact")
        InfoCard {
            ActionRow(icon: "coura_edit", label: "Rename") { showRename = true }
            InfoRowDivider()
            ShareLink(item: String(localized: "COURA contact — \(name): \(peerId)", bundle: AppLanguage.bundle)) {
                ActionRowLabel(icon: "coura_share", label: "Share")
            }
            .buttonStyle(.plain)
            InfoRowDivider()
            // Inside COURA, unlike Share: the same text, through the forward screen.
            ActionRow(icon: "ic_forward", label: "Forward") { forwardCard = true }
        }
        InfoSectionTitle(text: "Sensitive actions")
        InfoCard {
            ActionRow(icon: "mo_block", label: blocked ? "Unblock" : "Block", danger: true) { showBlock = true }
            InfoRowDivider()
            ActionRow(icon: "ic_delete_trash", label: "Delete", danger: true) {
                chats.deleteContact(peerId)
                dismiss()
            }
        }
    }

    @ViewBuilder
    private func chatCards(conv: ChatStore.Conversation?, blocked: Bool, hasConversation: Bool = true) -> some View {
        let muted = conv?.isMuted ?? false
        Group {
                    // A link contact: how it appears here, and how I appear to it.
                    if LinkEngine.isLink(peerId) {
                        let declared = LinkEngine.shared.conv(peerId)?.declaredName ?? ""
                        InfoSectionTitle(text: "Contact")
                        InfoCard {
                            ActionRow(icon: "coura_edit", label: "Rename") { showRename = true }
                            if !declared.isEmpty && conv?.name != declared {
                                InfoRowDivider()
                                ActionRow(icon: "mo_restart_alt", label: "Reset name") { chats.saveContact(id: peerId, name: declared) }
                            }
                            InfoRowDivider()
                            ActionRow(icon: "mo_person", label: "My profile for this contact") { showMyProfile = true }
                                .accessibilityIdentifier("info-link-profile")
                        }
                    }
                    if hasConversation {
                    InfoSectionTitle(text: "Chat")
                    InfoCard {
                        ActionRow(icon: muted ? "ic_bell_off" : "ic_bell", label: muted ? "Unmute" : "Mute") {
                            chats.setMuted(!muted, peer: peerId)
                        }
                        InfoRowDivider()
                        ValueActionRow(icon: "mo_timer", label: "Disappearing messages", value: ChatPrefs.ttlLabel(chats.ttlSetting(peerId)), labelSize: 16, valueSize: 13,
                                       valueColor: Palette.textMuted)
                            .contentShape(Rectangle())
                            .onTapGesture { showTtl = true }
                            .accessibilityIdentifier("info-ttl")
                        ValueActionRow(icon: "mo_record_voice_over", label: "Disguise my voice", value: voiceLabel, labelSize: 17, valueSize: 15,
                                       valueColor: Palette.settingsSubText)
                            .onTapGesture { showVoice = true }
                        InfoRowDivider()
                        ActionRow(icon: "mo_palette", label: "Bubble color and wallpaper") { showLooks = true }
                    }
                    InfoSectionTitle(text: "Security")
                    InfoCard {
                        ActionRow(icon: "mo_gpp_good", label: "Verify security code") { showFingerprint = true }
                    }
                    }
                    InfoSectionTitle(text: "Sensitive actions")
                    InfoCard {
                        if hasConversation {
                            ActionRow(icon: "coura_trash_sweep", label: "Clear content", danger: true) { showClear = true }
                            InfoRowDivider()
                        }
                        ActionRow(icon: "mo_block", label: blocked ? "Unblock" : "Block", danger: true) { showBlock = true }
                        InfoRowDivider()
                        // From an open chat, only the conversation goes, never a saved contact.
                        ActionRow(icon: "ic_delete_trash", label: "Delete", danger: true) {
                            // A link contact: the conversation only, or the contact with its session.
                            if LinkEngine.isLink(peerId) { showLinkDelete = true; return }
                            chats.delete(peerId)
                            onDeleted()
                        }
                    }
        }
    }
}

private struct QuickAction: View {
    let icon: String
    let label: String
    var action: () -> Void = {}
    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16).fill(Palette.accentBlue.opacity(0.15))
                    Image(icon).renderingMode(.template).resizable().frame(width: 24, height: 24).foregroundStyle(Palette.accentBlue)
                }
                .frame(width: 52, height: 52)
                Text(LocalizedStringKey(label)).font(roboto(12)).foregroundStyle(Palette.textMuted)
            }
        }
        .buttonStyle(.plain)
    }
}

private struct ActionRowLabel: View {
    let icon: String
    let label: String
    var danger = false
    var body: some View {
        HStack(spacing: 18) {
            Image(icon).renderingMode(.template).resizable().frame(width: 22, height: 22)
                .foregroundStyle(danger ? Palette.danger : Palette.textMuted)
            Text(LocalizedStringKey(label)).font(roboto(16)).foregroundStyle(danger ? Palette.danger : Palette.textWhite).fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(.horizontal, 18).padding(.vertical, 16).contentShape(Rectangle())
    }
}

private struct ActionRow: View {
    let icon: String
    let label: String
    var danger = false
    let action: () -> Void
    var body: some View {
        Button(action: action) { ActionRowLabel(icon: icon, label: label, danger: danger) }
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
    // From the chat, "Clear for everyone" also tells the other side (clear_conv); from the contact
    // info, Android only closes (kept as is).
    var onEveryone: () -> Void = {}
    var everyoneBold = false
    // From the contact info, "Clear for me" takes the conversation out of the list too (Android
    // ContactInfoScreen: deleteConversation), the contact staying saved.
    var forMeDeletes = false
    @EnvironmentObject var chats: ChatStore
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        ZStack {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture(perform: onClose)
            VStack(spacing: 8) {
                Text("Clear content?").font(roboto(15, .semibold)).foregroundStyle(Palette.textWhite).padding(.bottom, 12)
                Button {
                    if forMeDeletes { chats.delete(peerId) } else { chats.clear(peerId) }
                    onClose()
                } label: {
                    Text("Clear for me").font(roboto(13, .semibold)).foregroundStyle(Palette.textWhite)
                        .frame(maxWidth: .infinity).frame(height: 40)
                        .background(RoundedRectangle(cornerRadius: 12)
                            .fill(scheme == .dark ? Color.white.opacity(0.08) : Color(hex: 0xF1F3F6)))
                }
                .accessibilityIdentifier("clearForMe")
                Button { onEveryone(); onClose() } label: {
                    Text("Clear for everyone").font(roboto(13, everyoneBold ? .semibold : .regular)).foregroundStyle(Palette.textWhite)
                        .frame(maxWidth: .infinity).frame(height: 40)
                        .background(RoundedRectangle(cornerRadius: 12)
                            .fill(scheme == .dark ? Color.white.opacity(0.08) : Color(hex: 0xF1F3F6)))
                }
                .accessibilityIdentifier("clearForEveryone")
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

// Deleting a link contact (Android ContactInfoScreen): the conversation alone (the contact stays
// saved), or the contact (its secure session erased, a new link needed).
struct LinkDeleteDialog: View {
    let onConversation: () -> Void
    let onContact: () -> Void
    let onCancel: () -> Void
    var body: some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea().onTapGesture(perform: onCancel)
            VStack(spacing: 8) {
                Text("Delete?").font(roboto(15, .semibold)).foregroundStyle(Palette.textWhite).padding(.bottom, 12)
                choice("Delete the conversation", "The contact stays saved: you can write to them again without a new link.", danger: false, onConversation)
                choice("Delete the contact", "Also erases the secure session: you will need a new link to reconnect.", danger: true, onContact)
                Button(action: onCancel) { Text("Cancel").font(roboto(13)).foregroundStyle(Palette.textMuted).frame(maxWidth: .infinity).frame(height: 36) }
            }
            .padding(20)
            .background(RoundedRectangle(cornerRadius: 18).fill(Palette.bgDark2))
            .padding(.horizontal, 36)
        }
    }
    private func choice(_ title: LocalizedStringKey, _ body: LocalizedStringKey, danger: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Text(title).font(roboto(13, .semibold)).foregroundStyle(danger ? Palette.danger : Palette.textWhite)
                Text(body).font(roboto(11)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 10).padding(.horizontal, 8)
            .background(RoundedRectangle(cornerRadius: 12).fill(Palette.surfaceBg2))
        }
        .buttonStyle(.plain)
    }
}
