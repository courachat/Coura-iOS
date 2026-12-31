import SwiftUI
import UIKit

// The Calls tab and its pages, as Android's CallsScreen.kt: "Create a call link", the confirmed
// links, the call history by day (rows of identical calls merged as "Name (3)"), a row's details,
// and the call link sheet.

// One call of the history (Android CallLogEntity).
struct CallLogEntry: Codable, Identifiable, Equatable {
    var id: String
    var peerId: String
    var name: String
    var isGroup = false
    var callType: String          // "audio" | "video"
    var outgoing: Bool
    var missed: Bool
    var durationSeconds: Int
    var ts: Int64
    // A missed call seen in the Calls tab (its badge, Android markAllMissedCallsSeen).
    var seen: Bool? = nil
    // Gone at this time (ms), as the conversation's disappearing messages (Android call_log deadline).
    var expiresAt: Int64? = nil
}

@MainActor
final class CallLog: ObservableObject {
    // This account's own (AccountSpace).
    static var shared: CallLog { AccountSpace.current.object(CallLog.self) { CallLog() } }
    let space = AccountSpace.current
    @Published private(set) var entries: [CallLogEntry] = []
    private let key = "coura.callLog"

    init() {
        if let d = AccountSpace.current.defaults.data(forKey: key), let e = try? JSONDecoder().decode([CallLogEntry].self, from: d) {
            entries = e
        }
    }

    func add(_ given: CallLogEntry) {
        var e = given
        // The conversation's disappearing delay applies to its calls too (a group call: the general one).
        if e.expiresAt == nil {
            let general = space.defaults.object(forKey: ChatPrefs.ttlKey) as? Int64 ?? ChatPrefs.ttlNever
            let ttl = e.isGroup ? (general >= 1 && general < ChatPrefs.ttlNever ? general : nil)
                : Accounts.shared.session(space.id).chats.effectiveTtl(e.peerId)
            if let ttl { e.expiresAt = e.ts + ttl * 1000 }
        }
        entries.insert(e, at: 0)
        save()
        // A call to me that nobody answered: its notification, with Call back.
        if e.missed && !e.outgoing && !e.isGroup { Notifier.shared.missedCall(peer: e.peerId, name: e.name, video: e.callType == "video") }
    }

    func delete(_ ids: Set<String>) {
        entries.removeAll { ids.contains($0.id) }
        save()
    }

    func reset() { entries = []; save() }

    // Missed calls not seen yet: the Calls tab's badge.
    var unseenMissed: Int { entries.filter { $0.missed && !$0.outgoing && $0.seen != true }.count }
    func markMissedSeen() {
        guard unseenMissed > 0 else { return }
        for i in entries.indices where entries[i].missed && !entries[i].outgoing { entries[i].seen = true }
        save()
    }

    // Calls past their end leave the history.
    func sweepExpired(now: Int64 = Int64(TrustedClock.now * 1000)) {
        guard entries.contains(where: { ($0.expiresAt ?? .max) <= now }) else { return }
        entries.removeAll { ($0.expiresAt ?? .max) <= now }
        save()
    }
    func restore(_ list: [CallLogEntry]) { entries = list; save() }

    private func save() {
        if let d = try? JSONEncoder().encode(entries) { space.defaults.set(d, forKey: key) }
    }
}

// A call link I created (Android: a local virtual group with isCallLink).
struct CallLinkRecord: Codable, Identifiable, Equatable {
    var roomId: String
    var name: String              // CallLinks.unnamed when none was given
    var callType: String
    var requiresApproval: Bool
    var anchorId: String?
    var createdAt: Int64
    var validated = false
    // Who may join: me as host and the people I approved; as a guest, the host and me.
    var members: [String]? = nil
    var hostId: String? = nil
    var id: String { roomId }
}

// Android CallLinkManager: the code is HOST|ROOM|APPROVAL|TYPE|ANCHOR|CREATED_AT in URL-safe base64
// without padding, shared as https://link.courachat.org/call/<code>; the link lasts 24 h, its
// expiry also published as a kind 6077 anchor event.
@MainActor
final class CallLinks: ObservableObject {
    // This account's own (AccountSpace).
    static var shared: CallLinks { AccountSpace.current.object(CallLinks.self) { CallLinks() } }
    let space = AccountSpace.current
    // Stored and sent as the name of a call without one; never translated (other devices compare it).
    static let unnamed = "Appel via lien"
    static let kindAnchor = 6077
    @Published private(set) var links: [CallLinkRecord] = []
    private let key = "coura.callLinks"

    init() {
        if let d = AccountSpace.current.defaults.data(forKey: key), let l = try? JSONDecoder().decode([CallLinkRecord].self, from: d) {
            links = l
        }
    }

    // Confirmed links of the last 24 h (getAllActiveCallLinks).
    var active: [CallLinkRecord] {
        let now = Int64(TrustedClock.now * 1000)
        return links.filter { $0.validated && $0.hostId == nil && ($0.createdAt == 0 || now - $0.createdAt <= 86_400_000) }
    }

    func link(_ roomId: String) -> CallLinkRecord? { links.first { $0.roomId == roomId } }

    func create(type: String, approval: Bool, account: Account) async -> CallLinkRecord {
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        let roomId = "LINK-" + String((0..<6).map { _ in chars.randomElement()! })
        var anchor = await Self.publishAnchor(account: account, content: "")
        if anchor == nil {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            anchor = await Self.publishAnchor(account: account, content: "")
        }
        let r = CallLinkRecord(roomId: roomId, name: Self.unnamed, callType: type, requiresApproval: approval,
                               anchorId: anchor, createdAt: Int64(TrustedClock.now * 1000))
        links.append(r)
        save()
        return r
    }

    func update(_ r: CallLinkRecord) {
        if let i = links.firstIndex(where: { $0.roomId == r.roomId }) { links[i] = r; save() }
    }

    func cancel(_ roomId: String) {
        links.removeAll { $0.roomId == roomId }
        save()
    }

    func reset() { links = []; save() }

    // Someone else's room, joined through their link: kept for its members only.
    func addGuest(_ r: CallLinkRecord) {
        links.removeAll { $0.roomId == r.roomId }
        links.append(r)
        save()
    }

    static func code(host: String, _ r: CallLinkRecord) -> String {
        let raw = "\(host)|\(r.roomId)|\(r.requiresApproval ? "1" : "0")|\(r.callType)|\(r.anchorId ?? "")|\(r.createdAt)"
        return Data(raw.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func fullLink(_ code: String) -> String { "https://link.courachat.org/call/" + code }

    // The expiry anchor: signed by my account key, with an expiration tag (publishLinkAnchor).
    static func publishAnchor(account: Account, content: String) async -> String? {
        guard let pub = account.pubkeyHex, let sk = account.privateKey() else { return nil }
        let now = UInt64(TrustedClock.now)
        guard let e = try? couraSignEvent(pubkeyHex: pub, createdAt: now, kind: UInt32(kindAnchor),
                                          tags: [["expiration", String(now + 24 * 3600)]], content: content, privkey: sk) else { return nil }
        let sent = await RelayPool().publish(Publisher.eventJson(e))
        return sent > 0 ? e.id : nil
    }

    private func save() {
        if let d = try? JSONEncoder().encode(links) { space.defaults.set(d, forKey: key) }
    }
}

// "Today", "Yesterday", the weekday within the week, then the date (Android dayLabelText).
func dayLabelText(_ ts: Int64) -> String {
    let date = Date(timeIntervalSince1970: TimeInterval(ts) / 1000)
    let cal = Calendar.current
    if cal.isDateInToday(date) { return String(localized: "Today", bundle: AppLanguage.bundle) }
    if cal.isDateInYesterday(date) { return String(localized: "Yesterday", bundle: AppLanguage.bundle) }
    let f = DateFormatter()
    f.locale = AppLanguage.locale
    if let days = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: Date())).day, days < 7 {
        f.dateFormat = "EEEE"
        return f.string(from: date).capitalized(with: AppLanguage.locale)
    }
    // The year only when it is not this one (Android dMMMM / dMMMMyyyy).
    f.setLocalizedDateFormatFromTemplate(cal.isDate(date, equalTo: Date(), toGranularity: .year) ? "dMMMM" : "dMMMMyyyy")
    return f.string(from: date)
}

func callTime(_ ts: Int64) -> String {
    let f = DateFormatter()
    f.locale = AppLanguage.locale
    f.timeStyle = .short
    return f.string(from: Date(timeIntervalSince1970: TimeInterval(ts) / 1000))
}

func formatCallDuration(_ s: Int) -> String { "\(s / 60):" + String(format: "%02d", s % 60) }

private let missedColor = Color(hex: 0xf25f5c)
private let okColor = Color(hex: 0x06d6a0)

struct CallsTab: View {
    @EnvironmentObject var account: Account
    @ObservedObject private var log = CallLog.shared
    @ObservedObject private var links = CallLinks.shared
    @ObservedObject private var lock = ChatLock.shared
    @Environment(\.colorScheme) private var scheme
    @Binding var selected: Set<String>
    // Selected call links (Android callLinkSelectedIds), separate from the history; the bar is in
    // the main header. [openLink]: a link to open from that bar (Info).
    @Binding var linkSelected: Set<String>
    @Binding var openLink: String?
    var query = ""
    var searching = false
    var onStartCall: (String, String) -> Void = { _, _ in }
    var onOpenChat: (String) -> Void = { _ in }
    var onNewConversation: () -> Void = {}
    @State private var linkSheet: String?? = nil       // nil closed, .some(nil) a new link, .some(id) an existing one
    @State private var details: [CallLogEntry]?

    var body: some View {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let calls = log.entries.filter { !lock.isLocked($0.peerId) }
            .filter { q.isEmpty || $0.name.lowercased().contains(q) || $0.peerId.lowercased().contains(q) }
        ZStack(alignment: .bottomTrailing) {
            VStack(spacing: 0) {
                if selected.isEmpty && !searching {
                    // Under Tor: dimmed, the reason at once (Android call_link_disabled_tor).
                    Button {
                        if TorService.enabled { Toast.shared.show("🧅 Link creation disabled while Tor is on — IP not protected") } else { linkSheet = .some(nil) }
                    } label: {
                        HStack(spacing: 0) {
                            ZStack {
                                Circle().fill(scheme == .dark ? Color(hex: 0x1e3a5f).opacity(TorService.enabled ? 0.3 : 1) : Palette.accentBlue.opacity(TorService.enabled ? 0.06 : 0.12))
                                Image("mi_link").renderingMode(.template).resizable().frame(width: 24, height: 24)
                                    .foregroundStyle(Palette.accentBlue.opacity(TorService.enabled ? 0.3 : 1))
                            }
                            .frame(width: 52, height: 52)
                            VStack(alignment: .leading, spacing: 0) {
                                Text("Create a call link").font(roboto(17, .bold)).foregroundStyle(Palette.textWhite.opacity(TorService.enabled ? 0.3 : 1))
                                Text("Share a Coura call link").font(roboto(14)).foregroundStyle(Palette.textMuted)
                            }
                            .padding(.leading, 14)
                            Spacer()
                        }
                        .padding(.horizontal, 18).padding(.vertical, 14).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("createCallLink")
                    Rectangle().fill(Palette.border.opacity(0.3)).frame(height: 1)
                    ForEach(links.active) { l in linkRow(l) }
                }
                if calls.isEmpty {
                    EmptyState(asset: "ic_calls", title: "No calls", message: "Your call history\nwill appear here")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(days(calls), id: \.0) { day, rows in
                                Text(day).font(roboto(13, .semibold)).foregroundStyle(Palette.textMuted)
                                    .padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 4)
                                ForEach(rows, id: \.first!.id) { group in row(group) }
                            }
                        }
                        .padding(.bottom, 90)
                    }
                }
            }
            if selected.isEmpty {
                SquareFab(asset: "ic_fab_call", original: false, action: onNewConversation).padding(16)
            }
        }
        .overlay {
            if let sheet = linkSheet {
                CallLinkSheet(existingRoomId: sheet, onStart: { roomId, type in onStartCall(roomId, type) },
                              onDismiss: { linkSheet = nil })
            }
        }
        .onChange(of: openLink) { _, id in if let id { linkSheet = .some(id); openLink = nil } }
        .fullScreenCover(isPresented: Binding(get: { details != nil }, set: { if !$0 { details = nil } })) {
            if let details {
                CallDetailsPage(calls: details, onBack: { self.details = nil },
                                onMessage: { let id = details[0].peerId; self.details = nil; onOpenChat(id) },
                                onCall: { type in let id = details[0].peerId; self.details = nil; onStartCall(id, type) })
            }
        }
    }

    // Days in order, each with its rows: consecutive identical calls merged.
    private func days(_ calls: [CallLogEntry]) -> [(String, [[CallLogEntry]])] {
        var out: [(String, [[CallLogEntry]])] = []
        for e in calls {
            let label = dayLabelText(e.ts)
            if out.last?.0 != label { out.append((label, [])) }
            var rows = out[out.count - 1].1
            if let last = rows.last?.first, last.peerId == e.peerId, last.isGroup == e.isGroup, last.callType == e.callType,
               last.outgoing == e.outgoing, last.missed == e.missed {
                rows[rows.count - 1].append(e)
            } else {
                rows.append([e])
            }
            out[out.count - 1].1 = rows
        }
        return out
    }

    private func linkRow(_ l: CallLinkRecord) -> some View {
        HStack(spacing: 0) {
            ZStack {
                Circle().fill(scheme == .dark ? Color(hex: 0x1e3a5f) : Palette.accentBlue.opacity(0.12))
                Image(l.callType == "video" ? "ic_videocam" : "ic_calls").renderingMode(.template).resizable()
                    .frame(width: 20, height: 20).foregroundStyle(Palette.accentBlue)
            }
            .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(l.name == CallLinks.unnamed ? String(localized: "Coura call", bundle: AppLanguage.bundle) : l.name)
                    .font(roboto(15, .medium)).foregroundStyle(Palette.textWhite)
                HStack(spacing: 4) {
                    Image("mi_link").renderingMode(.template).resizable().frame(width: 12, height: 12)
                    Text("Call link").font(roboto(12))
                }
                .foregroundStyle(Palette.textMuted)
            }
            .padding(.leading, 14)
            Spacer()
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .background(linkSelected.contains(l.roomId) ? Palette.accentBlue.opacity(0.12) : .clear)
        .contentShape(Rectangle())
        .onTapGesture {
            if linkSelected.isEmpty { linkSheet = .some(l.roomId) }
            else if linkSelected.contains(l.roomId) { linkSelected.remove(l.roomId) } else { linkSelected.insert(l.roomId) }
        }
        .onLongPressGesture(minimumDuration: 0.4) {
            if linkSelected.contains(l.roomId) { linkSelected.remove(l.roomId) } else { linkSelected.insert(l.roomId) }
        }
        .accessibilityIdentifier("callLinkRow")
    }

    private func row(_ group: [CallLogEntry]) -> some View {
        let e = group[0]
        let ids = Set(group.map(\.id))
        let isSelected = ids.isSubset(of: selected)
        let missedIn = e.missed && !e.outgoing
        let meta: String = {
            if missedIn { return String(localized: "Missed", bundle: AppLanguage.bundle) }
            if e.missed { return String(localized: "No answer", bundle: AppLanguage.bundle) }
            return String(localized: e.outgoing ? "Outgoing" : "Incoming", bundle: AppLanguage.bundle) + " · " + formatCallDuration(e.durationSeconds)
        }()
        return HStack(spacing: 0) {
            ZStack {
                ProfileAvatar(id: e.peerId, name: e.name, size: 48, isGroup: e.isGroup)
                if !selected.isEmpty {
                    Circle().fill(isSelected ? Color(hex: 0x2563EB).opacity(0.6) : .clear).frame(width: 48, height: 48)
                    if isSelected {
                        Image("mi_check").renderingMode(.template).resizable().frame(width: 22, height: 22).foregroundStyle(.white)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(group.count > 1 ? "\(e.name) (\(group.count))" : e.name).font(roboto(16, .medium))
                    .foregroundStyle(missedIn ? missedColor : Palette.textWhite).lineLimit(1)
                HStack(spacing: 4) {
                    Image(missedIn ? "mi_call_missed" : e.outgoing ? "mi_call_made" : "mi_call_received").renderingMode(.template)
                        .resizable().frame(width: 14, height: 14)
                        .foregroundStyle(missedIn ? missedColor : e.missed ? Palette.textMuted : okColor)
                    Text(meta + " · " + callTime(e.ts)).font(roboto(13)).foregroundStyle(missedIn ? missedColor : Palette.textMuted)
                }
            }
            .padding(.leading, 14)
            Spacer()
            Image(e.callType == "video" ? "ic_videocam" : "ic_calls").renderingMode(.template).resizable()
                .frame(width: 20, height: 20).foregroundStyle(Palette.textMuted)
                .frame(width: 36, height: 36).contentShape(Circle())
                .onTapGesture { if selected.isEmpty { onStartCall(e.peerId, e.callType) } else { toggle(ids) } }
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
        .background(isSelected ? Palette.accentBlue.opacity(0.15) : .clear)
        .contentShape(Rectangle())
        .onTapGesture { if selected.isEmpty { details = group } else { toggle(ids) } }
        .onLongPressGesture(minimumDuration: 0.4) { selected.formUnion(ids) }
        .accessibilityIdentifier("callRow")
    }

    private func toggle(_ ids: Set<String>) {
        if ids.isSubset(of: selected) { selected.subtract(ids) } else { selected.formUnion(ids) }
    }
}

// "Call info": who, Message / Audio / Video, then each call of the row.
struct CallDetailsPage: View {
    let calls: [CallLogEntry]
    let onBack: () -> Void
    let onMessage: () -> Void
    let onCall: (String) -> Void

    var body: some View {
        let e = calls[0]
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button(action: onBack) {
                    Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.textWhite)
                        .frame(width: 48, height: 48)
                }
                .accessibilityIdentifier("back")
                Text("Call info").font(roboto(20, .semibold)).foregroundStyle(Palette.textWhite)
                Spacer()
            }
            .padding(.horizontal, 4).padding(.vertical, 4)
            VStack(spacing: 0) {
                ProfileAvatar(id: e.peerId, name: e.name, size: 96, isGroup: e.isGroup)
                Text(e.name).font(roboto(24, .semibold)).foregroundStyle(Palette.textWhite).multilineTextAlignment(.center)
                    .padding(.horizontal, 24).padding(.top, 12)
                HStack(spacing: 24) {
                    action("ic_chats", "Message", onMessage)
                    action("ic_calls", "Audio") { onCall("audio") }
                    action("ic_videocam", "Video") { onCall("video") }
                }
                .padding(.top, 20)
            }
            .padding(.top, 16)
            Rectangle().fill(Palette.textMuted.opacity(0.2)).frame(height: 1).padding(.top, 20)
            Text(dayLabelText(e.ts)).font(roboto(13, .semibold)).foregroundStyle(Palette.textMuted)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 20).padding(.top, 16).padding(.bottom, 4)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(calls) { c in
                        let missedIn = c.missed && !c.outgoing
                        let video = c.callType == "video"
                        let title: LocalizedStringKey = missedIn ? (video ? "Missed video call" : "Missed voice call")
                            : c.missed ? (video ? "Video call, no answer" : "Voice call, no answer")
                            : c.outgoing ? (video ? "Outgoing video call" : "Outgoing voice call")
                            : (video ? "Incoming video call" : "Incoming voice call")
                        HStack(spacing: 0) {
                            Image(missedIn ? "mi_call_missed" : c.outgoing ? "mi_call_made" : "mi_call_received").renderingMode(.template)
                                .resizable().frame(width: 22, height: 22)
                                .foregroundStyle(missedIn ? missedColor : c.missed ? Palette.textMuted : okColor)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(title).font(roboto(16)).foregroundStyle(Palette.textWhite)
                                Text(callTime(c.ts)).font(roboto(14)).foregroundStyle(Palette.textMuted)
                            }
                            .padding(.leading, 18)
                            Spacer()
                            if !c.missed { Text(formatCallDuration(c.durationSeconds)).font(roboto(14)).foregroundStyle(Palette.textMuted) }
                        }
                        .padding(.horizontal, 20).padding(.vertical, 12)
                    }
                }
            }
        }
        .background(Palette.bgDark.ignoresSafeArea())
    }

    private func action(_ icon: String, _ label: LocalizedStringKey, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            VStack(spacing: 8) {
                Image(icon).renderingMode(.template).resizable().frame(width: 24, height: 24).foregroundStyle(Palette.accentBlue)
                    .frame(width: 52, height: 52)
                    .background(RoundedRectangle(cornerRadius: 16).fill(Palette.accentBlue.opacity(0.15)))
                Text(label).font(roboto(12)).foregroundStyle(Palette.textMuted)
            }
        }
        .buttonStyle(.plain)
    }
}

// The call link sheet (Android CallLinkModal). A new link is made as the sheet opens and again
// when the type or the approval changes; it is kept only once "Confirm this link" is tapped.
// From the list, an existing link: start the call, copy, share or delete it.
struct CallLinkSheet: View {
    let existingRoomId: String?
    let onStart: (String, String) -> Void
    let onDismiss: () -> Void
    @EnvironmentObject var account: Account
    @ObservedObject private var links = CallLinks.shared
    @State private var callType = "audio"
    @State private var approval = false
    @State private var record: CallLinkRecord?
    @State private var generating = true
    @State private var name = ""
    @State private var naming = false
    @State private var validated = false
    @State private var confirmDelete = false
    @State private var sharing: String?

    private var linkText: String {
        guard let record, let me = account.couraId else { return String(localized: "Generating…", bundle: AppLanguage.bundle) }
        return CallLinks.fullLink(CallLinks.code(host: me, record))
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.7).ignoresSafeArea().onTapGesture(perform: dismiss)
            VStack(alignment: .leading, spacing: 0) {
                RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.2)).frame(width: 36, height: 4)
                    .frame(maxWidth: .infinity)
                HStack(spacing: 12) {
                    Image("mi_link").renderingMode(.template).resizable().frame(width: 20, height: 20).foregroundStyle(Palette.appAccent)
                        .frame(width: 42, height: 42).background(RoundedRectangle(cornerRadius: 12).fill(Palette.appAccent.opacity(0.15)))
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Call link").font(roboto(17, .bold)).foregroundStyle(Palette.textWhite)
                        Text("Share the Coura call link").font(roboto(12)).foregroundStyle(Palette.textMuted)
                    }
                }
                .padding(.top, 22)
                HStack(spacing: 8) {
                    typeButton("audio", "ic_calls", "Voice")
                    typeButton("video", "ic_videocam", "Video")
                }
                .padding(.top, 22)
                linkBox.padding(.top, 18)
                if existingRoomId == nil {
                    Button { naming = true } label: {
                        HStack(spacing: 6) {
                            Text("Name the call").font(roboto(15)).foregroundStyle(Palette.textWhite)
                            Spacer()
                            Text(name.isEmpty ? String(localized: "Optional", bundle: AppLanguage.bundle) : name).font(roboto(13))
                                .foregroundStyle(name.isEmpty ? Palette.textMuted : Palette.textWhite)
                            Image("mi_keyboard_arrow_right").renderingMode(.template).resizable().frame(width: 16, height: 16)
                                .foregroundStyle(Palette.textMuted)
                        }
                        .padding(.vertical, 14).padding(.horizontal, 4).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    HStack {
                        Text("Require admin approval").font(roboto(15)).foregroundStyle(Palette.textWhite)
                        Spacer()
                        Toggle("", isOn: $approval).labelsHidden().tint(Palette.appAccent)
                    }
                    .padding(.vertical, 14).padding(.horizontal, 4)
                    Button(action: confirm) {
                        Text("Confirm this link").font(roboto(16, .bold)).foregroundStyle(.white)
                            .frame(maxWidth: .infinity).padding(.vertical, 16)
                            .background(RoundedRectangle(cornerRadius: 14).fill(Palette.appAccent))
                    }
                    .disabled(generating)
                    .padding(.top, 10)
                    .accessibilityIdentifier("confirmCallLink")
                }
                Rectangle().fill(Palette.border).frame(height: 1).padding(.top, 4)
                if existingRoomId != nil {
                    actionRow("coura_copy", Palette.appAccent, Palette.surfaceBg2, "Copy link") {
                        UIPasteboard.general.string = linkText
                        Toast.shared.show("Link copied!")
                    }
                    actionRow("ic_share_circles", okColor, okColor.opacity(0.12), "Share link") {
                        sharing = String(format: String(localized: "Join my Coura call: %@", bundle: AppLanguage.bundle), linkText)
                    }
                    actionRow("ic_delete_trash", Color(hex: 0xef4444), Color(hex: 0xef4444).opacity(0.12), "Delete link", labelColor: Color(hex: 0xef4444)) {
                        confirmDelete = true
                    }
                }
                Button(action: dismiss) {
                    Text("Close").font(roboto(15, .medium)).foregroundStyle(Palette.textWhite)
                        .frame(maxWidth: .infinity).padding(.vertical, 14).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, 8)
            }
            .padding(.horizontal, 24).padding(.top, 12).padding(.bottom, 36)
            .background(UnevenRoundedRectangle(topLeadingRadius: 24, topTrailingRadius: 24).fill(Palette.surfaceBg).ignoresSafeArea(edges: .bottom))
            if naming {
                CallNameDialog(current: name, onDismiss: { naming = false }) { n in
                    name = n; naming = false
                    if var r = record { r.name = n.isEmpty ? CallLinks.unnamed : n; record = r; links.update(r) }
                }
            }
            if confirmDelete {
                DeleteConfirmDialog(title: "Delete this link?", message: "Links already shared will stop working.",
                                    onCancel: { confirmDelete = false }) {
                    confirmDelete = false
                    // The call in progress is left first (Android leaveGroupCall).
                    if GroupCallEngine.shared.roomId != nil { GroupCallEngine.shared.leave() }
                    if let r = record { links.cancel(r.roomId) }
                    onDismiss()
                }
            }
        }
        .sheet(isPresented: Binding(get: { sharing != nil }, set: { if !$0 { sharing = nil } })) {
            ActivityView(items: [sharing ?? ""]).presentationDetents([.medium, .large])
        }
        .task(id: "\(callType)|\(approval)") { await regenerate() }
    }

    private var linkBox: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("INVITATION LINK").font(roboto(11, .semibold)).kerning(0.8).foregroundStyle(Palette.textMuted)
            Text("Valid for 24h").font(roboto(11)).foregroundStyle(Palette.textMuted)
            HStack(spacing: 10) {
                Text(linkText).font(mono(11)).foregroundStyle(Palette.appAccent).lineSpacing(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("callLinkText")
                if existingRoomId != nil {
                    Button {
                        if let r = record { onStart(r.roomId, callType); onDismiss() }
                    } label: {
                        Text("Start the call").font(roboto(12, .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Palette.appAccent))
                    }
                    .disabled(generating)
                }
            }
            .padding(.top, 10)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16).fill(Palette.surfaceBg))
    }

    private func typeButton(_ type: String, _ icon: String, _ label: LocalizedStringKey) -> some View {
        Button { if callType != type { callType = type } } label: {
            HStack(spacing: 6) {
                Image(icon).renderingMode(.template).resizable().frame(width: 16, height: 16)
                Text(label).font(roboto(14, .medium))
            }
            .foregroundStyle(callType == type ? .white : Palette.textMuted)
            .frame(maxWidth: .infinity).frame(height: 44)
            .background(RoundedRectangle(cornerRadius: 10).fill(callType == type ? Palette.appAccent : Palette.surfaceBg2))
        }
        .buttonStyle(.plain)
    }

    private func actionRow(_ icon: String, _ tint: Color, _ bg: Color, _ label: LocalizedStringKey,
                           labelColor: Color = Palette.textWhite, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            HStack(spacing: 12) {
                Image(icon).renderingMode(.template).resizable().frame(width: 16, height: 16).foregroundStyle(tint)
                    .frame(width: 34, height: 34).background(RoundedRectangle(cornerRadius: 10).fill(bg))
                Text(label).font(roboto(15)).foregroundStyle(labelColor)
                Spacer()
            }
            .padding(.vertical, 10).padding(.horizontal, 4).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func regenerate() async {
        generating = true
        if let existingRoomId {
            if let r = links.link(existingRoomId), record == nil {
                record = r; callType = r.callType; approval = r.requiresApproval
                name = r.name == CallLinks.unnamed ? "" : r.name
            } else if var r = record, r.callType != callType {
                // The type of a confirmed link changes in place, its expiry kept (updateCallLinkType).
                r.callType = callType; record = r; links.update(r)
            }
            generating = false
            return
        }
        // Under Tor the call would reveal the IP address: no link is made (Android call_link_disabled_tor).
        if TorService.enabled { Toast.shared.show("🧅 Link creation disabled while Tor is on — IP not protected"); generating = false; return }
        if let old = record { links.cancel(old.roomId) }
        var r = await links.create(type: callType, approval: approval, account: account)
        if !name.isEmpty { r.name = name; links.update(r) }
        record = r
        generating = false
    }

    private func dismiss() {
        if !validated, existingRoomId == nil, let r = record { links.cancel(r.roomId) }
        onDismiss()
    }

    // Kept, with the anchor republished once with the name (anchors cannot change afterwards).
    private func confirm() {
        guard var r = record else { return }
        validated = true
        Task {
            r.validated = true
            links.update(r)
            let content = jsonString(["name": name.isEmpty ? CallLinks.unnamed : name])
            if let anchor = await CallLinks.publishAnchor(account: account, content: content) {
                r.anchorId = anchor
                links.update(r)
            }
            Toast.shared.show(String(localized: "✓ Link created — find it under \"Create a call link\"", bundle: AppLanguage.bundle))
            onDismiss()
        }
    }
}

struct CallNameDialog: View {
    let current: String
    let onDismiss: () -> Void
    let onSave: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool
    var body: some View {
        ZStack {
            Color.black.opacity(0.7).ignoresSafeArea().onTapGesture(perform: onDismiss)
            VStack(alignment: .leading, spacing: 0) {
                Text("Name the call").font(roboto(17, .bold)).foregroundStyle(Palette.textWhite)
                TextField("", text: $text, prompt: Text("e.g. Team meeting").foregroundColor(Palette.textMuted.opacity(0.5)))
                    .font(roboto(14)).foregroundStyle(Palette.textWhite).focused($focused)
                    .padding(.horizontal, 14).frame(height: 52)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Palette.bgDark2))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(focused ? Palette.accentBlue : Color.white.opacity(0.19)))
                    .padding(.top, 14)
                HStack(spacing: 10) {
                    Button(action: onDismiss) {
                        Text("Cancel").font(roboto(14, .medium)).foregroundStyle(Palette.textWhite)
                            .frame(maxWidth: .infinity).frame(height: 44).background(RoundedRectangle(cornerRadius: 12).fill(Palette.surfaceBg2))
                    }
                    Button { onSave(text.trimmingCharacters(in: .whitespaces)) } label: {
                        Text("ctx.call.confirmLink").font(roboto(14, .semibold)).foregroundStyle(.white)
                            .frame(maxWidth: .infinity).frame(height: 44).background(RoundedRectangle(cornerRadius: 12).fill(Palette.accentBlue))
                    }
                }
                .buttonStyle(.plain)
                .padding(.top, 18)
            }
            .padding(20)
            .background(RoundedRectangle(cornerRadius: 20).fill(Palette.dialogBg))
            .padding(.horizontal, 32)
        }
        .onAppear { text = current; focused = true }
    }
}
