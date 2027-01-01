import SwiftUI

// Disappearing messages for one conversation (Android ContactInfoScreen's picker,
// sendConversationTtlUpdate, insertTtlNotice): the delay is shared with the other side, and each
// change leaves a neutral line in the conversation.
@MainActor
enum ConversationTtl {
    // "⏱ You set disappearing messages to 1 hour", "⏱ Ana turned off disappearing messages"…
    static func notice(_ ttl: Int64, by: String? = nil) -> String {
        let option = ChatPrefs.ttlOptions.first { $0.0 == ttl && ttl < ChatPrefs.ttlNever }
        let label = option.map { String(localized: String.LocalizationValue($0.1), bundle: AppLanguage.bundle) }
        let text: String
        switch (label, by) {
        case (nil, nil): text = String(localized: "You turned off disappearing messages", bundle: AppLanguage.bundle)
        case (nil, let by?): text = String(localized: "\(by) turned off disappearing messages", bundle: AppLanguage.bundle)
        case (let label?, nil): text = String(localized: "You set disappearing messages to \(label)", bundle: AppLanguage.bundle)
        case (let label?, let by?): text = String(localized: "\(by) set disappearing messages to \(label)", bundle: AppLanguage.bundle)
        }
        return "⏱ " + text
    }

    // A conversation following Settings → Chats tells the other side the delay it follows, once per
    // value, so both ends keep one rule (Android shareFollowedTtl). Nothing goes while the default is
    // off and was never shared.
    static func shareFollowed(_ peer: String, chats: ChatStore, account: Account) {
        guard chats.conversation(peer)?.ttl == nil, let id = account.couraId, let pub = account.pubkeyHex,
              let sk = account.privateKey() else { return }
        let value = ChatPrefs.defaultTtl ?? ChatPrefs.ttlNever
        let key = "coura.ttlShared." + peer
        let shared = (account.space.defaults.object(forKey: key) as? NSNumber)?.int64Value
        if shared == value || (shared == nil && value == ChatPrefs.ttlNever) { return }
        account.space.defaults.set(NSNumber(value: value), forKey: key)
        let payload: [String: Any] = ["type": "conversation-ttl-update", "from": id, "to": peer, "messageTtl": value,
                                      "ts": Int64(TrustedClock.now * 1000), "id": UUID().uuidString.lowercased()]
        Task { _ = try? await Messenger.sendPayload(payload, to: peer, myPubkeyHex: pub, privkey: sk, relays: RelayPool()) }
    }

    // Settings → Chats changed: every conversation following it shares the new delay at once.
    static func shareDefaultChange(chats: ChatStore, account: Account) {
        for c in chats.conversations where c.ttl == nil && c.messages.contains(where: { $0.isSystem != true }) {
            shareFollowed(c.id, chats: chats, account: account)
        }
    }

    // Saved here, a line added, and the choice sent to the other side.
    static func choose(_ ttl: Int64, peer: String, chats: ChatStore, account: Account) {
        chats.setTtl(ttl, peer: peer)
        chats.addNotice(notice(ttl), peer: peer)
        guard let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
        let payload: [String: Any] = ["type": "conversation-ttl-update", "from": id, "to": peer, "messageTtl": ttl,
                                      "ts": Int64(TrustedClock.now * 1000), "id": UUID().uuidString.lowercased()]
        Task { _ = try? await Messenger.sendPayload(payload, to: peer, myPubkeyHex: pub, privkey: sk, relays: RelayPool()) }
    }
}

// The picker page: the delay in force is selected (the conversation's own, else Settings → Chats');
// choosing one personalizes the conversation, shared with the other side.
struct ConversationTtlView: View {
    let peerId: String
    @EnvironmentObject var chats: ChatStore
    @EnvironmentObject var account: Account
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let current = chats.ttlSetting(peerId)
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                Text("Self-destruct").font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite)
                Spacer()
            }
            .padding(.horizontal, 4).padding(.vertical, 8)
            .background(Palette.bgDark2)
            Rectangle().fill(Palette.border).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Set the delay after which messages disappear from this conversation, for you and the person you're talking to.")
                        .font(roboto(13)).foregroundStyle(Palette.textMuted).lineSpacing(3).padding(.vertical, 16)
                    ForEach(ChatPrefs.ttlOptions, id: \.0) { value, label in
                        HStack(spacing: 16) {
                            ZStack {
                                if current == value {
                                    Circle().fill(Palette.appAccent)
                                    Circle().fill(.white).frame(width: 10, height: 10)
                                } else {
                                    Circle().stroke(Color(hex: 0x8b949e), lineWidth: 2)
                                }
                            }
                            .frame(width: 22, height: 22)
                            Text(LocalizedStringKey(label)).font(roboto(15)).foregroundStyle(Palette.textWhite)
                            Spacer()
                        }
                        .padding(.vertical, 14).contentShape(Rectangle())
                        .onTapGesture {
                            ConversationTtl.choose(value, peer: peerId, chats: chats, account: account)
                            dismiss()
                        }
                    }
                }
                .padding(.horizontal, 24)
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }
}
