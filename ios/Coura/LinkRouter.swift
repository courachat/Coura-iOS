import SwiftUI

// COURA links (Android CouraLink): https://link.courachat.org/<type>/<code>, or the older
// coura://<type>/<code>; "add" (an ID), "call" (a call link), "join" and "invite".
enum CouraLink {
    static let host = "link.courachat.org"

    static func strip(_ raw: String, type: String) -> String? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["coura://\(type)/", "https://\(host)/\(type)/", "https://link.coura-app.org/\(type)/"]
        where t.lowercased().hasPrefix(prefix.lowercased()) {
            return String(t.dropFirst(prefix.count))
        }
        return nil
    }

    static func isType(_ raw: String, _ type: String) -> Bool { strip(raw, type: type) != nil }

    // https://<any host>/invite/<code> or /add/<ID>/…, as our own link (Android PastedLink): for
    // when our domain is unreachable and a link was copied from a mirror.
    static func fromMirror(_ raw: String) -> String? {
        guard let u = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = u.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let h = u.host, !h.isEmpty else { return nil }
        let parts = u.path.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts[0] == "invite" || parts[0] == "add" else { return nil }
        return "https://\(host)/" + parts.joined(separator: "/")
    }

    // A message that is only one link, shown as a card (Android "standalone" links).
    static func standalone(_ text: String) -> (type: String, link: String)? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.contains(" "), !t.contains("\n") else { return nil }
        for type in ["call", "invite", "add", "join"] where isType(t, type) { return (type, t) }
        return nil
    }
}

// A decoded call link (Android DecodedCallLink).
struct DecodedCallLink {
    let hostAlias: String
    let roomId: String
    let requiresApproval: Bool
    let callType: String
    let anchorId: String?
    let createdAt: Int64
    var isExpired: Bool { createdAt > 0 && Int64(TrustedClock.now * 1000) - createdAt > 86_400_000 }

    init?(_ raw: String) {
        let code = (CouraLink.strip(raw, type: "call") ?? raw).trimmingCharacters(in: .whitespaces)
        var b64 = code.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64), let s = String(data: data, encoding: .utf8) else { return nil }
        let p = s.components(separatedBy: "|")
        guard p.count >= 3, !p[0].isEmpty, !p[1].isEmpty else { return nil }
        hostAlias = p[0].uppercased(); roomId = p[1]; requiresApproval = p[2] == "1"
        callType = p.count > 3 ? p[3] : "audio"
        anchorId = p.count > 4 && !p[4].isEmpty ? p[4] : nil
        createdAt = p.count > 5 ? Int64(p[5]) ?? 0 : 0
    }
}

// Opening links and the call link handshake (Android MainActivity deep links + CallLinkManager):
// a call link is checked (expiry), confirmed ("Join this call?"), then joined at once or asked to
// its host when it needs approval.
@MainActor
final class CallLinkSignals: ObservableObject {
    static let shared = CallLinkSignals()
    @Published var confirm: DecodedCallLink?
    @Published var waiting: (host: String, roomId: String)?
    @Published var incoming: (from: String, roomId: String, callType: String)?
    @Published var openChat: String?
    // A one-time link waiting for "Connect" (Android InviteUi.pendingDeepLink).
    @Published var pendingInvite: String?
    // A channel link waiting for its join screen.
    @Published var pendingChannel: String?
    // "Write to the team" from outside the app (the website's contact page, Android handleLink).
    @Published var openTeam = false
    private var pendingHosts: [String: String] = [:]

    func open(_ url: URL) { open(url.absoluteString) }

    func open(_ raw: String) {
        // https://link.courachat.org/team, or coura://team from its fallback page.
        let low = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if low == "coura://team" || low.hasPrefix("coura://team/") || low.hasPrefix("coura://team?")
            || ["https://link.courachat.org/team", "http://link.courachat.org/team"].contains(where: { low == $0 || low.hasPrefix($0 + "/") || low.hasPrefix($0 + "?") }) {
            openTeam = true; return
        }
        if let code = CouraLink.strip(raw, type: "add") {
            let id = code.split(separator: "/").first.map(String.init)?.uppercased() ?? ""
            // My own ID: nothing opens (Android qr_own_code).
            if !id.isEmpty, id == GroupCallEngine.shared.identity?.id {
                Toast.shared.show(String(localized: "⚠ This is your own QR code, not a contact's", bundle: AppLanguage.bundle)); return
            }
            // The key does not match the ID (Android link_bad_format).
            if Messenger.pinFromCode(code) == false {
                Toast.shared.show(String(localized: "✗ Invalid format (e.g. KP9-RUJ-RWW)", bundle: AppLanguage.bundle)); return
            }
            if !id.isEmpty { openChat = id }
            return
        }
        if CouraLink.isType(raw, "call") { openCall(raw); return }
        if CouraLink.isType(raw, "invite") { pendingInvite = raw; return }
        if CouraLink.isType(raw, "join") { GroupJoin.shared.open(raw); return }
        // Channel links carry everything after "#" (CHANNELS §3.2).
        if raw.lowercased().hasPrefix("https://link.courachat.org/channel#") || raw.lowercased().hasPrefix("https://link.courachat.org/room#")
            || raw.lowercased().hasPrefix("coura://channel") || raw.lowercased().hasPrefix("coura://room") {
            pendingChannel = raw; return
        }
        if let u = URL(string: raw), u.scheme == "https" || u.scheme == "http" { UIApplication.shared.open(u) }
    }

    private func openCall(_ raw: String) {
        // Tor: call links are blocked too, before anything is asked or sent (Android).
        if TorService.enabled { Toast.shared.show(String(localized: "🧅 Calls unavailable with Tor, to keep your IP hidden", bundle: AppLanguage.bundle)); return }
        guard let d = DecodedCallLink(raw) else { Toast.shared.show(String(localized: "Invalid call link", bundle: AppLanguage.bundle)); return }
        let me = GroupCallEngine.shared.identity?.id
        if d.hostAlias != me {
            if d.isExpired { Toast.shared.show(String(localized: "⚠ This call link has expired", bundle: AppLanguage.bundle)); return }
            confirm = d
        } else {
            join(d)
        }
    }

    func join(_ d: DecodedCallLink) {
        confirm = nil
        guard let me = GroupCallEngine.shared.identity?.id else { return }
        let title = String(localized: "Call via link", bundle: AppLanguage.bundle)
        if d.hostAlias == me {
            if CallLinks.shared.link(d.roomId) != nil { GroupCallEngine.shared.join(d.roomId, type: d.callType, title: title) }
            else { Toast.shared.show(String(localized: "Couldn't join this call", bundle: AppLanguage.bundle)) }
            return
        }
        if d.requiresApproval {
            pendingHosts[d.roomId] = d.hostAlias
            waiting = (d.hostAlias, d.roomId)
            Task { await send(d.hostAlias, ["type": "call-link-request", "groupId": d.roomId, "callType": d.callType]) }
            return
        }
        ensureGuestRoom(d.roomId, host: d.hostAlias, type: d.callType)
        GroupCallEngine.shared.join(d.roomId, type: d.callType, title: title)
    }

    // My own copy of someone else's room: its host and me (ensureLocalVirtualGroup).
    private func ensureGuestRoom(_ roomId: String, host: String, type: String) {
        guard let me = GroupCallEngine.shared.identity?.id else { return }
        if var r = CallLinks.shared.link(roomId) {
            var m = r.members ?? [host]
            if !m.contains(me) { m.append(me) }
            r.members = m
            CallLinks.shared.update(r)
        } else {
            CallLinks.shared.addGuest(CallLinkRecord(roomId: roomId, name: CallLinks.unnamed, callType: type, requiresApproval: false,
                                                     anchorId: nil, createdAt: 0, validated: false, members: [host, me], hostId: host))
        }
    }

    // Uses a one-time link, then says how it went (InviteUi.scanAndReport).
    func connect(_ link: String) {
        pendingInvite = nil
        Task {
            let r = await LinkEngine.shared.scan(link)
            let text: String
            switch r {
            case .sent(_, let published): text = published ? "✓ Request sent, waiting for a reply" : "✓ Request saved, it will be sent once you're back online"
            case .alreadyUsed: text = "You already used this invitation"
            case .own: text = "⚠ This is your own invitation QR code"
            case .invalid: text = "⚠ Invalid invitation link"
            case .failed: text = "⚠ Couldn't use this link"
            }
            Toast.shared.show(String(localized: String.LocalizationValue(text), bundle: AppLanguage.bundle))
        }
    }

    func cancelWaiting() {
        guard let w = waiting else { return }
        waiting = nil
        Task { await send(w.host, ["type": "call-link-cancel", "groupId": w.roomId]) }
    }

    func accept() {
        guard let r = incoming else { return }
        incoming = nil
        if var link = CallLinks.shared.link(r.roomId) {
            var m = link.members ?? [GroupCallEngine.shared.identity?.id ?? ""]
            if !m.contains(r.from) { m.append(r.from) }
            link.members = m
            CallLinks.shared.update(link)
        }
        Task { await send(r.from, ["type": "call-link-approved", "groupId": r.roomId, "callType": r.callType]) }
    }

    func deny() {
        guard let r = incoming else { return }
        incoming = nil
        Task { await send(r.from, ["type": "call-link-denied", "groupId": r.roomId]) }
    }

    func handle(from: String, payload p: [String: Any]) {
        let type = p["type"] as? String ?? ""
        guard let roomId = p["groupId"] as? String, !roomId.isEmpty else { return }
        let now = Int64(TrustedClock.now * 1000)
        let ts = (p["ts"] as? NSNumber)?.int64Value ?? now
        guard now - ts <= 30_000 else { return }
        switch type {
        case "call-link-request":
            guard CallLinks.shared.link(roomId)?.hostId == nil, CallLinks.shared.link(roomId) != nil else { return }
            incoming = (from, roomId, p["callType"] as? String ?? "audio")
        case "call-link-approved":
            // Only the host a request actually went to may approve it: without a request waiting
            // for this room, an approval is ignored (it would join a call nobody asked for).
            guard let host = pendingHosts[roomId], host == from else { return }
            pendingHosts[roomId] = nil
            waiting = nil
            let callType = p["callType"] as? String ?? "audio"
            ensureGuestRoom(roomId, host: from, type: callType)
            GroupCallEngine.shared.join(roomId, type: callType, title: String(localized: "Call via link", bundle: AppLanguage.bundle))
        case "call-link-denied":
            pendingHosts[roomId] = nil
            waiting = nil
            Toast.shared.show(String(localized: "⚠ Request declined by the host", bundle: AppLanguage.bundle))
        case "call-link-cancel":
            if incoming?.roomId == roomId { incoming = nil }
        default: break
        }
    }

    private func send(_ to: String, _ body: [String: Any]) async {
        guard let me = GroupCallEngine.shared.identity else { return }
        var payload = body
        payload["from"] = me.id; payload["to"] = to; payload["ts"] = Int64(TrustedClock.now * 1000)
        _ = try? await Messenger.sendPayload(payload, to: to, myPubkeyHex: me.pub, privkey: me.sk, relays: RelayPool())
    }
}

// The link dialogs above everything: "Join this call?", waiting for the host, a join request.
struct LinkOverlays: View {
    @ObservedObject var links = CallLinkSignals.shared
    @ObservedObject var linkEngine = LinkEngine.shared
    var body: some View {
        ZStack {
            if let d = links.confirm {
                MaterialAlert(title: "Join this call?", confirm: "Join", titleSize: 17, onDismiss: { links.confirm = nil },
                              onConfirm: { links.join(d) }) {
                    Text(d.callType == "video" ? "This link opens a video call. Your microphone and camera turn on as soon as you join."
                         : "This link opens an audio call. Your microphone turns on as soon as you join.")
                        .font(roboto(14)).foregroundStyle(Palette.textMuted).lineSpacing(4)
                }
            }
            if let r = linkEngine.requests.first {
                MaterialAlert(title: "Connection request", confirm: "Accept", dismiss: "Decline", titleSize: 17,
                              onDismiss: { linkEngine.decline(r.tag) }, onConfirm: { linkEngine.approve(r.tag) }) {
                    Text(String(format: String(localized: "\"%@\" used your QR code or invitation link and wants to connect with you.\n\nThis is the name the person chose: it does not prove who they are.", bundle: AppLanguage.bundle),
                                r.name.isEmpty ? "?" : r.name))
                        .font(roboto(14)).foregroundStyle(Palette.textMuted).lineSpacing(4)
                }
            }
            if let link = links.pendingInvite {
                let name = AccountSpace.current.defaults.string(forKey: "coura.linkDisplayName") ?? ""
                MaterialAlert(title: "Connect with this link?", confirm: "Connect", titleSize: 17, onDismiss: { links.pendingInvite = nil },
                              onConfirm: { links.connect(link) }) {
                    Text(name.isEmpty ? String(localized: "The person who created this link will be able to message you. Your ID isn't shared with them.", bundle: AppLanguage.bundle)
                         : String(format: String(localized: "The person who created this link will get your name \"%@\", never your ID.", bundle: AppLanguage.bundle), name))
                        .font(roboto(14)).foregroundStyle(Palette.textMuted).lineSpacing(4)
                }
            }
            if links.waiting != nil {
                ZStack {
                    Color.black.opacity(0.7).ignoresSafeArea()
                    VStack(spacing: 0) {
                        ProgressView().tint(Palette.accentBlue).scaleEffect(1.3).frame(width: 32, height: 32)
                        Text("Waiting for approval…").font(roboto(15, .medium)).foregroundStyle(Palette.textWhite).padding(.top, 14)
                        Button { links.cancelWaiting() } label: { Text("Cancel").font(roboto(14)).foregroundStyle(Palette.textMuted) }
                            .padding(.top, 16)
                    }
                    .padding(24).frame(maxWidth: .infinity)
                    .background(RoundedRectangle(cornerRadius: 20).fill(Palette.dialogBg))
                    .padding(.horizontal, 40)
                }
            }
            if let r = links.incoming {
                ZStack {
                    Color.black.opacity(0.5).ignoresSafeArea()
                    VStack(spacing: 0) {
                        ProfileAvatar(id: r.from, size: 56)
                        Text(r.from).font(roboto(15, .semibold)).foregroundStyle(Palette.textWhite).padding(.top, 12)
                        Text("wants to join your call").font(roboto(13)).foregroundStyle(Palette.textMuted).padding(.top, 4)
                        HStack(spacing: 10) {
                            Button { links.deny() } label: {
                                Text("Decline").font(roboto(14, .medium)).foregroundStyle(Palette.textWhite)
                                    .frame(maxWidth: .infinity).frame(height: 44).background(RoundedRectangle(cornerRadius: 12).fill(Palette.surfaceBg2))
                            }
                            Button { links.accept() } label: {
                                Text("Accept").font(roboto(14, .medium)).foregroundStyle(.white)
                                    .frame(maxWidth: .infinity).frame(height: 44).background(RoundedRectangle(cornerRadius: 12).fill(Palette.accentBlue))
                            }
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 20)
                    }
                    .padding(24)
                    .background(RoundedRectangle(cornerRadius: 20).fill(Palette.dialogBg))
                    .padding(.horizontal, 40)
                }
            }
        }
    }
}

// A message that is only a call link: a card with "Join the call" (Android StandaloneCallLinkCard).
struct CallLinkCard: View {
    let link: String
    let sent: Bool
    @State private var name: String?
    var body: some View {
        let d = DecodedCallLink(link)
        let video = d?.callType == "video"
        VStack(spacing: 0) {
            Image(video ? "ic_videocam" : "ic_calls").renderingMode(.template).resizable().frame(width: 28, height: 28)
                .foregroundStyle(Palette.accentBlue)
                .frame(width: 56, height: 56)
                .background(Circle().fill(sent ? Color.white.opacity(0.9) : Palette.accentBlue.opacity(0.2)))
            Text(name ?? String(localized: video ? "Video call" : "Voice call", bundle: AppLanguage.bundle))
                .font(roboto(14, .semibold)).foregroundStyle(sent ? .white : Palette.textWhite).padding(.top, 10)
            (video ? Text("COURA video call invitation") : Text("COURA voice call invitation")).font(roboto(11, .semibold))
                .foregroundStyle(sent ? Color.white.opacity(0.7) : Palette.textMuted).padding(.top, 6)
            Text("Valid for 24h").font(roboto(11)).foregroundStyle(sent ? Color.white.opacity(0.7) : Palette.textMuted)
            Button { CallLinkSignals.shared.open(link) } label: {
                Text("Join the call").font(roboto(13, .semibold)).foregroundStyle(sent ? Palette.appAccent : .white)
                    .frame(maxWidth: .infinity).frame(height: 40)
                    .background(RoundedRectangle(cornerRadius: 10).fill(sent ? Color.white : Palette.appAccent))
            }
            .buttonStyle(.plain)
            .padding(.top, 12)
        }
        .frame(minWidth: 220, maxWidth: 260)
        .task {
            // The name of the call: kept once known, else read from the link's anchor.
            guard let d, name == nil else { return }
            let key = "coura.callname." + d.roomId
            if let n = AccountSpace.current.defaults.string(forKey: key) { name = n; return }
            if let r = CallLinks.shared.link(d.roomId), r.name != CallLinks.unnamed { name = r.name; return }
            guard let anchor = d.anchorId else { return }
            for delay: UInt64 in [0, 3, 6] {
                if delay > 0 { try? await Task.sleep(nanoseconds: delay * 1_000_000_000) }
                let events = await RelayPool().query(["ids": [anchor], "kinds": [CallLinks.kindAnchor]])
                if let content = events.first?["content"] as? String,
                   let o = try? JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any] {
                    if let n = o["name"] as? String, !n.isEmpty, n != CallLinks.unnamed {
                        name = n; AccountSpace.current.defaults.set(n, forKey: key)
                    }
                    return
                }
            }
        }
    }
}

// A message that is only a group invitation (Android GroupInviteCard / StandaloneGroupLinkCard): the
// group's avatar and name, "COURA group invitation", "Join the group" holding the link (never shown
// as is). invited: the "groupId::name::link" form, which says "I invite you to join …".
struct GroupLinkCard: View {
    let link: String
    let sent: Bool
    var groupId: String? = nil
    var knownName: String? = nil
    var invited = false
    @State private var fetched: String?
    var body: some View {
        let d = DecodedGroupJoin(link)
        let gid = groupId ?? d?.groupId ?? link
        let cached = GroupJoin.shared.groups?.group(gid)?.name
        let name = knownName ?? fetched ?? cached ?? String(localized: "Group invitation", bundle: AppLanguage.bundle)
        VStack(spacing: 0) {
            ProfileAvatar(id: gid, name: name, size: 56, fontSize: 18, isGroup: true)
            Text(invited ? String(format: String(localized: "I invite you to join \"%@\" on COURA", bundle: AppLanguage.bundle), name) : name)
                .font(roboto(14, invited ? .regular : .semibold)).multilineTextAlignment(.center)
                .foregroundStyle(sent ? .white : Palette.textWhite).padding(.top, 10)
            Text("COURA group invitation").font(roboto(11, .semibold))
                .foregroundStyle(sent ? Color.white.opacity(0.7) : Palette.textMuted).padding(.top, 6)
            Button { CallLinkSignals.shared.open(link) } label: {
                Text("Join the group").font(roboto(13, .semibold)).foregroundStyle(sent ? Palette.appAccent : .white)
                    .frame(maxWidth: .infinity).frame(height: 40)
                    .background(RoundedRectangle(cornerRadius: 10).fill(sent ? Color.white : Palette.appAccent))
            }
            .buttonStyle(.plain)
            .padding(.top, 12)
        }
        .frame(minWidth: 220, maxWidth: 260)
        .task {
            // The name, once, from the link's anchor when this phone does not know the group.
            guard knownName == nil, cached == nil, fetched == nil, let anchor = d?.anchorId else { return }
            let events = await RelayPool().query(["ids": [anchor], "kinds": [CallLinks.kindAnchor]])
            if let content = events.first?["content"] as? String,
               let o = try? JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any],
               let n = o["name"] as? String, !n.isEmpty { fetched = n }
        }
    }

    // "groupId::name::link" (Android's group_invite message, also when pasted as text).
    static func parts(_ text: String) -> (String, String, String)? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let p = t.components(separatedBy: "::")
        guard p.count >= 3 else { return nil }
        let link = p[2...].joined(separator: "::")
        guard CouraLink.isType(link, "join"), !link.contains(" "), !link.contains("\n") else { return nil }
        return (p[0], p[1].isEmpty ? String(localized: "Group", bundle: AppLanguage.bundle) : p[1], link)
    }
}

// A message that is only an "add" or "invite" link (Android StandaloneInviteLinkCard).
struct InviteLinkCard: View {
    let link: String
    let sent: Bool
    let senderName: String
    var showValidity = true
    var body: some View {
        VStack(spacing: 0) {
            Image("mi_link").renderingMode(.template).resizable().frame(width: 28, height: 28).foregroundStyle(Palette.accentBlue)
                .frame(width: 56, height: 56)
                .background(Circle().fill(sent ? Color.white.opacity(0.9) : Palette.accentBlue.opacity(0.2)))
            Text("Invitation link").font(roboto(14, .semibold)).foregroundStyle(sent ? .white : Palette.textWhite).padding(.top, 10)
            Text(sent ? String(localized: "Join me on COURA", bundle: AppLanguage.bundle)
                 : String(format: String(localized: "%@ invited you to chat on COURA", bundle: AppLanguage.bundle), senderName))
                .font(roboto(13, .semibold)).multilineTextAlignment(.center)
                .foregroundStyle(sent ? Color.white.opacity(0.85) : Palette.textWhite).padding(.top, 6)
            if showValidity {
                Text("Valid 24h · single use").font(roboto(11)).foregroundStyle(sent ? Color.white.opacity(0.7) : Palette.textMuted)
            }
            Button { CallLinkSignals.shared.open(link) } label: {
                Text("Join").font(roboto(13, .semibold)).foregroundStyle(sent ? Palette.appAccent : .white)
                    .frame(maxWidth: .infinity).frame(height: 40)
                    .background(RoundedRectangle(cornerRadius: 10).fill(sent ? Color.white : Palette.appAccent))
            }
            .buttonStyle(.plain)
            .padding(.top, 12)
        }
        .frame(minWidth: 220, maxWidth: 260)
    }
}

// Links in a message, clickable (Android LinkifiedText): web addresses and COURA links,
// underlined; a COURA link opens in the app (see the openURL action in ContentView).
// Android LINK_REGEX: full http/https/coura addresses, e-mail addresses, and bare domains with a
// known ending only (so "M. Dupont" is never a link).
private let commonTlds = ["com", "org", "net", "edu", "gov", "mil", "int", "info", "biz", "name", "pro",
    "co", "io", "dev", "app", "me", "tv", "xyz", "online", "tech", "ai", "shop",
    "store", "blog", "cloud", "site", "club",
    "fr", "de", "uk", "us", "ca", "be", "ch", "es", "it", "nl", "pt", "ru",
    "cn", "jp", "br", "au", "in", "se", "no", "dk", "fi", "pl", "gr", "at",
    "ie", "nz", "mx", "ar", "kr", "tw", "hk", "sg", "za", "eu"].joined(separator: "|")
private let linkRegex: NSRegularExpression? = {
    let email = #"[a-zA-Z0-9._%+-]+@(?:[a-zA-Z0-9-]+\.)+(?:"# + commonTlds + #")\b"#
    let pattern = #"((?:https?|coura)://[^\s<>"]+|"# + email
        + #"|\b(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+(?:"# + commonTlds + #")\b(?:/[^\s<>"]*)?)"#
    return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
}()

// Links in messages: one green in every bubble (Android linkColor); SwiftUI draws links in the tint.
let linkGreen = Color(hex: 0x06d6a0)

func linkified(_ text: String, sent: Bool) -> AttributedString {
    var out = AttributedString(text)
    let ns = text as NSString
    for m in linkRegex?.matches(in: text, range: NSRange(location: 0, length: ns.length)) ?? [] {
        let shown = ns.substring(with: m.range)
        // What opens always has a scheme; the text keeps what was typed (Android urlToOpen).
        let open = shown.contains("://") ? shown : shown.contains("@") ? "mailto:" + shown : "https://" + shown
        let decoded = (open.removingPercentEncoding ?? open).lowercased().trimmingCharacters(in: .whitespaces)
        guard !["javascript:", "data:", "vbscript:", "file:", "jar:"].contains(where: { decoded.hasPrefix($0) }),
              let url = URL(string: open) ?? open.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).flatMap(URL.init(string:)),
              let r = Range(m.range, in: text), let a = Range(r, in: out) else { continue }
        out[a].link = url
        out[a].underlineStyle = .single
        // The same green in every bubble (Android linkColor).
        out[a].foregroundColor = linkGreen
    }
    let targets = MentionHighlight.targets
    for r in mentionRanges(text, Array(targets.keys)) {
        guard let a = Range(r, in: out) else { continue }
        out[a].inlinePresentationIntent = .stronglyEmphasized
        out[a].foregroundColor = sent ? .white : Palette.accentBlue
        let name = String(text[r].dropFirst())
        if let id = targets.first(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame })?.value,
           id == MentionHighlight.selfId || (MentionHighlight.selfId != nil && id == mentionEveryoneId) {
            out[a].backgroundColor = Palette.accentBlue.opacity(0.22)
        }
    }
    // The text searched in the conversation, marked (Android: a yellow background).
    let searched = ChatSearchHighlight.current
    if !searched.isEmpty {
        var from = text.startIndex
        while let r = text.range(of: searched, options: .caseInsensitive, range: from..<text.endIndex) {
            if let a = Range(r, in: out) { out[a].backgroundColor = Color(red: 1, green: 0.835, blue: 0.31).opacity(0.4) }
            from = r.upperBound
        }
    }
    return out
}
