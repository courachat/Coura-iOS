import SwiftUI
import PhotosUI

// A channel's own pages (Android ChannelInfoOverlay, ChannelSettingsPage, ChannelFingerprintModal,
// ChannelShareModal, ChannelStatsModal, EditPostDialog): what it is, how it is set, how to check it
// is the right one, how to share it, and what it gets.

extension ChannelCreator {
    // Meta changed by its creator (name, description, the switches): saved here, republished.
    static func update(_ id: String, _ change: (inout ChannelRec) -> Void) async {
        guard var c = ChannelStore.shared.channel(id), isMine(id) else { return }
        change(&c)
        ChannelStore.shared.upsert(c)
        await publishMeta(id)
        if let o = own(id) { for l in o.links where !l.closed { await publishLinkItem(id, invitePk: l.invitePk, closed: false) } }
    }

    // A post's new text (§5.2b): its author only, within its retention.
    static func editPost(_ id: String, postId: String, text: String, lang: String? = nil, langs: [String: String]? = nil) async -> Bool {
        // In a room, anyone edits their own messages.
        guard var c = ChannelStore.shared.channel(id), let i = c.posts.firstIndex(where: { $0.id == postId }), isStaff(c) || c.isRoom else { return false }
        let clean = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4096))
        guard !clean.isEmpty else { return false }
        let t = max(ChannelEngine.now(), (c.posts[i].editedAt ?? c.posts[i].ts) + 1)
        var item: [String: Any] = ["t": "edit", "target": postId, "text": clean]
        if !c.posts[i].files.isEmpty { item["files"] = c.posts[i].files.map(fileRef) }
        let versions = langs.map { $0.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.mapValues { String($0.prefix(20000)) } }
        if let versions { item["langs"] = versions }
        if let lang, lang.range(of: "^[a-z]{2,3}$", options: .regularExpression) != nil { item["lang"] = lang }
        if c.isRoom {
            guard await publishRoomItem(c, item: item, at: t) else { return false }
            c = ChannelStore.shared.channel(id) ?? c
            guard let j = c.posts.firstIndex(where: { $0.id == postId }) else { return true }
            c.posts[j].text = clean; c.posts[j].editedAt = t
            if let versions { c.posts[j].langs = versions; c.posts[j].lang = item["lang"] as? String ?? c.posts[j].lang }
            ChannelStore.shared.upsert(c)
            return true
        }
        guard let w = staffWrap(c, content: jsonString(item), at: t, expiration: c.endsAt ?? (c.posts[i].ts + (retentionSecs(c.retention) ?? keepLongest))) else { return false }
        c.posts[i].text = clean; c.posts[i].editedAt = t
        if let versions { c.posts[i].langs = versions; c.posts[i].lang = item["lang"] as? String ?? c.posts[i].lang }
        ChannelStore.shared.upsert(c)
        return await RelayPool(relays: c.relays.isEmpty ? RelayPool.defaultRelays : c.relays).publish(Publisher.eventJson(w.outer)) > 0
    }

    // A poll post changed before any vote (Android ChannelManager.editPoll): the same "edit" item,
    // with the poll; it stays closed if it was.
    static func editPoll(_ id: String, postId: String, spec given: PollSpec) async -> Bool {
        // In a room, any participant edits their own poll.
        guard var c = ChannelStore.shared.channel(id), let i = c.posts.firstIndex(where: { $0.id == postId }), isStaff(c) || c.isRoom,
              let old = PollSpec.parse(json: c.posts[i].poll) else { return false }
        // Once someone voted, only its languages change (Android editPoll).
        var spec = given
        if PollStore.shared.votes("ch:" + id, postId).contains(where: { !$0.choices.isEmpty || $0.other }) {
            spec = old
            spec.langs = given.langs
        }
        spec.closedAt = old.closedAt
        let text = spec.fallbackText
        let t = max(ChannelEngine.now(), (c.posts[i].editedAt ?? c.posts[i].ts) + 1)
        let item: [String: Any] = ["t": "edit", "target": postId, "text": text, "poll": spec.dict]
        if c.isRoom {
            guard await publishRoomItem(c, item: item, at: t) else { return false }
        } else {
            guard let w = staffWrap(c, content: jsonString(item), at: t, expiration: c.endsAt ?? (c.posts[i].ts + (retentionSecs(c.retention) ?? keepLongest))) else { return false }
            guard await RelayPool(relays: c.relays.isEmpty ? RelayPool.defaultRelays : c.relays).publish(Publisher.eventJson(w.outer)) > 0 else { return false }
        }
        c = ChannelStore.shared.channel(id) ?? c
        guard let j = c.posts.firstIndex(where: { $0.id == postId }) else { return true }
        c.posts[j].text = text; c.posts[j].poll = spec.json; c.posts[j].editedAt = t
        ChannelStore.shared.upsert(c)
        return true
    }

    // Deleting the channel for everyone (§10): meta and every link closed, each member told.
    static func closeChannel(_ id: String) async {
        guard var c = ChannelStore.shared.channel(id), let o = own(id) else { return }
        c.closedByMe = true
        ChannelStore.shared.upsert(c)
        await publishMeta(id)
        for l in o.links where !l.closed { await publishLinkItem(id, invitePk: l.invitePk, closed: true) }
        let pool = RelayPool(relays: c.relays.isEmpty ? RelayPool.defaultRelays : c.relays)
        for m in o.members {
            let t = UInt64(ChannelEngine.now())
            guard let conv = try? couraChannelMemberConv(ownSk: o.channelSk, otherPkHex: m.pk),
                  let tag = try? couraChannelMemberTag(memberConv: conv, epoch: couraChannelEpoch(timeSecs: t)),
                  let w = try? couraChannelWrap(signingSk: o.channelSk, content: jsonString(["t": "closed"]), createdAt: t, publishedAt: t,
                                                convKey: m.pq, tag: tag, expiration: nil, kemCt: nil, staffTagKey: nil, powBits: 0) else { continue }
            _ = await pool.publish(Publisher.eventJson(w.outer))
        }
        ChannelStore.shared.remove(id)
        ChannelSocialStore.shared.forget(id)
    }
}

// Channel info (Android ChannelInfoOverlay).
struct ChannelInfoView: View {
    let channelId: String
    let onRemoved: () -> Void
    var onSearch: () -> Void = {}
    @ObservedObject var store = ChannelStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var page: String?
    @State private var confirmRemove = false
    @State private var confirmClear = false
    @State private var showPicture = false

    var body: some View {
        let c = store.channel(channelId)
        let mine = ChannelCreator.isMine(channelId)
        let room = c?.isRoom ?? false
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                (room ? Text("Room info") : Text("Channel info")).font(roboto(17, .bold)).foregroundStyle(Palette.textWhite)
                Spacer()
                // Creator: straight to the settings (name, picture, description…), a room's too.
                if mine {
                    Button { page = "settings" } label: {
                        Image("coura_edit").renderingMode(.template).resizable().frame(width: 20, height: 20).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                    }
                }
            }
            .padding(8)
            ScrollView {
                VStack(spacing: 0) {
                    ChannelAvatarView(channel: c, name: c?.name ?? "", size: 80)
                        .onTapGesture { if ChannelPictures.image(c) != nil { showPicture = true } }
                    ChannelTitle(id: channelId, name: c?.name ?? "", size: 20, badgeSize: 20).padding(.top, 10)
                    if room, let end = c?.endsAt { RoomCountdownLine(endsAt: end).padding(.top, 4) }
                    else if isCertifiedChannel(channelId) { CertifiedLabel(id: channelId).padding(.top, 2) }
                    if let about = c?.aboutShown, !about.isEmpty {
                        Text(about).font(roboto(14)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center).padding(.top, 6).padding(.horizontal, 20)
                    }
                    // Private messages first, right under the profile (§5.8): the creator while messages
                    // are on or old ones exist, a member who may write.
                    if let c, !room, mine ? (c.allowDm == true || !ChannelDms.list(channelId).isEmpty)
                        : (c.allowDm == true && ["member", "pending"].contains(c.joinState) && c.closedByMe != true) {
                        let label = mine ? String(localized: "Messages from subscribers", bundle: AppLanguage.bundle)
                            : !(c.dmLabel ?? "").isEmpty ? (c.dmLabel ?? "")
                            : isOfficialChannel(channelId) ? String(localized: "Write to the team", bundle: AppLanguage.bundle)
                            : String(localized: "Write to the creator", bundle: AppLanguage.bundle)
                        DmWideButton(label: label, unread: ChannelDms.unread(channelId)) { page = mine ? "inbox" : "dm" }
                            .padding(.horizontal, 20).padding(.top, 16)
                    }
                    if mine {
                        InfoSectionTitle(text: "Management")
                        InfoCard {
                            // A limited room counts its creator too (§15): "5 / 5" once full.
                            let count = ChannelCreator.own(channelId)?.members.count ?? 0
                            row("mo_group", room ? "Participants" : "Subscribers",
                                value: room && (c?.maxMembers ?? 0) > 0 ? "\(count + 1) / \(c?.maxMembers ?? 0)" : "\(count)") { page = "members" }
                            if room {
                                // A room's settings, switched from here (Android RoomSwitchRow).
                                divider
                                switchRow("coura_share", "Allow participants to share the link", c?.share ?? false) { on in
                                    Task { await ChannelCreator.update(channelId) { $0.share = on } }
                                }
                                divider
                                switchRow("coura_person_add", "Approve new participants", ChannelCreator.own(channelId)?.approve ?? false) { on in
                                    Task { await ChannelCreator.setApproval(channelId, on: on) }
                                }
                                divider
                                switchRow("ic_mic", "Allow voice messages", c?.voice ?? true) { on in
                                    Task { await ChannelCreator.update(channelId) { $0.voice = on } }
                                }
                            }
                            if !room {
                                divider
                                row("mi_settings", "Channel settings") { page = "settings" }
                                divider
                                row("mi_bar_chart", "Statistics") { page = "stats" }
                            }
                        }
                    }
                    InfoSectionTitle(text: "Tools")
                    InfoCard {
                        if !room {
                            row("mi_search", "Search") { dismiss(); onSearch() }
                            divider
                        }
                        if mine || c?.adminLink != nil || c?.share == true {
                            row("coura_share", room ? "Share room" : "Share channel") { page = "share" }
                            divider
                        }
                        if !mine { voiceRow; divider }
                        row(c?.muted == true ? "ic_bell_off" : "ic_bell", c?.muted == true ? "ctx.channel.unmute" : "Mute") {
                            if var ch = c { ch.muted.toggle(); store.upsert(ch) }
                        }
                        divider
                        row("mo_gpp_good", room ? "Room fingerprint" : "Channel fingerprint") { page = "fingerprint" }
                        // Disguise my voice: in this channel's voice posts and private messages (Android
                        // VoiceDisguiseInfoRow; after the fingerprint for the creator, before Mute otherwise).
                        if mine { divider; voiceRow }
                    }
                    InfoSectionTitle(text: "Sensitive actions")
                    InfoCard {
                        row("coura_trash_sweep", "Clear content", danger: true) { confirmClear = true }
                        divider
                        if mine {
                            row("ic_delete_trash", room ? "Destroy the room now" : "Delete channel", danger: true) { confirmRemove = true }
                        } else {
                            row("mo_logout", room ? "Leave the room" : "Leave channel", danger: true) { confirmRemove = true }
                        }
                    }
                }
                .padding(.top, 8).padding(.bottom, 32)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(item: $page) { p in
            switch p {
            case "settings": ChannelSettingsView(channelId: channelId)
            case "members": ChannelMembersView(channelId: channelId)
            case "inbox": ChannelInboxView(channelId: channelId)
            case "dm": TeamChatView(channelId: channelId)
            case "stats": ChannelStatsView(channelId: channelId)
            case "share": ChannelShareView(channelId: channelId)
            case "fingerprint": ChannelFingerprintView(channelId: channelId)
            default: VoiceDisguiseView(convId: channelId)
            }
        }
        .fullScreenCover(isPresented: $showPicture) {
            if let img = ChannelPictures.image(c) { ProfilePhotoFullscreen(image: img, title: "Channel info", onDismiss: { showPicture = false }) }
        }
        .overlay {
            if confirmClear {
                ChannelClearDialog(channelId: channelId, creator: ChannelCreator.isMine(channelId)) { confirmClear = false }
            }
            if confirmRemove {
                DeleteConfirmDialog(title: mine ? (room ? "Destroy the room now" : "Delete channel") : (room ? "Leave the room" : "Leave channel"),
                                    message: mine ? (room ? "The room and all its messages will be destroyed for everyone, now. This cannot be undone."
                                                     : "The channel and its posts will disappear for all subscribers too. This cannot be undone.") : nil,
                                    confirmLabel: "Confirm", onCancel: { confirmRemove = false }) {
                    confirmRemove = false
                    Task {
                        if mine { await ChannelCreator.closeChannel(channelId) } else { await ChannelEngine.leave(channelId) }
                        ChannelSocialStore.shared.forget(channelId)
                        onRemoved()
                    }
                }
            }
        }
    }

    private var divider: some View { Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 58) }

    // "Disguise my voice" and the voice in force here, on two lines (Android VoiceDisguiseInfoRow).
    private var voiceRow: some View {
        let label: String = {
            switch VoiceDisguise.mode(for: channelId) { case VoiceDisguise.low: return "Low voice"; case VoiceDisguise.high: return "High voice"
                                                      case VoiceDisguise.whisper: return "Whispered voice"; default: return "Off" }
        }()
        return Button { page = "voice" } label: {
            HStack(spacing: 18) {
                Image("mo_record_voice_over").renderingMode(.template).resizable().frame(width: 22, height: 22).foregroundStyle(Palette.textMuted)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Disguise my voice").font(roboto(17)).foregroundStyle(Palette.textWhite)
                    Text(LocalizedStringKey(label)).font(roboto(15)).foregroundStyle(Palette.settingsSubText)
                }
                Spacer()
            }
            .padding(.horizontal, 18).padding(.vertical, 16).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("channelVoice")
    }

    private func switchRow(_ icon: String, _ label: LocalizedStringKey, _ on: Bool, _ set: @escaping (Bool) -> Void) -> some View {
        HStack(spacing: 18) {
            Image(icon).renderingMode(.template).resizable().frame(width: 22, height: 22).foregroundStyle(Palette.textMuted)
            Text(label).font(roboto(16)).foregroundStyle(Palette.textWhite)
            Spacer()
            CouraSwitch(isOn: Binding(get: { on }, set: set))
        }
        .padding(.horizontal, 18).padding(.vertical, 10)
    }

    private func row(_ icon: String, _ label: LocalizedStringKey, value: String? = nil, danger: Bool = false, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 18) {
                Image(icon).renderingMode(.template).resizable().frame(width: 22, height: 22)
                    .foregroundStyle(danger ? Palette.danger : Palette.textMuted)
                Text(label).font(roboto(16)).foregroundStyle(danger ? Palette.danger : Palette.textWhite)
                Spacer()
                // A count shown on the right, discreet, with an arrow (Android ChannelActionRow value).
                if let value {
                    Text(value).font(roboto(16)).foregroundStyle(Palette.textMuted)
                    Image("mi_keyboard_arrow_right").renderingMode(.template).resizable().frame(width: 22, height: 22)
                        .foregroundStyle(Palette.textMuted).offset(x: -12)
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 16).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// Channel settings (Android ChannelSettingsPage): its profile, its posts, its subscribers.
struct ChannelSettingsView: View {
    let channelId: String
    @ObservedObject var store = ChannelStore.shared
    @EnvironmentObject var account: Account
    @Environment(\.dismiss) private var dismiss
    @State private var editing: String?
    @State private var pickingPicture = false
    @State private var pictureItem: PhotosPickerItem?
    @State private var crop: UIImage?
    @State private var durations = false

    @State private var aboutLangs: [String: String] = [:]
    @State private var editingAboutLangs = false

    @State private var nameText = ""
    @State private var aboutText = ""
    @State private var loaded = false
    @State private var showPicture = false

    // Name or description differs from what is published (Android: the ✓ shows, leaving saves).
    private func changed(_ c: ChannelRec?) -> Bool {
        guard let c, loaded else { return false }
        return nameText != c.name || aboutText != c.about
    }
    private func saveInfo() {
        let c = store.channel(channelId)
        guard changed(c), !nameText.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let n = nameText, d = aboutText
        Task { await ChannelCreator.update(channelId) { $0.name = n; $0.about = d } }
    }

    var body: some View {
        let c = store.channel(channelId)
        let o = ChannelCreator.own(channelId)
        let room = c?.isRoom == true
        let hasPicture = ChannelPictures.image(c) != nil
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { saveInfo(); dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                Text(LocalizedStringKey(room ? "Room settings" : "Channel settings")).font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite).padding(.leading, 4)
                Spacer()
                if changed(c) && !nameText.trimmingCharacters(in: .whitespaces).isEmpty {
                    Button { saveInfo() } label: {
                        Image(systemName: "checkmark").font(.system(size: 19, weight: .semibold)).foregroundStyle(Palette.appAccent).frame(width: 48, height: 48)
                    }
                    .accessibilityIdentifier("saveInfo")
                }
            }
            .padding(.horizontal, 4).padding(.vertical, 8)
            .background(Palette.bgDark2.ignoresSafeArea(edges: .top))
            Rectangle().fill(Palette.border).frame(height: 1)
            ScrollView {
                VStack(spacing: 0) {
                    // Picture with the name beside it, the description below; a camera badge while
                    // there is no picture, a tap on the picture shows it full screen.
                    InfoCard {
                        HStack(spacing: 16) {
                            ChannelAvatarView(channel: c, name: c?.name ?? "", size: 76)
                                .overlay(alignment: .bottomTrailing) {
                                    if !hasPicture {
                                        Image(systemName: "camera.fill").font(.system(size: 12)).foregroundStyle(.white)
                                            .frame(width: 26, height: 26).background(Circle().fill(Palette.accentBlue))
                                            .onTapGesture { pickingPicture = true }
                                    }
                                }
                                .onTapGesture { if hasPicture { showPicture = true } else { pickingPicture = true } }
                            UnderlinedTextField(text: $nameText, hint: room ? "Room name" : "Channel name", maxLength: 64, size: 19, accent: true, multiline: false)
                        }
                        .padding(16)
                        divider
                        VStack(alignment: .leading, spacing: 0) {
                            Text("Description").font(roboto(13)).foregroundStyle(Palette.textMuted)
                            UnderlinedTextField(text: $aboutText, hint: "Description (optional)", maxLength: 512, size: 16, accent: false, multiline: true)
                            // Multilingual channel: the description in other languages, one line.
                            if c?.multiLang == true {
                                Button { aboutLangs = c?.aboutLangs ?? [:]; editingAboutLangs = true } label: {
                                    HStack(spacing: 4) {
                                        Text("Other languages").font(roboto(15)).foregroundStyle(Palette.appAccent)
                                        Spacer()
                                        Text((c?.aboutLangs ?? [:]).isEmpty ? String(localized: "None", bundle: AppLanguage.bundle) : String((c?.aboutLangs ?? [:]).count))
                                            .font(roboto(15)).foregroundStyle(Palette.textMuted)
                                        Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.textMuted)
                                    }
                                    .padding(.vertical, 6).padding(.top, 8).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 8)
                    }
                    .padding(.top, 16)
                    // A room: its picture, name and description only; the rest is fixed.
                    if !room {
                        InfoSectionTitle(text: "Channel type")
                        InfoCard {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Private").font(roboto(16)).foregroundStyle(Palette.textWhite)
                                Text("Only people with a link can join the channel.").font(roboto(13)).foregroundStyle(Palette.textMuted).lineSpacing(3)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16).padding(.vertical, 14)
                        }
                        InfoSectionTitle(text: "Posts")
                        InfoCard {
                            toggle("Channel in several languages", "Each post and the channel description can have one version per language; each subscriber sees the one of their app.", c?.multiLang ?? false) { on in
                                Task { await ChannelCreator.update(channelId) { $0.multiLang = on } }
                            }
                            divider
                            link("Post duration", retentionLabel(c?.retention ?? 3)) { ChannelDurationView(channelId: channelId) }
                        }
                        InfoSectionTitle(text: "Comments")
                        InfoCard {
                            toggle("Allow comments", nil, o?.commentsOpen ?? true) { on in Task { await ChannelCreator.setComments(channelId, open: on) } }
                            divider
                            link("Allow emoji reactions", (c?.reactionsOpen ?? true) ? "On" : "Off") { ChannelReactionsView(channelId: channelId) }
                        }
                        InfoSectionTitle(text: "Subscribers")
                        InfoCard {
                            toggle("Approve new subscribers", "People who open a link first ask to join, and read only once you accept them. Current subscribers are not affected.", o?.approve ?? false) { on in
                                Task { await ChannelCreator.setApproval(channelId, on: on) }
                            }
                            divider
                            toggle("Allow subscribers to share the channel", "Subscribers can share the permanent link, with its QR code. Combined with approval, everyone can invite and you choose who comes in.", c?.share ?? false) { on in
                                Task { await ChannelCreator.update(channelId) { $0.share = on } }
                            }
                            divider
                            toggle("Show the number of subscribers", "Subscribers see it under the channel name, and so does anyone opening a link to it.", c?.showSubs ?? false) { on in
                                Task { await ChannelCreator.update(channelId) { $0.showSubs = on } }
                            }
                            divider
                            link("Allow subscribers’ messages", (c?.allowDm ?? true) ? "On" : "Off") { ChannelDmSettingsView(channelId: channelId) }
                        }
                        // The administrators themselves, then how their posts show.
                        InfoSectionTitle(text: "Administrators")
                        InfoCard {
                            link("Administrators", "\((c?.admins ?? []).filter { $0.until == nil }.count)") { ChannelAdminsView(channelId: channelId) }
                            divider
                            toggle("Sign administrators’ posts", "Each administrator’s posts show the name you gave them. Otherwise they appear as the channel’s.", c?.sign ?? false) { on in
                                Task { await ChannelCreator.update(channelId) { $0.sign = on } }
                            }
                        }
                        InfoSectionTitle(text: "Content")
                        InfoCard {
                            toggle("Protect content", "Subscribers can no longer copy, save, share or forward posts. Screenshots are already blocked in COURA.", c?.protect ?? false) { on in
                                Task { await ChannelCreator.update(channelId) { $0.protect = on } }
                            }
                        }
                        // Not certified yet: the request goes to the COURA team, its text ready in the field.
                        if !isCertifiedChannel(channelId) {
                            InfoSectionTitle(text: "Certified channel")
                            InfoCard {
                                NavigationLink {
                                    TeamChatView(prefill: String(format: String(localized: "Hello, I would like my channel “%@” to be certified.", bundle: AppLanguage.bundle), c?.name ?? ""))
                                } label: {
                                    HStack {
                                        Text("Request certification").font(roboto(16)).foregroundStyle(Palette.textWhite)
                                        Spacer()
                                        Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.textMuted)
                                    }
                                    .padding(.horizontal, 16).padding(.vertical, 14).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                            Text(withCertificationLink(String(localized: "To get the certified channel badge. Your request goes to the COURA team. More details at courachat.org.", bundle: AppLanguage.bundle)))
                                .font(roboto(12)).foregroundStyle(Palette.textMuted).lineSpacing(3)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.vertical, 6)
                        }
                    }
                }
                .padding(.bottom, 28)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .onAppear {
            if !loaded, let c { nameText = c.name; aboutText = c.about; loaded = true }
        }
        .fullScreenCover(isPresented: $showPicture) {
            if let img = ChannelPictures.image(c) {
                // With edit and delete, as for a group (Android ProfilePhotoFullscreen isEditable).
                ProfilePhotoFullscreen(image: img, title: room ? "Room settings" : "Channel settings", editable: true, onDismiss: { showPicture = false },
                                       onEdit: { showPicture = false; pickingPicture = true },
                                       onDelete: { showPicture = false; Task { await ChannelCreator.update(channelId) { $0.picture = nil } } })
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .sheet(isPresented: $editingAboutLangs, onDismiss: {
            let kept = aboutLangs.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.value.isEmpty }
            Task { await ChannelCreator.update(channelId) { $0.aboutLangs = kept.isEmpty ? nil : kept } }
        }) { AboutLanguagesSheet(versions: $aboutLangs) }
        .toolbar(.hidden, for: .navigationBar)
        .photosPicker(isPresented: $pickingPicture, selection: $pictureItem, matching: .images)
        .onChange(of: pictureItem) { _, item in
            guard let item else { return }
            pictureItem = nil
            Task { if let d = try? await item.loadTransferable(type: Data.self), let img = UIImage(data: d) { crop = img } else { Toast.shared.show("⛔ Loading error") } }
        }
        .fullScreenCover(isPresented: Binding(get: { crop != nil }, set: { if !$0 { crop = nil } })) {
            if let src = crop {
                ProfilePhotoCropView(source: src, onCancel: { crop = nil }) { cropped in
                    crop = nil
                    guard let sk = account.privateKey() else { return }
                    Task { if !(await ChannelPictures.set(channelId, image: cropped, accountSk: sk)) { Toast.shared.show(String(localized: "Could not send the picture. Check your connection.", bundle: AppLanguage.bundle)) } }
                }
            }
        }
        .overlay {
            if let field = editing, let c {
                GroupTextDialog(title: field == "name" ? "Channel name" : "Description",
                                hint: field == "name" ? "Channel name" : "Description (optional)",
                                initial: field == "name" ? c.name : c.about, maxLength: field == "name" ? 64 : 512,
                                multiline: field != "name", onCancel: { editing = nil }) { value in
                    editing = nil
                    if field == "name" { if !value.isEmpty { Task { await ChannelCreator.update(channelId) { $0.name = value } } } }
                    else { Task { await ChannelCreator.update(channelId) { $0.about = value } } }
                }
            }
            if durations {
                DropdownMenuView(items: [("5", "24 hours"), ("4", "7 days"), ("1", "30 days"), ("2", "6 months"), ("3", "1 year"), ("0", "As long as possible")],
                                 onClose: { durations = false }) { id in
                    durations = false
                    if let code = Int(id) { Task { await ChannelCreator.update(channelId) { $0.retention = code } } }
                }
            }
        }
    }

    private func retentionLabel(_ code: Int) -> String {
        switch code { case 5: return "24 hours"; case 4: return "7 days"; case 1: return "30 days"; case 2: return "6 months"; case 3: return "1 year"; default: return "As long as possible" }
    }

    private var divider: some View { Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 16) }

    private func textRow(_ title: LocalizedStringKey, _ value: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(roboto(13)).foregroundStyle(Palette.textMuted)
                Text(LocalizedStringKey(value)).font(roboto(16)).foregroundStyle(Palette.textWhite).lineLimit(3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18).padding(.vertical, 12).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func link<D: View>(_ title: LocalizedStringKey, _ value: String, @ViewBuilder _ dest: () -> D) -> some View {
        NavigationLink { dest() } label: {
            HStack {
                Text(title).font(roboto(16)).foregroundStyle(Palette.textWhite)
                Spacer()
                Text(LocalizedStringKey(value)).font(roboto(15)).foregroundStyle(Palette.textMuted)
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.textMuted)
            }
            .padding(.horizontal, 16).padding(.vertical, 14).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func toggle(_ title: LocalizedStringKey, _ note: LocalizedStringKey?, _ on: Bool, _ set: @escaping (Bool) -> Void) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(roboto(16)).foregroundStyle(Palette.textWhite)
                if let note { Text(note).font(roboto(13)).foregroundStyle(Palette.textMuted).lineSpacing(3) }
            }
            Spacer(minLength: 12)
            CouraSwitch(isOn: Binding(get: { on }, set: set))
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .contentShape(Rectangle())
        .onTapGesture { set(!on) }
    }
}

// The channel's fingerprint (Android ChannelFingerprintModal): the same for every subscriber, to
// compare with the one the creator published elsewhere; a scan compares it with another phone's.
struct ChannelFingerprintView: View {
    let channelId: String
    @ObservedObject var store = ChannelStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var scanning = false
    private static let prefix = "coura://channel-fingerprint/"

    var body: some View {
        let c = store.channel(channelId)
        let room = c?.isRoom ?? false
        let fp = (try? couraChannelFingerprint(channelPkHex: channelId)) ?? ""
        let blocks = fp.split(separator: " ").map(String.init)
        let teal = Color(hex: 0x00a884)
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                Image("mo_gpp_good").renderingMode(.template).resizable().frame(width: 18, height: 18)
                    .foregroundStyle(Palette.textWhite).padding(.leading, 4)
                Text(room ? "Room fingerprint" : "Channel fingerprint").font(roboto(17, .semibold)).foregroundStyle(Palette.textWhite).padding(.leading, 6)
                Spacer()
                Button { scanning = true } label: {
                    Image(systemName: "qrcode.viewfinder").font(.system(size: 20)).foregroundStyle(Palette.textWhite).frame(width: 48, height: 48)
                }
            }
            .padding(.horizontal, 4).padding(.vertical, 8)
            .background(Palette.bgDark2)
            Rectangle().fill(Palette.border).frame(height: 1)
            ScrollView {
                VStack(spacing: 0) {
                    Text(c?.name ?? "").font(roboto(15, .semibold)).foregroundStyle(teal).multilineTextAlignment(.center).padding(.top, 8)
                    Text(ChannelCreator.isMine(channelId)
                         ? (room ? "Anyone can create a room with the same name and picture as yours, but not with this fingerprint. Give it to your participants outside the room (in person, by phone or in another conversation): by comparing it, they know they are in the right room."
                                 : "Anyone can create a channel with the same name and picture as yours, but not with this fingerprint. Publish it where your subscribers know you (website, social networks): by comparing it, they know they are on the right channel.")
                         : (room ? "Anyone can create a room with the same name and picture, but not with this fingerprint. To check you are in the right room, compare it with the one the creator gives you outside the room (in person, by phone or in another conversation)."
                                 : "Anyone can create a channel with the same name and picture. The fingerprint cannot be copied: it is the same for every subscriber of this channel. Compare it with the one the creator published elsewhere (website, social networks)."))
                        .font(roboto(13)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center).lineSpacing(5).padding(.top, 6)
                    // Same card as My profile: tap the code or "Scan" to scan another phone's.
                    ScanQrCard(qrSize: 190, enabled: !blocks.isEmpty, onScan: { scanning = true }) {
                        if !blocks.isEmpty { LogoQr(text: Self.prefix + blocks.joined()) }
                    }
                    .padding(.top, 20)
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                        ForEach(Array(blocks.enumerated()), id: \.offset) { _, b in
                            Text(b).font(mono(14, .bold)).kerning(1).foregroundStyle(teal)
                                .frame(maxWidth: .infinity).padding(.vertical, 10)
                                .background(RoundedRectangle(cornerRadius: 8).fill(teal.opacity(0.12)))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(teal.opacity(0.5), lineWidth: 1))
                        }
                    }
                    .padding(.top, 16)
                    Button { UIPasteboard.general.string = fp; Toast.shared.show("Code copied!") } label: {
                        HStack(spacing: 6) {
                            Image("coura_copy").renderingMode(.template).resizable().frame(width: 15, height: 15)
                            Text("Copy the code").font(roboto(13, .medium))
                        }
                        .foregroundStyle(teal).frame(maxWidth: .infinity).padding(.vertical, 8)
                    }
                    .padding(.top, 2)
                    if ChannelCreator.isMine(channelId) {
                        ShareLink(item: String(format: String(localized: room ? "Fingerprint of the room “%@” on COURA: %@" : "Fingerprint of the channel “%@” on COURA: %@",
                                                              bundle: AppLanguage.bundle), c?.name ?? "", fp)) {
                            HStack(spacing: 6) {
                                Image("coura_share").renderingMode(.template).resizable().frame(width: 16, height: 16)
                                Text("Share the fingerprint").font(roboto(14, .semibold))
                            }
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity).frame(height: 48)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Palette.accentBlue))
                        }
                        .padding(.top, 8)
                    }
                }
                .padding(24)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .fullScreenCover(isPresented: $scanning) {
            QrScannerView(onResult: { raw in
                scanning = false
                let ok = raw.replacingOccurrences(of: Self.prefix, with: "").trimmingCharacters(in: .whitespaces) == blocks.joined()
                Toast.shared.show(ok ? (room ? "✓ Fingerprint verified — this is the right room" : "✓ Fingerprint verified — this is the right channel")
                                     : (room ? "⚠ This QR code does not match this room" : "⚠ This QR code does not match this channel"))
            }, onDismiss: { scanning = false })
        }
    }
}

// Sharing the channel (Android ChannelShareModal): its permanent link and QR code.
struct ChannelShareView: View {
    let channelId: String
    @ObservedObject var store = ChannelStore.shared
    @State private var items: [Any]?
    @State private var links: [OwnLink] = []
    @State private var confirmChange = false
    @State private var refresh = 0
    @State private var forwarding = false

    private func shareTile(_ icon: String, _ label: LocalizedStringKey, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(icon).renderingMode(.template).resizable().frame(width: 20, height: 20)
                Text(label).font(roboto(13, .semibold)).lineLimit(1)
            }
            .foregroundStyle(Color(hex: 0x00a884))
            .frame(maxWidth: .infinity).padding(.vertical, 12)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Palette.border, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    var body: some View {
        let c = store.channel(channelId)
        // The creator's own, the one the creator sent an administrator, or the one members may share.
        let link = ChannelCreator.permanentLink(channelId) ?? c?.adminLink ?? (c?.share == true ? c?.shareLink : nil)
        VStack(spacing: 0) {
            PageHeader(title: c?.isRoom == true ? "Share room" : "Share channel")
            ScrollView {
                VStack(spacing: 0) {
                    let room = c?.isRoom == true
                    let mine = ChannelCreator.isMine(channelId)
                    Text(c?.name ?? "").font(roboto(18, .bold)).foregroundStyle(Palette.textWhite).multilineTextAlignment(.center)
                    // Only the creator changes the link; an administrator is told who can.
                    Text(LocalizedStringKey(room ? "Anyone who gets this link can join the room. If it spreads too far, change it."
                         : mine ? "Anyone who gets this link can join the channel. If it spreads too far, change it."
                         : "Anyone who gets this link can join the channel. If it spreads too far, the creator can change it."))
                        .font(roboto(13)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center).lineSpacing(5)
                        .padding(.top, 6)
                    if link != nil {
                        // A plain QR code on white (Android QRCodeView), not the profile's blue frame.
                        ZStack {
                            if let link, let img = QrBox.qrImage(link) { Image(uiImage: img).interpolation(.none).resizable() }
                        }
                        .padding(10).frame(width: 210, height: 210)
                        .background(RoundedRectangle(cornerRadius: 12).fill(.white))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Palette.border, lineWidth: 1))
                        .padding(.top, 20)
                        Text("Permanent link").font(roboto(12)).foregroundStyle(Palette.textMuted).padding(.top, 10)
                        // Share (other apps), forward inside COURA, or copy: three alike (Android ShareLinkTile).
                        HStack(spacing: 10) {
                            shareTile("coura_share", "Share") { if let link { items = [link] } }
                            shareTile("ic_forward", "Forward") { if link != nil { forwarding = true } }
                            shareTile("coura_copy", "Copy") { if let link { UIPasteboard.general.string = link; Toast.shared.show("Link copied") } }
                        }
                        .padding(.top, 14).padding(.bottom, 24)
                        if mine {
                            Button { confirmChange = true } label: {
                                Text("Change link").font(roboto(14, .medium)).foregroundStyle(Palette.danger).padding(.vertical, 10)
                            }
                            .padding(.bottom, 8)
                        }
                    }
                    // Temporary links: the creator and administrators only.
                    if mine || c?.iAmAdmin == true {
                        Divider().overlay(Palette.border).padding(.bottom, 8)
                        Button { newLink("timed", Int64(TrustedClock.now) + 86_400) } label: {
                            Text("New 24 h link").font(roboto(14, .medium)).foregroundStyle(Palette.appAccent)
                                .frame(maxWidth: .infinity).padding(.vertical, 10).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Button { newLink("single", 0) } label: {
                            Text("New single-use link").font(roboto(14, .medium)).foregroundStyle(Palette.appAccent)
                                .frame(maxWidth: .infinity).padding(.vertical, 10).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if mine {
                        let now = Int64(TrustedClock.now)
                        let active = links.filter { !$0.closed && $0.kind != "permanent" && ($0.expiresAt == 0 || $0.expiresAt > now) && $0.usedBy == nil }
                        if !active.isEmpty {
                            Text("Active links").font(roboto(13, .semibold)).foregroundStyle(Palette.textMuted)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 12)
                            ForEach(active, id: \.invitePk) { l in
                                HStack(spacing: 0) {
                                    Text(l.kind == "timed" ? "Link valid 24 h" : "Single-use link").font(roboto(14)).foregroundStyle(Palette.textWhite)
                                    Spacer()
                                    Button { if let s = ChannelCreator.linkString(channelId, l) { items = [s] } } label: {
                                        Image("coura_share").renderingMode(.template).resizable().frame(width: 18, height: 18)
                                            .foregroundStyle(Palette.textWhite).frame(width: 44, height: 44)
                                    }
                                    Button { Task { _ = await ChannelCreator.closeLink(channelId, invitePk: l.invitePk); load() } } label: {
                                        Text("Close").font(roboto(14, .medium)).foregroundStyle(Palette.danger).padding(.horizontal, 8).frame(height: 44)
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                }
                .padding(24)
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: Binding(get: { items != nil }, set: { if !$0 { items = nil } })) {
            ActivityView(items: items ?? []).presentationDetents([.medium, .large])
        }
        .fullScreenCover(isPresented: $forwarding) {
            ForwardView(items: [ForwardItem(text: ChannelCreator.permanentLink(channelId) ?? store.channel(channelId)?.adminLink ?? store.channel(channelId)?.shareLink ?? "")], onDismiss: { forwarding = false })
        }
        .onAppear(perform: load)
        .id(refresh)
        .overlay {
            if confirmChange {
                DeleteConfirmDialog(title: "Change link",
                                    message: store.channel(channelId)?.isRoom == true ? "The current link will stop working. Current participants keep their access."
                                                                                      : "The current link will stop working. Current subscribers keep their access.",
                                    confirmLabel: "Confirm", onCancel: { confirmChange = false }) {
                    confirmChange = false
                    guard let p = ChannelCreator.own(channelId)?.links.last(where: { $0.kind == "permanent" && !$0.closed }) else { return }
                    Task { _ = await ChannelCreator.closeLink(channelId, invitePk: p.invitePk, replace: true); load(); refresh += 1 }
                }
            }
        }
    }

    private func load() { links = ChannelCreator.own(channelId)?.links ?? [] }

    private func newLink(_ kind: String, _ expires: Int64) {
        Task {
            let made = ChannelCreator.isMine(channelId) ? await ChannelCreator.createLink(channelId, kind: kind, expiresAt: expires)
                                                        : await AdminLinks.create(channelId, kind: kind, expiresAt: expires)
            if let l = made { items = [l] }
            load()
        }
    }
}

// What the channel gets (Android ChannelStatsModal): subscribers, posts, comments, reactions.
// The reactions the channel offers (Android ChannelReactionsPage): up to eight, in the creator's order.
struct ChannelReactionsView: View {
    let channelId: String
    @ObservedObject var store = ChannelStore.shared
    @State private var chosen: [String] = []
    @State private var full = false

    // Android ChannelReactionsPage: the switch, then the emoji offered (1 to 8), "n / 8" red when full.
    var body: some View {
        let c = store.channel(channelId)
        let open = c?.reactionsOpen ?? true
        VStack(spacing: 0) {
            PageHeader(title: "Emoji reactions")
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("Allow emoji reactions").font(roboto(16)).foregroundStyle(Palette.textWhite)
                        Spacer()
                        CouraSwitch(isOn: Binding(get: { open }, set: { on in Task { await ChannelCreator.setReactions(channelId, open: on) } }))
                    }
                    .padding(.horizontal, 16).padding(.vertical, 14)
                    .contentShape(Rectangle())
                    .onTapGesture { Task { await ChannelCreator.setReactions(channelId, open: !open) } }
                    .background(RoundedRectangle(cornerRadius: 16).fill(Palette.infoCard))
                    .padding(.horizontal, 16).padding(.top, 8)
                    if open {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack {
                                Text("Available reactions").font(roboto(15, .semibold)).foregroundStyle(Palette.appAccent)
                                Spacer()
                                Text("\(chosen.count) / 8").font(roboto(13, full ? .bold : .regular)).foregroundStyle(full ? Palette.danger : Palette.textMuted)
                            }
                            .padding(.horizontal, 16).padding(.top, 14)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 4)], spacing: 4) {
                                ForEach(Reactions.choices, id: \.self) { e in
                                    let on = chosen.contains(e)
                                    Text(e).font(.system(size: 24)).frame(width: 44, height: 44)
                                        .background(RoundedRectangle(cornerRadius: 10).fill(on ? Palette.appAccent.opacity(0.22) : Color.clear))
                                        .onTapGesture { toggle(e, on: on) }
                                }
                            }
                            .padding(10)
                        }
                        .background(RoundedRectangle(cornerRadius: 16).fill(Palette.infoCard))
                        .padding(.horizontal, 16).padding(.top, 16)
                        Text("Subscribers can only react with the emoji you choose, 8 at most.").font(roboto(13)).foregroundStyle(Palette.textMuted)
                            .lineSpacing(3).padding(.horizontal, 32).padding(.top, 8)
                    }
                }
                .padding(.bottom, 28)
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { chosen = c.map { ChannelSocial.reactions($0) } ?? ChannelSocial.defaultReactions }
    }

    // At least one stays; a ninth only flashes the counter red.
    private func toggle(_ e: String, on: Bool) {
        if on && chosen.count > 1 { chosen.removeAll { $0 == e } }
        else if !on && chosen.count < 8 { chosen.append(e) }
        else if !on {
            full = true
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { full = false }
            return
        } else { return }
        let set = chosen
        Task { await ChannelCreator.update(channelId) { $0.reactionSet = set } }
    }
}

// How long posts last, on its own page (Android ChannelDurationPage).
struct ChannelDurationView: View {
    let channelId: String
    @ObservedObject var store = ChannelStore.shared
    @Environment(\.dismiss) private var dismiss
    private let choices: [(Int, LocalizedStringKey)] = [(5, "24 hours"), (4, "7 days"), (1, "30 days"), (2, "6 months"), (3, "1 year"), (0, "As long as possible")]
    var body: some View {
        let current = store.channel(channelId)?.retention ?? 3
        VStack(spacing: 0) {
            PageHeader(title: "Post duration")
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Applies to new posts: when it ends, they disappear from every phone and from servers.")
                        .font(roboto(13)).foregroundStyle(Palette.textMuted).lineSpacing(3).padding(.vertical, 16)
                    ForEach(choices, id: \.0) { code, label in
                        Button {
                            Task { await ChannelCreator.update(channelId) { $0.retention = code } }
                            dismiss()
                        } label: {
                            HStack(spacing: 16) {
                                ZStack {
                                    if current == code {
                                        Circle().fill(Palette.appAccent).frame(width: 22, height: 22)
                                        Circle().fill(.white).frame(width: 10, height: 10)
                                    } else {
                                        Circle().stroke(Color(hex: 0x8b949e), lineWidth: 2).frame(width: 20, height: 20)
                                    }
                                }
                                .frame(width: 22, height: 22)
                                Text(label).font(roboto(15)).foregroundStyle(Palette.textWhite)
                                Spacer()
                            }
                            .padding(.vertical, 14).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 24)
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }
}

// Creator: the current administrators (Android ChannelAdminsPage), named from the subscriber list.
struct ChannelAdminsView: View {
    let channelId: String
    @ObservedObject var store = ChannelStore.shared
    var body: some View {
        let admins = (store.channel(channelId)?.admins ?? []).filter { $0.until == nil }
        VStack(spacing: 0) {
            PageHeader(title: String(localized: "Administrators", bundle: AppLanguage.bundle) + " (\(admins.count))")
            ScrollView {
                VStack(spacing: 0) {
                    if admins.isEmpty {
                        Text("No administrators yet. Name one from the subscriber list.").font(roboto(14)).foregroundStyle(Palette.textMuted)
                            .lineSpacing(4).frame(maxWidth: .infinity, alignment: .leading).padding(20)
                    }
                    ForEach(admins, id: \.pk) { a in
                        HStack(spacing: 12) {
                            MemberAvatar(pk: a.pk, name: channelPseudonym(a.pk, channelId: channelId), size: 40)
                            Text((a.name ?? "").isEmpty ? channelPseudonym(a.pk, channelId: channelId) : a.name!)
                                .font(roboto(15)).foregroundStyle(Palette.textWhite)
                            Spacer()
                            Button { Task { await ChannelCreator.setAdmin(channelId, member: a.pk, admin: false) } } label: {
                                Text("Remove administrator").font(roboto(13, .semibold)).foregroundStyle(Palette.danger)
                            }
                        }
                        .padding(.horizontal, 20).padding(.vertical, 6)
                    }
                }
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }
}

// Blocked subscribers (Android ChannelBlockedPage): each can be unblocked.
struct ChannelBlockedView: View {
    let channelId: String
    @ObservedObject var store = ChannelStore.shared
    @State private var showAll = false
    var body: some View {
        let blocked = store.channel(channelId)?.blocked ?? []
        VStack(spacing: 0) {
            PageHeader(title: (store.channel(channelId)?.isRoom == true ? String(localized: "Blocked participants", bundle: AppLanguage.bundle)
                                                                           : String(localized: "Blocked subscribers", bundle: AppLanguage.bundle)) + " (\(blocked.count))")
            ScrollView {
                VStack(spacing: 0) {
                    // Android's note under the title: who is blocked, or what unblocking does.
                    let room = store.channel(channelId)?.isRoom == true
                    Group {
                        if blocked.isEmpty { Text(LocalizedStringKey(room ? "No blocked participant." : "No one is blocked.")) }
                        else { Text(LocalizedStringKey(room ? "An unblocked person can come back through a link to the room." : "Someone you unblock gets access to the channel again right away.")) }
                    }
                    .font(roboto(13)).foregroundStyle(Palette.textMuted).lineSpacing(3)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.vertical, 8)
                    ForEach(showAll ? blocked : Array(blocked.prefix(5)), id: \.self) { pk in
                        HStack(spacing: 12) {
                            ProfileAvatar(id: pk, name: channelPseudonym(pk, channelId: channelId), size: 40, fontSize: 14)
                            Text(channelPseudonym(pk, channelId: channelId)).font(roboto(15)).foregroundStyle(Palette.textWhite)
                            Spacer()
                            Button { Task { await ChannelCreator.unblock(channelId, member: pk) } } label: {
                                Text("Unblock").font(roboto(13, .semibold)).foregroundStyle(Palette.appAccent)
                            }
                        }
                        .padding(.horizontal, 16).padding(.vertical, 8)
                    }
                    if !showAll && blocked.count > 5 { ChannelSeeMoreRow(hidden: blocked.count - 5) { showAll = true } }
                }
            }
        }
        .background(Palette.infoPage.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }
}

// The languages of a post (Android PostLanguagesDialog): its own language, and the same post in
// others; each subscriber sees the one of their app.
struct PostLanguagesSheet: View {
    @Binding var mainLang: String
    @Binding var versions: [String: String]
    @Environment(\.dismiss) private var dismiss
    @State private var adding = false
    static let codes = ["fr", "en", "es", "de", "pt", "ar", "ru", "zh", "hi", "it", "nl", "tr", "ja", "ko", "sw", "pl", "uk", "fa", "id", "vi"]
    static func name(_ code: String) -> String { AppLanguage.locale.localizedString(forLanguageCode: code)?.capitalized ?? code }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Language of the post", selection: $mainLang) {
                        ForEach(Self.codes, id: \.self) { Text(Self.name($0)).tag($0) }
                    }
                } footer: {
                    Text("Write the same post in other languages: each subscriber sees it in the language of their phone.")
                }
                ForEach(versions.keys.sorted(), id: \.self) { code in
                    Section(Self.name(code)) {
                        TextField(String(format: String(localized: "Text in %@", bundle: AppLanguage.bundle), Self.name(code)),
                                  text: Binding(get: { versions[code] ?? "" }, set: { versions[code] = $0 }), axis: .vertical)
                            .lineLimit(2...8)
                        Button(role: .destructive) { versions[code] = nil } label: { Text("Delete") }
                    }
                }
                Section {
                    Menu {
                        ForEach(Self.codes.filter { $0 != mainLang && versions[$0] == nil }, id: \.self) { c in
                            Button(Self.name(c)) { versions[c] = "" }
                        }
                    } label: { Text("+ Add a language") }
                }
            }
            .navigationTitle(String(localized: "Languages of the post", bundle: AppLanguage.bundle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button { dismiss() } label: { Text("OK") } } }
        }
    }
}

// Subscribers' private messages (Android ChannelDmSettingsPage): allowed or not, voice messages,
// and the name of the button subscribers tap.
struct ChannelDmSettingsView: View {
    let channelId: String
    @ObservedObject var store = ChannelStore.shared
    @State private var naming = false

    var body: some View {
        let c = store.channel(channelId)
        let allowed = c?.allowDm ?? true
        let fallback = isOfficialChannel(channelId) ? String(localized: "Write to the team", bundle: AppLanguage.bundle)
                                                    : String(localized: "Write to the creator", bundle: AppLanguage.bundle)
        VStack(spacing: 0) {
            PageHeader(title: "Allow subscribers’ messages")
            ScrollView {
                VStack(spacing: 0) {
                    InfoCard {
                        row("Allow subscribers’ messages", "Subscribers can write to you privately, under their pseudonym. Only you read these messages.", allowed) { on in
                            Task { await ChannelCreator.update(channelId) { $0.allowDm = on } }
                        }
                        if allowed {
                            Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 16)
                            row("Allow voice messages from subscribers", "Subscribers can send you voice messages in private.", c?.dmVoice ?? false) { on in
                                Task { await ChannelCreator.update(channelId) { $0.dmVoice = on } }
                            }
                            Rectangle().fill(Palette.border.opacity(0.6)).frame(height: 0.5).padding(.leading, 16)
                            Button { naming = true } label: {
                                HStack(spacing: 4) {
                                    Text("Button name").font(roboto(16)).foregroundStyle(Palette.textWhite)
                                    Spacer(minLength: 8)
                                    Text((c?.dmLabel ?? "").isEmpty ? fallback : (c?.dmLabel ?? "")).font(roboto(15)).foregroundStyle(Palette.textMuted).lineLimit(1)
                                    Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.textMuted)
                                }
                                .padding(.horizontal, 16).padding(.vertical, 14).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.top, 8)
                }
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .overlay {
            if naming {
                GroupTextDialog(title: "Button name", hint: LocalizedStringKey(fallback), initial: c?.dmLabel ?? "", maxLength: 30,
                                note: LocalizedStringKey(String(format: String(localized: "The name of the button subscribers use to write to you in private. Leave empty for “%@”.", bundle: AppLanguage.bundle), fallback)),
                                onCancel: { naming = false }) { value in
                    naming = false
                    Task { await ChannelCreator.update(channelId) { $0.dmLabel = value.isEmpty ? nil : value } }
                }
            }
        }
    }

    private func row(_ title: LocalizedStringKey, _ note: LocalizedStringKey, _ on: Bool, _ set: @escaping (Bool) -> Void) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(roboto(16)).foregroundStyle(Palette.textWhite)
                Text(note).font(roboto(13)).foregroundStyle(Palette.textMuted).lineSpacing(3)
            }
            Spacer(minLength: 12)
            CouraSwitch(isOn: Binding(get: { on }, set: set))
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .contentShape(Rectangle())
        .onTapGesture { set(!on) }
    }
}

// The channel's description in other languages (Android "Other languages" under the description).
struct AboutLanguagesSheet: View {
    @Binding var versions: [String: String]
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                ForEach(versions.keys.sorted(), id: \.self) { code in
                    Section(PostLanguagesSheet.name(code)) {
                        TextField("", text: Binding(get: { versions[code] ?? "" }, set: { versions[code] = String($0.prefix(512)) }), axis: .vertical)
                            .lineLimit(2...6)
                        Button(role: .destructive) { versions[code] = nil } label: { Text("Delete") }
                    }
                }
                Section {
                    Menu {
                        ForEach(PostLanguagesSheet.codes.filter { versions[$0] == nil }, id: \.self) { c in
                            Button(PostLanguagesSheet.name(c)) { versions[c] = "" }
                        }
                    } label: { Text("+ Add a language") }
                }
            }
            .navigationTitle(String(localized: "Other languages", bundle: AppLanguage.bundle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button { dismiss() } label: { Text("OK") } } }
        }
    }
}

// Android UnderlinedField: plain text on a line, the line in the accent color for the name or while
// typing; the hint while empty; a capital at the start of each sentence.
struct UnderlinedTextField: View {
    @Binding var text: String
    let hint: LocalizedStringKey
    let maxLength: Int
    let size: CGFloat
    let accent: Bool
    let multiline: Bool
    @FocusState private var focused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField("", text: $text, prompt: Text(hint).foregroundColor(Palette.textMuted), axis: multiline ? .vertical : .horizontal)
                .font(roboto(size)).foregroundStyle(Palette.textWhite).tint(Palette.appAccent)
                .lineLimit(multiline ? 1...8 : 1...1)
                .textInputAutocapitalization(.sentences)
                .focused($focused)
                .padding(.vertical, 6)
                .onChange(of: text) { _, v in if v.count > maxLength { text = String(v.prefix(maxLength)) } }
            Rectangle().fill(accent || focused ? Palette.appAccent : Palette.textMuted.opacity(0.6)).frame(height: accent || focused ? 2 : 1)
        }
    }
}

// Writing to the creator, or the creator's inbox (Android DmWideButton): a wide pale-accent button
// with the envelope, the label and the unread count.
struct DmWideButton: View {
    let label: String
    let unread: Int
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let tint = scheme == .dark ? Palette.textWhite : Palette.appAccent
        Button(action: action) {
            HStack(spacing: 8) {
                Image("mi_mail").renderingMode(.template).resizable().frame(width: 20, height: 20)
                Text(label).font(roboto(15, .semibold))
                if unread > 0 {
                    Text(unread > 99 ? "99+" : String(unread)).font(roboto(11, .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 1).background(Capsule().fill(Palette.accentBlue))
                }
            }
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity).padding(.horizontal, 16).padding(.vertical, 13)
            .background(RoundedRectangle(cornerRadius: 14).fill(Palette.appAccent.opacity(0.18)))
        }
        .buttonStyle(.plain)
    }
}
