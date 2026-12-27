import SwiftUI

// The account screens: welcome, new account (its recovery code), recovery, then home. Texts are in
// English for now; the app's 21 languages come with the settings step.
struct ContentView: View {
    @EnvironmentObject var account: Account
    // A new account is shown its code once before reaching home.
    @State private var showingNewCode = false

    @ObservedObject private var lock = AppLock.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        content
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { lock.didEnterBackground() }
                if phase == .active { lock.willEnterForeground() }
            }
    }

    // Each state has its own navigation: once the account exists (created or recovered), the
    // welcome stack with its recovery screen is replaced as a whole, not left on top.
    @ViewBuilder private var content: some View {
        if account.hasAccount && !showingNewCode && !account.showRegeneratedCode {
            // The app lock covers everything while locked (Android LockScreen).
            MainView().modifier(SessionRunner())
                .overlay { if lock.locked { LockScreenView() } }
        } else if account.hasAccount {
            NavigationStack { NewAccountView { showingNewCode = false; account.showRegeneratedCode = false } }
        } else {
            NavigationStack { WelcomeView(onCreated: { showingNewCode = true }) }
        }
    }
}

struct WelcomeView: View {
    @EnvironmentObject var account: Account
    let onCreated: () -> Void
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            Text("COURA").font(roboto(44, .bold))
            Text("Private messaging").foregroundStyle(.secondary)
            Spacer()
            if working { ProgressView() }
            Button {
                working = true
                Task {
                    do {
                        try await account.open(withCode: Account.newRecoveryCode())
                        onCreated()
                    } catch let e { error = "\(e)" }
                    working = false
                }
            } label: {
                Text("New user").frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("newUser")
            .disabled(working)
            NavigationLink {
                RestoreView()
            } label: {
                Text("I already have an account").frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("haveAccount")
            .disabled(working)
            if let error { Text(error).foregroundStyle(.red).font(.footnote) }
        }
        .padding(24)
    }
}

struct NewAccountView: View {
    @EnvironmentObject var account: Account
    let onDone: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Your ID").font(.caption).foregroundStyle(.secondary)
                Text(account.couraId ?? "")
                    .font(mono(28, .semibold))
                    .accessibilityIdentifier("couraId")
                Text("Recovery code").font(.caption).foregroundStyle(.secondary)
                Text(account.recoveryCode ?? "")
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .accessibilityIdentifier("recoveryCode")
                Text("Write this code down and keep it safe. It is the only way to get your account back on a new phone.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button {
                    onDone()
                } label: {
                    Text("I wrote my code down").frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("savedCode")
            }
            .padding(24)
        }
    }
}

struct RestoreView: View {
    @EnvironmentObject var account: Account
    @State private var code = ""
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Enter your recovery code").font(.headline)
            TextField("XXXX-XXXX-…", text: $code, axis: .vertical)
                .font(.system(.body, design: .monospaced))
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .padding(12)
                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityIdentifier("codeField")
            if working { ProgressView() }
            Button {
                working = true
                Task {
                    do { try await account.open(withCode: code) } catch let e { error = "\(e)" }
                    working = false
                }
            } label: {
                Text("Recover my account").frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .disabled(working || !Account.isComplete(code))
            .accessibilityIdentifier("restore")
            if let error { Text(error).foregroundStyle(.red).font(.footnote) }
            Spacer()
        }
        .padding(24)
        .navigationTitle("Recovery")
    }
}

// Runs while an account is open: publishes its directory entry and Signal keys, then reads its
// messages every 5 s into the chat store (Publisher.swift, Inbox.swift).
struct SessionRunner: ViewModifier {
    @EnvironmentObject var account: Account
    @EnvironmentObject var chats: ChatStore
    @EnvironmentObject var groups: GroupStore
    @StateObject private var inbox = Inbox()
    @State private var publishStatus = "Publishing…"
    @State private var pendingControls: [(Inbox.Control, Int)] = []

    // Android's rules (CouraInitializer special messages): a deletion or an edit only touches a
    // message received from that sender in their conversation; a reaction, any message of it.
    // True once handled (or impossible), false while its message is missing.
    private func apply(_ c: Inbox.Control) -> Bool {
        let at = (c.body["at"] as? NSNumber)?.int64Value ?? c.ts
        // Group instructions: from a member of that group, about a message of it (their own for an
        // edit or a deletion).
        if c.type.hasPrefix("group_") {
            guard let gid = c.body["groupId"] as? String, let g = groups.group(gid) else { return true }
            guard g.members.contains(c.from) else { return true }
            // Cleared for everyone: by its administrator only.
            if c.type == "group_clear_discussion" { if c.from == g.adminId { groups.clear(gid) }; return true }
            let mid = (c.type == "group_msg_deleted" ? c.body["deletedMsgId"] : c.body["id"]) as? String ?? ""
            guard let target = groups.message(mid, group: gid) else { return false }
            switch c.type {
            case "group_react":
                groups.applyReaction(mid, group: gid, reactor: c.from, emoji: c.body["e"] as? String ?? "", at: at)
            case "group_msg_edited":
                if let text = c.body["text"] as? String, target.senderId == c.from, !target.sent,
                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    groups.applyEdit(mid, group: gid, text: text, at: at)
                }
            case "group_msg_deleted":
                if target.senderId == c.from, !target.sent { groups.deleteMessages([mid], group: gid) }
            default: break
            }
            return true
        }
        guard let id = c.body["id"] as? String, let target = chats.message(id, peer: c.from) else { return false }
        switch c.type {
        case "deleted":
            if !target.sent { chats.deleteMessages([id], peer: c.from) }
        case "edited":
            if let text = c.body["text"] as? String, !target.sent, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               // Within the edit window, with a margin for clocks (Android applyMessageEdit).
               at - target.ts < Reactions.editWindowMs + Reactions.editClockMarginMs {
                chats.applyEdit(id, peer: c.from, text: text, at: at)
            }
        case "react":
            chats.applyReaction(id, peer: c.from, reactor: c.from, emoji: c.body["e"] as? String ?? "", at: at)
        default: break
        }
        return true
    }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .topLeading) {
                // For the UI tests: the account's ID and the publishing result, not shown.
                Color.clear.frame(width: 1, height: 1)
                    .accessibilityElement().accessibilityIdentifier("publishStatus").accessibilityLabel(publishStatus)
                Color.clear.frame(width: 1, height: 1)
                    .accessibilityElement().accessibilityIdentifier("homeId").accessibilityLabel(account.couraId ?? "")
            }
            // Again with a new identity (Generate a new ID).
            .task(id: account.couraId) {
                guard let id = account.couraId, let pub = account.pubkeyHex, let sk = account.privateKey() else { return }
                do {
                    let r = try await Publisher.publishIdentity(couraId: id, pubkeyHex: pub, privkey: sk,
                                                                store: account.store, relays: RelayPool())
                    publishStatus = "Directory: \(r.directory) relays · Keys: \(r.prekeys) relays"
                } catch let e {
                    publishStatus = "Publishing failed: \(e)"
                }
                while !Task.isCancelled {
                    inbox.groupMembers = groups.memberSets
                    inbox.blocked = Set(BlockList.shared.contacts.keys)
                    await inbox.refresh(myId: id, myPubkeyHex: pub, privkey: sk, store: account.store, relays: RelayPool())
                    for m in inbox.messages {
                        // Privacy → Messages, only for the first message of someone with no conversation
                        // here: an existing thread keeps working whatever the setting.
                        if chats.conversation(m.from)?.inList != true {
                            let saved = chats.conversation(m.from).map { $0.name != $0.id } ?? false
                            switch PrivacyPrefs.idPrivacy {
                            case "nobody": continue
                            case "contacts": if !saved { continue }
                            default: break
                            }
                        }
                        // New here: the sender gets its delivery receipt (the second tick), as Android does.
                        // A disappearing message: its time is the sender clock plus the delay; one
                        // already past is dropped on arrival (Android ttlAndDeadline).
                        let deadline = m.ttl.flatMap { $0 > 0 && $0 < ChatPrefs.ttlNever ? m.ts + $0 * 1000 : nil }
                        if let deadline, deadline <= Int64(Date().timeIntervalSince1970 * 1000) { continue }
                        if chats.add(.init(id: m.id, text: m.text, ts: m.ts, sent: false, status: "delivered", replyTo: m.replyTo, expiresAt: deadline), peer: m.from) {
                            let receipt = jsonString(["isDeliveryReceipt": true, "messageId": m.id])
                            let store = account.store
                            Task { _ = try? await Messenger.sendText(receipt, to: m.from, myId: id, myPubkeyHex: pub, privkey: sk, store: store, relays: RelayPool()) }
                        }
                    }
                    let commands = inbox.takeEnvelopeCommands()
                    for peer in commands.cleared { chats.clear(peer) }
                    for u in commands.groupUpdates where groups.group(u.groupId)?.adminId == u.from {
                        groups.setInfo(name: u.name, description: u.description, group: u.groupId)
                    }
                    // Remote destruction: never a command older than this account on this phone
                    // (it stays on the relays for 30 days), and each one only once.
                    let floorKey = "coura.wipeFloor." + id
                    if UserDefaults.standard.object(forKey: floorKey) == nil {
                        UserDefaults.standard.set(Int64(Date().timeIntervalSince1970 * 1000), forKey: floorKey)
                    }
                    let floor = (UserDefaults.standard.object(forKey: floorKey) as? NSNumber)?.int64Value ?? .max
                    if let ts = commands.wipes.first(where: { $0 > floor && !UserDefaults.standard.bool(forKey: "coura.wipeDone.\($0)") }) {
                        UserDefaults.standard.set(true, forKey: "coura.wipeDone.\(ts)")
                        UserDefaults.standard.removeObject(forKey: floorKey)
                        wipeEverything(account: account, chats: chats, groups: groups)
                        return
                    }
                    // Instructions; one whose message is not here yet waits for it (this side was
                    // offline), a few rounds at most.
                    pendingControls = (pendingControls + inbox.takeControls().map { ($0, 0) }).compactMap { c, tries in
                        apply(c) || tries >= 12 ? nil : (c, tries + 1)
                    }
                    // Added to a group: Privacy → Groups (default "My contacts", a saved contact);
                    // updates of a group I am in always apply.
                    for g in inbox.takeGroupInvites() where groups.group(g.id) != nil || {
                        switch PrivacyPrefs.groupPrivacy {
                        case "everyone": return true
                        case "nobody": return false
                        default: return chats.conversation(g.from).map { $0.name != $0.id } ?? false
                        }
                    }() {
                        let isNew = groups.group(g.id) == nil
                        groups.upsert(id: g.id, name: g.name, adminId: g.adminId, members: g.members, description: g.description)
                        // The first notice of a group: the line Android shows, "X added you to the group".
                        if isNew {
                            let who = chats.conversation(g.from).map { $0.name } ?? g.from
                            groups.add(.init(id: "sys-" + g.id, senderId: "", text: String(localized: "\(who) added you to the group", bundle: AppLanguage.bundle),
                                             ts: Int64(Date().timeIntervalSince1970 * 1000), sent: false, status: "read"),
                                       group: g.id, countsUnread: false)
                        }
                    }
                    let me = GroupMessenger.Identity(id: id, pubkeyHex: pub, privkey: sk, store: account.store)
                    for m in inbox.takeGroupMessages() {
                        guard let g = groups.group(m.groupId) else { continue }
                        groups.add(.init(id: m.id, senderId: m.senderId, text: m.text, ts: m.ts, sent: false, status: "delivered", replyTo: m.replyTo),
                                   group: m.groupId)
                        let members = g.members
                        Task { await GroupMessenger.sendDeliveryReceipt(for: m.id, groupId: m.groupId, members: members, me: me, relays: RelayPool()) }
                    }
                    for (gid, mid) in inbox.takeGroupDelivered() where groups.group(gid)?.messages.contains(where: { $0.id == mid && $0.sent }) == true {
                        groups.setStatus("delivered", message: mid, group: gid)
                    }
                    for (gid, member) in inbox.takeMembersLeft() { groups.removeMember(member, group: gid) }
                    for mid in inbox.delivered {
                        for c in chats.conversations where c.messages.contains(where: { $0.id == mid && $0.status != "delivered" }) {
                            chats.setStatus("delivered", message: mid, peer: c.id)
                        }
                    }
                    chats.sweepExpired()
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
            }
    }
}
